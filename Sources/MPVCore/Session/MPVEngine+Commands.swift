import CMPV
import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#endif

// Bridges commands and properties to libmpv and preserves desired runtime settings.
package extension MPVSession {

    private static let numericLocale = Locale(identifier: "en_US_POSIX")

    private static let replayScalarProperties = [
        "volume",
        "mute",
        "speed",
        "vid",
        "aid",
        "sid",
        "secondary-sid",
        "audio-delay",
        "sub-delay",
        "secondary-sub-delay",
        "sub-visibility",
        "secondary-sub-visibility",
    ]

    // Raw mpv expansions use the same conversion as mpv_get_property_string.
    // These numeric, flag and track-selection values cannot contain a newline.
    private static let replayScalarExpansion = replayScalarProperties.map { "${=\($0)}" }.joined(separator: "\n")

    static func mpvPath(for url: URL) -> String {
        url.isFileURL ? url.path : url.absoluteString
    }

    static func format(_ number: Double) -> String {
        String(format: "%.6f", locale: numericLocale, number)
    }

    static func format(_ duration: Duration) -> String {
        format(duration.seconds)
    }

    // libmpv treats the first null pointer as the end of the command. Never submit a partial list.
    static func withCommandArguments(
        _ arguments: [String],
        duplicate: (String) -> UnsafeMutablePointer<CChar>? = { strdup($0) },
        _ command: (UnsafeMutablePointer<UnsafePointer<CChar>?>) -> Int32
    ) -> Int32 {
        guard !arguments.isEmpty else { return MPV_ERROR_INVALID_PARAMETER.rawValue }

        var pointers: [UnsafePointer<CChar>?] = []
        pointers.reserveCapacity(arguments.count + 1)
        defer {
            for case let pointer? in pointers {
                free(UnsafeMutablePointer(mutating: pointer))
            }
        }

        for argument in arguments {
            guard !argument.utf8.contains(0) else { return MPV_ERROR_INVALID_PARAMETER.rawValue }
            guard let pointer = duplicate(argument) else { return MPV_ERROR_NOMEM.rawValue }

            pointers.append(UnsafePointer(pointer))
        }
        pointers.append(nil)
        return command(&pointers)
    }

    private static func canonicalOptionName(_ name: String) -> String {
        let property = name.hasPrefix("options/") ? String(name.dropFirst("options/".count)) : name
        return switch property {
        case "video": "vid"
        case "audio": "aid"
        case "sub": "sid"
        default: property
        }
    }

    func performPropertySet(_ name: String, value: String) {
        let propertyName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !propertyName.isEmpty else { return }
        guard !isManagedOption(propertyName) else {
            enqueueIfOpen { $0.publish(.error(.reservedProperty(name: propertyName), fatal: false)) }

            return
        }

        setProperty(propertyName, to: value)
    }

    func isManagedOption(_ rawName: String) -> Bool {
        MPVOptionOwnership.isManaged(rawName, deinterlace: configuration.deinterlace)
    }

    func performCommand(_ name: String, arguments: [String], onStop: (MPVSession) -> Void = { $0.stop() }) {
        guard !name.isEmpty else {
            return
        }

        let parsed = MPVOptionOwnership.Command([name] + arguments)
        guard !parsed.tokens.contains(where: { $0.contains("\0") }) else {
            enqueueIfOpen { $0.publishCommandError(MPV_ERROR_INVALID_PARAMETER.rawValue, context: "Command") }
            return
        }

        if let property = parsed.protectedProperty {
            enqueueIfOpen { $0.publish(.error(.reservedProperty(name: property), fatal: false)) }

            return
        }

        if ["loadfile", "loadlist", "playlist-next", "playlist-prev", "playlist-play-index", "playlist-remove", "playlist-clear"]
            .contains(parsed.name)
        {
            enqueueIfOpen { session in
                session.publish(
                    .error(
                        .commandFailed(
                            context: name,
                            code: MPV_ERROR_INVALID_PARAMETER.rawValue,
                            message: "Use the typed load API so source identity and pending operations remain ordered."
                        ),
                        fatal: false
                    )
                )
            }

            return
        }

        if parsed.name == "stop" {
            // The session retains the source for replay. A native-only stop leaves
            // the old file marked as loaded and prevents play() from reopening it.
            guard parsed.arguments.isEmpty || parsed.arguments.elementsEqual(["keep-playlist"]) else {
                enqueueIfOpen { $0.publishCommandError(MPV_ERROR_INVALID_PARAMETER.rawValue, context: "Stop") }
                return
            }

            onStop(self)
            return
        }

        if parsed.name == "set",
           parsed.arguments.count == 2,
           let property = parsed.arguments.first,
           Self.canonicalOptionName(property) == "vid",
           let value = parsed.arguments.last
        {
            setProperty(property, to: value)
            return
        }

        command(parsed, allowsStoppedClient: true)
    }

    func recordPersistentCommandMutation(_ command: MPVOptionOwnership.Command) {
        let property: String

        if let name = command.property {
            recordPlaybackPolicyMutation(name)
            property = Self.canonicalOptionName(name)
        } else if command.name == "vf" || command.name == "af" {
            property = command.name
        } else {
            return
        }

        // File-local values, timeline actions, and renderer ownership must not
        // become configuration for a replacement client. Only real options are
        // read below; properties such as chapter and time-pos are not options.
        guard !property.isEmpty,
              !property.contains("/"),
              !MPVOptionOwnership.reservedProperties.contains(property),
              !MPVOptionOwnership.timelineProperties.contains(property),
              ![
                  "start",
                  "end",
                  "length",
                  "playlist-start",
                  "playlist-pos",
                  "playlist-pos-1",
                  "playlist-playing-pos"
              ].contains(property)
        else {
            return
        }

        commandMutatedOptions.insert(property)
        if ["vid", "aid", "sid", "secondary-sid"].contains(property) {
            trackSelectionRevisions[property, default: 0] &+= 1
            if let value = getString(property) {
                desiredProperties[property] = value
            }
        }
        renderingOptionsDirty = true
    }

    func snapshotRuntimeProperties() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard handle != nil else { return }

        let names = Self.replayScalarProperties
        lifecycleDiagnostics.engineActivity.propertyReads &+= 1
        let (_, expansion) = runCommandReturningValue(["expand-text", Self.replayScalarExpansion])
        let values: [String?] = if let fields = expansion?.stringValue?.components(separatedBy: "\n"), fields.count == names.count {
            // Unavailable scalar properties expand to an empty field.
            fields.map { $0.isEmpty ? nil : $0 }
        } else {
            names.map(getString)
        }

        for (name, value) in zip(names, values) {
            // Preserve the user's video selection while no surface is attached.
            if name == "vid", renderTarget == nil {
                continue
            }

            if configuration.cache.adaptsHLSBitrate, latestSnapshot.mediaInformation.container == "hls",
               ["vid", "aid"].contains(name), (desiredProperties[name] ?? "auto") == "auto"
            {
                // A selected variant is local to this playlist, not a user preference.
                continue
            }
            if let value {
                desiredProperties[name] = value
            }
        }

        if commandMutatedOptions.contains("af") {
            detachEqualizerForSnapshot()
        }
        for name in commandMutatedOptions.subtracting(names) {
            // Policy overrides are captured when accepted. Reading them here
            // could promote a temporary per-file value into global settings.
            guard !Self.automaticPlaybackPolicyOptions.contains(name) else { continue }

            if let value = getString("options/\(name)") {
                // Store the resolved value of add/cycle/list operations, never
                // replay a mutation that could compound after every stop.
                desiredProperties[name] = value
            }
        }
    }

    func applyDesiredProperties() {
        dispatchPrecondition(condition: .onQueue(queue))

        for (name, value) in desiredProperties {
            // These values apply only to the current native file. A recreated
            // client receives the persistent override or its new source policy.
            if name.hasPrefix("file-local-options/"),
               Self.automaticPlaybackPolicyOptions.contains(MPVOptionOwnership.normalizedProperty(name)) ||
               Self.fileLocalSelectionOptions.contains(MPVOptionOwnership.normalizedProperty(name))
            {
                continue
            }
            let status = setPropertyImmediately(name, to: value)

            if status < 0 {
                publishCommandError(status, context: "Restore \(name)")
            }
        }
    }

    func setInitialOption(_ name: String, value: String) throws(MPVPlayerError) {
        guard let handle else {
            throw .clientUnavailable
        }
        guard !name.contains("\0"), !value.contains("\0") else {
            throw .initializationFailed(
                context: "Set option",
                code: MPV_ERROR_INVALID_PARAMETER.rawValue,
                message: "Native option names and values cannot contain NUL bytes."
            )
        }

        try check(mpv_set_option_string(handle, name, value), context: "Set option \(name)")
    }

    func command(_ command: MPVOptionOwnership.Command, allowsStoppedClient: Bool = false) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else {
                return
            }

            if allowsStoppedClient {
                self.createStoppedClientForExplicitCommandIfNeeded()
            }

            // A display hold already set mpv's pause flag. Apply explicit clock
            // commands to the user's intent without briefly releasing the hold.
            let property = command.property.map(Self.canonicalOptionName)
            if self.playbackRequestIsActive, self.isPlaybackHeldForDisplay, property == "pause" {
                if command.name == "set", command.arguments.count == 2, let value = command.arguments.last,
                   value == "yes" || value == "no"
                {
                    self.setPlayingImmediately(value == "no")
                    return
                }
                if command.name == "cycle", command.arguments.count == 1 {
                    self.setPlayingImmediately(!self.shouldAutoPlay)
                    return
                }
            }

            let status = self.withExternalTrackFallback(for: property) {
                self.runCommand(command)
            }
            self.finishRawCommand(command, status: status)
            if status >= 0, command.name == "af" || property.map(MPVOptionOwnership.normalizedProperty) == "af" {
                self.userAudioFiltersChanged(fileLocal: property == "file-local-options/af")
            }
        }
    }

    func finishRawCommand(_ command: MPVOptionOwnership.Command, status: Int32) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard status >= 0 else {
            publishCommandError(status, context: command.tokens.first ?? "Command")
            return
        }

        if ["seek", "sub-seek", "frame-step", "frame-back-step", "revert-seek"].contains(command.name) {
            seeks.reset()
            retireSeekBuffering()
        } else if let property = command.property {
            didWriteProperty(Self.canonicalOptionName(property))
        }
    }

    func runCommand(_ arguments: [String]) -> Int32 {
        runCommand(MPVOptionOwnership.Command(arguments))
    }

    func runCommandReturningValue(_ arguments: [String]) -> (Int32, MPVNodeValue?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let handle else { return (MPV_ERROR_UNINITIALIZED.rawValue, nil) }

        var result = mpv_node()
        let status = Self.withCommandArguments(arguments) { mpv_command_ret(handle, $0, &result) }
        recordAcceptedCommand(.init(arguments), status: status)
        guard status >= 0 else { return (status, nil) }

        defer { mpv_free_node_contents(&result) }

        return (status, MPVNodeValue(copying: result))
    }

    func setProperty(_ name: String, to value: String) {
        enqueueIfOpen { $0.setPropertyImmediatelyOrDefer(name, to: value) }
    }

    func setPropertyImmediatelyOrDefer(_ name: String, to value: String, supersedesSelection: Bool = true) {
        dispatchPrecondition(condition: .onQueue(queue))

        // Reject before retaining desired settings as well as before the C call.
        // Otherwise a truncated name could evade option ownership validation.
        guard !name.contains("\0"), !value.contains("\0") else {
            publishCommandError(MPV_ERROR_INVALID_PARAMETER.rawValue, context: "Set property")
            return
        }

        // A rejected write must not become a replay setting or supersede an
        // outstanding track import or seek. Without a client, defer the write.
        let property = Self.canonicalOptionName(name)
        if handle != nil {
            let status = withExternalTrackFallback(for: property) {
                setPropertyImmediately(name, to: value)
            }
            guard status >= 0 else {
                publishCommandError(status, context: "Set \(name)")
                return
            }
        }

        if !MPVOptionOwnership.timelineProperties.contains(property), property != "file-local-options/af" {
            desiredProperties[property] = value
        }

        if supersedesSelection, ["vid", "aid", "sid", "secondary-sid"].contains(property) {
            trackSelectionRevisions[property, default: 0] &+= 1
        }

        if handle != nil {
            didWriteProperty(property)
            if property == "af" || property == "file-local-options/af" {
                userAudioFiltersChanged(fileLocal: property == "file-local-options/af")
            }
            recordPlaybackPolicyMutation(name)
        }

        if ["volume", "mute", "speed"].contains(property) {
            refreshAudioState()
            return
        }

        guard handle != nil else { return }

        if property == "vid" {
            continuePreloadIfPossible()
        } else if Self.textSubtitleSnapshotRefreshProperties.contains(property.lowercased()) {
            // `sub-text-snapshot` is a computed property. mpv updates the
            // value synchronously when subtitle settings change, but does not emit
            // a property-change notification for that dependency, so refresh
            // it explicitly for semantic-subtitle stream consumers.
            refreshTextSubtitleSnapshot()
        }
    }

    func setPropertyImmediately(_ name: String, to value: String) -> Int32 {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !name.contains("\0"), !value.contains("\0") else { return MPV_ERROR_INVALID_PARAMETER.rawValue }
        guard let handle else { return MPV_ERROR_UNINITIALIZED.rawValue }

        let effectiveValue = renderTarget == nil && ["vid", "video"].contains(MPVOptionOwnership.normalizedProperty(name)) ? "no" : value
        let status = native.setProperty(handle, name, effectiveValue)

        if status >= 0 {
            renderingOptionsDirty = true
        }

        return status
    }

    func getFlag(_ name: String) -> Bool? {
        guard let handle else { return nil }

        lifecycleDiagnostics.engineActivity.propertyReads &+= 1

        var value: Int32 = 0
        guard mpv_get_property(handle, name, MPV_FORMAT_FLAG, &value) >= 0 else { return nil }

        return value != 0
    }

    func getInt64(_ name: String) -> Int64? {
        guard let handle else { return nil }

        lifecycleDiagnostics.engineActivity.propertyReads &+= 1

        var value: Int64 = 0
        guard mpv_get_property(handle, name, MPV_FORMAT_INT64, &value) >= 0 else { return nil }

        return value
    }

    func getDouble(_ name: String) -> Double? {
        guard let handle else { return nil }

        lifecycleDiagnostics.engineActivity.propertyReads &+= 1

        var value: Double = 0
        guard mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0 else { return nil }

        return value.isFinite ? value : nil
    }

    func getString(_ name: String) -> String? {
        guard let handle else { return nil }

        lifecycleDiagnostics.engineActivity.propertyReads &+= 1
        guard let value = mpv_get_property_string(handle, name) else { return nil }

        defer { mpv_free(value) }

        return String(validatingCString: value)
    }

    func getNode(_ name: String) -> MPVNodeValue? {
        withNode(name) { MPVNodeValue(copying: $0) }
    }

    // The property and all of its child pointers are borrowed only for the
    // duration of read. Return owned values before freeing the native tree.
    internal func withNode<Result>(_ name: String, _ read: (mpv_node) -> Result) -> Result? {
        guard let handle else { return nil }

        lifecycleDiagnostics.engineActivity.propertyReads &+= 1

        var node = mpv_node()
        guard mpv_get_property(handle, name, MPV_FORMAT_NODE, &node) >= 0 else { return nil }

        defer { mpv_free_node_contents(&node) }

        return read(node)
    }

    func check(_ status: Int32, context: String) throws(MPVPlayerError) {
        guard status < 0 else { return }

        throw .initializationFailed(context: context, code: status, message: mpvErrorMessage(status))
    }

    func mpvErrorMessage(_ code: Int32) -> String {
        mpv_error_string(code).map { String(cString: $0) } ?? "Unknown mpv error"
    }

    // Close can run between command submission and the queued write or rejection.
    private func enqueueIfOpen(_ action: @escaping @Sendable (MPVSession) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }

            action(self)
        }
    }

    private func runCommand(_ command: MPVOptionOwnership.Command) -> Int32 {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let handle else { return MPV_ERROR_UNINITIALIZED.rawValue }

        let status = Self.withCommandArguments(command.tokens) { native.command(handle, $0) }
        recordAcceptedCommand(command, status: status)

        return status
    }

    private func didWriteProperty(_ name: String) {
        if name == "pause", playbackRequestIsActive, let paused = getFlag("pause") {
            // An explicit pause at keep-open EOF may not generate a notification.
            shouldAutoPlay = !paused
            isPaused = paused
            if isPlaybackHeldForDisplay, !paused {
                applyDisplayPause()
            }
            refreshState()
        }
        if MPVOptionOwnership.timelineProperties.contains(name) {
            seeks.reset()
            retireSeekBuffering()
        }
    }

    private func createStoppedClientForExplicitCommandIfNeeded() {
        dispatchPrecondition(condition: .onQueue(queue))

        guard handle == nil,
              isStoppedForResourceRelease,
              !needsSourceLoad,
              !playbackRequestIsActive
        else {
            return
        }

        // Explicit raw commands retain native option and command ordering even
        // after stop retired the old session. This idle client does not reopen
        // the source; ordinary view updates still respect the stopped latch.
        createHandle(allowStopped: true)
    }
}
