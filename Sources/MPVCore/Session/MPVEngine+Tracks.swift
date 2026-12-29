import CMPV
import Dispatch
import Foundation

public extension MPVSession {

    /// Loads a resource without blocking playback commands and returns its imported tracks.
    /// Requests wait for the current source to load. Cancellation, stop, and source replacement
    /// cancel outstanding work. Failed resources can be retried with the same descriptor.
    func loadExternalTrack(_ source: MPVExternalTrack) async throws -> MPVExternalTrackLoadResult {
        let cancellation = MPVOperationCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard !isClosed, sourceURL != nil, playbackRequestIsActive else {
                        continuation.resume(throwing: MPVPlayerError.clientUnavailable)
                        return
                    }

                    enqueueExternalTrack(
                        ExternalTrack(descriptor: source),
                        cancellation: cancellation,
                        continuation: continuation
                    )
                }
            }
        } onCancel: { [weak self] in
            cancellation.cancel()
            self?.queue.async { [weak self] in
                self?.cancelExternalTrackRequests(matching: cancellation)
            }
        }
    }
}

// Selects and restores media tracks and manages external-track file access.
package extension MPVSession {

    struct ExternalTrack {

        enum PreviousSelection {

            case disabled
            case selected(MPVMediaTrackIdentifier)
        }

        var descriptor: MPVExternalTrack
        // All streams exposed by this demuxer are selectable, including siblings
        // outside the category returned to the caller.
        var ids: [MPVMediaTrackIdentifier] = []
        var isLoaded = false
        var previousSelections: [MPVTrackType: PreviousSelection] = [:]

        var url: URL {
            descriptor.url
        }

        var type: MPVTrackType {
            descriptor.type
        }

        package init(descriptor: MPVExternalTrack) {
            self.descriptor = descriptor
        }

        init(url: URL, type: MPVTrackType, select: Bool, subtitleRole: MPVSubtitleRole) {
            descriptor = MPVExternalTrack(
                url: url,
                type: type,
                selection: select ? (type == .subtitle && subtitleRole == .secondary ? .secondarySubtitle : .selected) : .unselected
            )
        }
    }

    final class ExternalTrackRequest {

        var id: UInt64 = 0
        let generation: UInt64
        let track: ExternalTrack
        let cancellation: MPVOperationCancellation
        let restoring: Bool
        let selections: [String: Int]
        let selectionRevisions: [String: UInt64]
        var continuation: CheckedContinuation<MPVExternalTrackLoadResult, any Error>?
        var previousIDs: Set<MPVMediaTrackIdentifier>?
        var previousSelections: [String: String] = [:]
        var retryAfterReload = false

        init(
            generation: UInt64,
            track: ExternalTrack,
            cancellation: MPVOperationCancellation,
            restoring: Bool,
            selections: [String: Int],
            selectionRevisions: [String: UInt64],
            continuation: CheckedContinuation<MPVExternalTrackLoadResult, any Error>?
        ) {
            self.generation = generation
            self.track = track
            self.cancellation = cancellation
            self.restoring = restoring
            self.selections = selections
            self.selectionRevisions = selectionRevisions
            self.continuation = continuation
        }
    }

    private static func selectionProperty(for type: MPVTrackType) -> String {
        switch type {
        case .video: "vid"
        case .audio: "aid"
        case .subtitle: "sid"
        }
    }

    private static func selectionType(for name: String) -> MPVTrackType? {
        switch name {
        case "vid": .video
        case "aid": .audio
        case "sid", "secondary-sid": .subtitle
        default: nil
        }
    }

    /// Captures the selected tracks and input options after pending local commands finish.
    func externalPlaybackOptions() async -> MPVMediaPackagingOptions {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                var options = configuration.additionalOptions.filter {
                    MPVMediaPackagingOptions.sourceOptionNames.contains($0.key)
                        || $0.key.hasPrefix("sub-") || $0.key.hasPrefix("secondary-sub-")
                }

                // Trust settings and credentials may have changed since the player was created.
                // Keep implicit defaults out of the snapshot so they don't force local packaging.
                for name in ["tls-verify", "tls-ca-file", "referrer", "cookies", "cookies-file", "user-agent"] {
                    let value = handle == nil
                        ? desiredProperties[name] ?? options[name]
                        : getString("options/\(name)")
                    if options[name] == nil, desiredProperties[name] == nil {
                        if name == "tls-verify", value == "yes" {
                            continue
                        }
                        if name == "cookies", value == "no" {
                            continue
                        }
                        if name == "user-agent", value == "libmpv" {
                            continue
                        }
                    }
                    options[name] = value?.isEmpty == false ? value : nil
                }

                for name in [
                    "vid",
                    "aid",
                    "sid",
                    "secondary-sid",
                    "audio-delay",
                    "sub-delay",
                    "secondary-sub-delay",
                    "sub-visibility",
                    "secondary-sub-visibility"
                ] {
                    if name == "vid", renderTarget == nil {
                        options[name] = requestedVideoSelection
                        continue
                    }

                    if let value = getString(name) ?? desiredProperties[name] {
                        options[name] = value
                    }
                }

                let headers = getNode("options/http-header-fields")?.arrayValue?.compactMap(\.stringValue).filter { !$0.isEmpty }
                if handle != nil {
                    // mpv separates list items with commas. Keep literal commas inside header values.
                    options["http-header-fields"] = headers.flatMap { fields in
                        fields.isEmpty ? nil : fields.map { $0.replacingOccurrences(of: ",", with: "\\,") }.joined(separator: ",")
                    }
                } else if let pending = desiredProperties["http-header-fields"] {
                    options["http-header-fields"] = pending.isEmpty ? nil : pending
                }
                var packaging = MPVMediaPackagingOptions(mpv: options, httpHeaders: headers)
                packaging.equalizer = latestSnapshot.audioEqualizer
                if let rate = getInt64("audio-params/samplerate") ?? getInt64("current-tracks/audio/demux-samplerate"),
                   rate > 0, rate < packaging.equalizerSampleRate
                {
                    packaging.equalizerSampleRate = Int(rate)
                }
                packaging.allowsAutomaticHLSVideo = allowsAutomaticHLSVideo

                let tracks = getNode("track-list")?.arrayValue ?? []

                packaging.hasSelectedExternalTracks = Self.parseTracks(.array(tracks))
                    .contains { track in
                        guard track.isSelected, track.isExternal else {
                            return false
                        }

                        return track.type != .subtitle || options[(track.subtitleRole ?? .primary).visibilityProperty] != "no"
                    }

                for (property, type) in [("vid", "video"), ("aid", "audio")] {
                    guard let selected = options[property],
                          let id = Int64(selected),
                          let track = tracks.first(
                              where: {
                                  $0.mapValue?["type"]?.stringValue == type && $0.mapValue?["id"]?.integerValue == id
                              }
                          )?.mapValue,
                          let index = track["ff-index"]?.integerValue,
                          let nativeIndex = Int32(exactly: index)
                    else {
                        if options[property] != "no", options[property] != "-2", options[property] != "auto" {
                            packaging.renderingReasons.insert(.trackSelection)
                        }

                        continue
                    }

                    if property == "vid" {
                        packaging.videoIndex = nativeIndex
                    } else {
                        packaging.audioIndex = nativeIndex
                    }
                }

                if packaging.requiresRenderer {
                    packaging.mpv["af"] = desiredProperties["af"] ?? configuration.additionalOptions["af"]
                }
                continuation.resume(returning: packaging)
            }
        }
    }

    func selectTrack(_ id: MPVMediaTrackIdentifier) {
        if id.type == .subtitle {
            selectSubtitle(id, for: .primary)
        } else {
            setProperty(Self.selectionProperty(for: id.type), to: String(id.mpvID))
        }
    }

    func selectSubtitle(_ id: MPVMediaTrackIdentifier?, for role: MPVSubtitleRole = .primary) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }

            if let id {
                guard id.type == .subtitle,
                      Self.parseTracks(self.getNode("track-list")).contains(where: { $0.id == id })
                else {
                    self.publish(.error(.invalidSubtitleTrack(id), fatal: false))
                    return
                }
            }

            self.selectSubtitleImmediatelyOrDefer(id, for: role)
        }
    }

    func disableTrack(_ type: MPVTrackType) {
        setProperty(Self.selectionProperty(for: type), to: "no")
    }

    func loadExternalTrack(
        _ url: URL,
        type: MPVTrackType,
        select: Bool,
        subtitleRole: MPVSubtitleRole = .primary
    ) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else {
                return
            }

            self.enqueueExternalTrack(.init(url: url, type: type, select: select, subtitleRole: subtitleRole))
        }
    }

    func setAudioDelay(_ delay: Duration) {
        setProperty("audio-delay", to: Self.format(delay))
    }

    func setSubtitleDelay(_ delay: Duration, for role: MPVSubtitleRole = .primary) {
        setProperty(role.delayProperty, to: Self.format(delay))
    }

    func setSubtitlesVisible(_ visible: Bool, for role: MPVSubtitleRole) {
        setProperty(role.visibilityProperty, to: visible ? "yes" : "no")
    }

    func loadPendingExternalTracks() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isFileLoaded else {
            return
        }

        // Retained descriptors outlive a native file. Their loaded flag is
        // cleared on teardown and reload, so replay needs no separate copy.
        for track in externalTracks where !track.isLoaded {
            enqueueExternalTrack(track, restoring: true)
        }
        startNextExternalTrackRequest()
    }

    func stopExternalSecurityScopedAccess() {
        let loadingURL = activeExternalTrackRequest?.track.url
        for url in externalSecurityScopedURLs where url != loadingURL {
            platform.endSourceAccess(url)
        }

        externalSecurityScopedURLs = Set(externalSecurityScopedURLs.filter { $0 == loadingURL })
    }

    func enqueueExternalTrack(
        _ track: ExternalTrack,
        restoring: Bool = false,
        cancellation: MPVOperationCancellation = .init(),
        continuation: CheckedContinuation<MPVExternalTrackLoadResult, any Error>? = nil
    ) {
        dispatchPrecondition(condition: .onQueue(queue))

        let source = track.descriptor
        let requests = externalTrackRequests + [activeExternalTrackRequest].compactMap(\.self)
        let known = externalTracks.map(\.descriptor) + requests.filter {
            $0.generation == currentGeneration && !$0.cancellation.isCancelled
        }
        .map(\.track.descriptor)
        let conflicts = known.contains { existing in
            guard existing.type == source.type else {
                return false
            }

            if let id = source.clientID, existing.clientID == id, existing.url != source.url {
                return true
            }
            return existing.url == source.url && existing.clientID != nil && source.clientID != nil && existing.clientID != source.clientID
        }
        if conflicts || (source.selection == .secondarySubtitle && source.type != .subtitle)
            || [source.url.absoluteString, source.clientID, source.title, source.language]
            .compactMap(\.self)
            .contains(where: { $0.contains("\0") })
        {
            let error = MPVPlayerError.externalTrackFailed(
                source,
                code: MPV_ERROR_INVALID_PARAMETER.rawValue,
                message: "Invalid or conflicting external-track descriptor."
            )
            continuation?.resume(throwing: error)
            publish(.error(error, fatal: false))
            return
        }

        var selections: [String: Int] = [:]
        if restoring {
            for name in ["vid", "aid", "sid", "secondary-sid"] {
                guard let type = Self.selectionType(for: name),
                      let id = desiredProperties[name].flatMap(Int.init),
                      let index = track.ids.filter({ $0.type == type }).firstIndex(where: { $0.mpvID == id })
                else {
                    continue
                }

                selections[name] = index
            }
        } else if source.selection != .unselected {
            let name = source.selection == .secondarySubtitle ? "secondary-sid" : Self.selectionProperty(for: source.type)
            selections[name] = 0
        }

        let request = ExternalTrackRequest(
            generation: currentGeneration,
            track: track,
            cancellation: cancellation,
            restoring: restoring,
            selections: selections,
            selectionRevisions: trackSelectionRevisions,
            continuation: continuation
        )
        if restoring {
            // Recreate the previous track layout before a new import can claim
            // an ID still referenced by a retained selection.
            insertAfterRestorations(request)
        } else {
            externalTrackRequests.append(request)
            startNextExternalTrackRequest()
        }
    }

    func startNextExternalTrackRequest() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard activeExternalTrackRequest == nil, isFileLoaded, let handle, !isClosed, !externalTrackRequests.isEmpty else {
            return
        }

        let request = externalTrackRequests.removeFirst()
        request.id = nextNativeCommandID
        nextNativeCommandID &+= 1
        activeExternalTrackRequest = request

        guard request.generation == currentGeneration, !request.cancellation.isCancelled else {
            finishExternalTrackRequest(request, status: MPV_ERROR_COMMAND.rawValue)
            return
        }

        let track = request.track
        startExternalSecurityScopedAccessIfNeeded(for: track.url)
        let nativeTracks = Self.parseTracks(getNode("track-list"))
        request.previousIDs = Set(nativeTracks.map(\.id))
        for name in ["vid", "aid", "sid", "secondary-sid"] {
            request.previousSelections[name] = desiredProperties[name] ?? getString(name)
        }

        if nativeTracks.contains(where: { $0.type == track.type && $0.isExternal && $0.externalURL == track.url }) {
            finishExternalTrackRequest(request, status: 0)
            return
        }

        // The public playback URL can still resolve the owning session's factory.
        // Bind a fresh external reader even when the caller supplied only that URL.
        var source = track.descriptor.source
        if source.open == nil, let mediaSource, mediaSource.url == source.url {
            source = mediaSource
        }
        let path = platform.mediaPath(bindStream(source, as: .external))
        let commandName = track.type == .subtitle ? "sub-add" : "\(track.type.rawValue)-add"
        let arguments = [commandName, path, "auto", track.descriptor.title ?? "", track.descriptor.language ?? ""]
        let status = Self.withCommandArguments(arguments) { mpv_command_async(handle, request.id, $0) }
        if status < 0 {
            finishExternalTrackRequest(request, status: status)
        }
    }

    func finishExternalTrackRequest(_ request: ExternalTrackRequest, status: Int32) {
        guard activeExternalTrackRequest === request else {
            return
        }

        activeExternalTrackRequest = nil
        defer {
            startNextExternalTrackRequest()
        }

        guard request.generation == currentGeneration, !request.cancellation.isCancelled else {
            if request.generation == currentGeneration, isFileLoaded, !request.retryAfterReload {
                discardTracksAdded(by: request, from: externalTracks(at: request.track.url))
            }
            request.continuation?.resume(throwing: CancellationError())
            request.continuation = nil
            releaseUnusedExternalAccess(for: request.track.url)
            return
        }

        if request.retryAfterReload {
            // The reply belongs to the old file. Retry in order, retaining the
            // caller's cancellation token and the revisions from the original request.
            request.retryAfterReload = false
            request.previousIDs = nil
            request.previousSelections.removeAll()
            insertAfterRestorations(request)
            return
        }

        // mpv discovers every stream in a container, even when only one category was requested.
        let resourceTracks = externalTracks(at: request.track.url)
        let added = resourceTracks.filter { $0.type == request.track.type }
        let streamFailure = streams.entry(for: request.track.url)?.failure
        guard status >= 0, !added.isEmpty, streamFailure == nil else {
            discardTracksAdded(by: request, from: resourceTracks)
            if let index = externalTracks
                .firstIndex(where: { !$0.isLoaded && $0.url == request.track.url && $0.type == request.track.type })
            {
                // A replay that cannot restore a resource keeps its available selection.
                for name in request.selections.keys where shouldApplySelection(name, for: request) {
                    if let desired = desiredProperties[name] {
                        let fallback = selectionWhileRestoring(desired, for: name)
                        desiredProperties[name] = fallback
                        _ = setPropertyImmediately(name, to: fallback)
                    }
                }
                externalTracks.remove(at: index)
            }
            let code = status < 0 ? status : (streamFailure == nil ? MPV_ERROR_NOTHING_TO_PLAY.rawValue : MPV_ERROR_GENERIC.rawValue)
            let error = MPVPlayerError.externalTrackFailed(
                request.track.descriptor,
                code: code,
                message: streamFailure ?? mpvErrorMessage(code)
            )
            request.continuation?.resume(throwing: error)
            request.continuation = nil
            publish(.error(error, fatal: false))
            if let streamFailure {
                retireFailedExternalTracks(at: request.track.url, message: streamFailure)
            }
            releaseUnusedExternalAccess(for: request.track.url)
            return
        }

        var registered = request.track
        // Multiple categories can be requested from the same resource. Keep
        // a single owner for selection replay and fallback across descriptors.
        let owner = externalTracks.first { $0.isLoaded && $0.url == registered.url }
        registered.ids = owner == nil || owner?.type == registered.type ? resourceTracks.map(\.id) : []
        registered.isLoaded = true
        if let index = externalTracks.firstIndex(where: { $0.url == registered.url && $0.type == registered.type }) {
            let existing = externalTracks[index]
            registered.previousSelections = existing.previousSelections
            let previous = existing.descriptor
            let descriptor = registered.descriptor
            registered.descriptor = .init(
                source: descriptor.source.open == nil ? previous.source : descriptor.source,
                type: descriptor.type,
                clientID: descriptor.clientID ?? previous.clientID,
                title: descriptor.title ?? previous.title,
                language: descriptor.language ?? previous.language,
                selection: descriptor.selection
            )
            externalTracks[index] = registered
        } else {
            externalTracks.append(registered)
        }

        restoreSelections(after: request)
        for name in ["vid", "aid", "sid", "secondary-sid"] {
            guard let index = request.selections[name],
                  let type = Self.selectionType(for: name),
                  shouldApplySelection(name, for: request)
            else {
                continue
            }

            let candidates = resourceTracks.filter { $0.type == type }
            guard candidates.indices.contains(index) else { continue }

            if type == .subtitle {
                selectSubtitleImmediatelyOrDefer(candidates[index].id, for: name == "sid" ? .primary : .secondary, from: request)
            } else {
                setPropertyImmediatelyOrDefer(name, to: String(candidates[index].mpvID), supersedesSelection: false)
            }
        }
        refreshMediaInformation()
        refreshTextSubtitleSnapshot()
        let result = MPVExternalTrackLoadResult(
            source: request.track.descriptor,
            generation: currentGeneration,
            tracks: latestSnapshot.mediaInformation.tracks.filter { $0.type == registered.type && $0.externalURL == registered.url }
        )
        publish(.externalTrackLoaded(result))
        request.continuation?.resume(returning: result)
        request.continuation = nil
    }

    func cancelExternalTrackRequests(matching cancellation: MPVOperationCancellation? = nil, discardingNativeRequest: Bool = false) {
        let canceled = externalTrackRequests.filter { cancellation == nil || $0.cancellation === cancellation }
        externalTrackRequests.removeAll { cancellation == nil || $0.cancellation === cancellation }
        for request in canceled {
            request.cancellation.cancel()
            request.continuation?.resume(throwing: CancellationError())
            request.continuation = nil
            releaseUnusedExternalAccess(for: request.track.url)
        }
        if let request = activeExternalTrackRequest, cancellation == nil || request.cancellation === cancellation {
            request.cancellation.cancel()
            if let handle {
                mpv_abort_async_command(handle, request.id)
            }
            request.continuation?.resume(throwing: CancellationError())
            request.continuation = nil
            if discardingNativeRequest {
                activeExternalTrackRequest = nil
            }
        }
    }

    func releaseUnusedExternalAccess(for url: URL) {
        guard activeExternalTrackRequest?.track.url != url else { return }

        if !externalTracks.contains(where: { $0.url == url && $0.isLoaded }) {
            streams.remove(url)
        }
        if !externalTracks.contains(where: { $0.url == url }), !externalTrackRequests.contains(where: { $0.track.url == url }),
           externalSecurityScopedURLs.remove(url) != nil
        {
            platform.endSourceAccess(url)
        }
    }

    @discardableResult
    func retireFailedExternalTracks(at url: URL, message: String) -> Bool {
        let failed = externalTracks.filter { $0.url == url && $0.isLoaded }
        guard !failed.isEmpty else { return false }

        let live = Self.parseTracks(getNode("track-list"))
        let tracks = live.isEmpty ? latestSnapshot.mediaInformation.tracks : live
        let destination = seeks.pendingDestination()
            ?? .init(position: getDouble("time-pos").flatMap(Duration.init(mpvSeconds:)) ?? lastPosition, precision: .exact)
        let failedIDs = Set(failed.flatMap(\.ids)).union(tracks.filter { $0.isExternal && $0.externalURL == url }.map(\.id))
        externalTracks.removeAll { $0.url == url && $0.isLoaded }
        var reload = false
        for type in [MPVTrackType.audio, .video] {
            let previous = failed.first(where: { !$0.ids.isEmpty })?.previousSelections[type]
            if switchFromFailedTrack(type, failedIDs: failedIDs, previous: previous, in: tracks) {
                reload = lastSeekable
            }
        }
        for id in failedIDs {
            for name in id.type == .subtitle ? ["sid", "secondary-sid"] : [Self.selectionProperty(for: id.type)]
                where desiredProperties[name] == String(id.mpvID)
            {
                desiredProperties.removeValue(forKey: name)
            }
            removeNativeTrack(id)
        }
        for track in failed {
            publish(.error(.externalTrackFailed(track.descriptor, code: MPV_ERROR_GENERIC.rawValue, message: message), fatal: false))
        }
        releaseUnusedExternalAccess(for: url)
        if reload {
            // A failed selected demuxer can end all playback, even with playable embedded tracks.
            // Reopen at the in-flight seek or playhead, preserving pause, selections and queued imports.
            if let request = activeExternalTrackRequest, let handle {
                if request.track.url == url {
                    cancelExternalTrackRequests(matching: request.cancellation)
                } else {
                    request.retryAfterReload = true
                    mpv_abort_async_command(handle, request.id)
                }
            }
            reloadCurrentSource(at: destination)
            return true
        }
        refreshMediaInformation()
        refreshTextSubtitleSnapshot()
        return false
    }

    // An imported track may sit unselected through several changes. Capture what
    // it replaces at selection time, preserving the fallback within the same mix.
    func withExternalTrackFallback(for property: String?, _ write: () -> Int32) -> Int32 {
        guard let name = property, let type = Self.selectionType(for: name), type != .subtitle,
              externalTracks.contains(where: \.isLoaded),
              let current = getString(name) else { return write() }

        // A raw cycle command resolves its destination only after the write.
        let status = write()
        guard status >= 0, let requested = getString(name).flatMap(Int.init),
              let index = externalTracks.firstIndex(where: { track in
                  track.isLoaded && track.ids.contains(.init(type: type, mpvID: requested))
              }) else { return status }

        if current == "no" || current == "-2" {
            externalTracks[index].previousSelections[type] = .disabled
        } else if let number = Int(current), number >= 0 {
            let previous = MPVMediaTrackIdentifier(type: type, mpvID: number)
            if !externalTracks[index].ids.contains(previous) {
                externalTracks[index].previousSelections[type] = .selected(previous)
            }
        }
        return status
    }

    func selectionWhileRestoring(_ value: String, for name: String) -> String {
        guard let number = Int(value), let type = Self.selectionType(for: name),
              let pending = externalTracks.first(where: { $0.ids.contains(.init(type: type, mpvID: number)) }),
              !pending.isLoaded else { return value }
        guard type != .subtitle else { return "no" }

        switch pending.previousSelections[type] {
        case .disabled:
            return "no"
        case let .selected(previous) where !externalTracks.contains(where: { !$0.isLoaded && $0.ids.contains(previous) }):
            return String(previous.mpvID)
        default:
            return "auto"
        }
    }

    private func insertAfterRestorations(_ request: ExternalTrackRequest) {
        let index = externalTrackRequests.firstIndex { !$0.restoring } ?? externalTrackRequests.endIndex
        externalTrackRequests.insert(request, at: index)
    }

    // Only explicit selections advance the revision. A later import takes
    // precedence while queued, but canceling it leaves earlier choices intact.
    private func shouldApplySelection(_ name: String, for request: ExternalTrackRequest) -> Bool {
        guard trackSelectionRevisions[name, default: 0] == request.selectionRevisions[name, default: 0] else { return false }

        return !externalTrackRequests.contains {
            !$0.restoring && $0.generation == currentGeneration && $0.selections[name] != nil && !$0.cancellation.isCancelled
        }
    }

    private func switchFromFailedTrack(
        _ type: MPVTrackType,
        failedIDs: Set<MPVMediaTrackIdentifier>,
        previous: ExternalTrack.PreviousSelection?,
        in tracks: [MPVMediaTrack]
    ) -> Bool {
        let slot = Self.selectionProperty(for: type)
        let selected = tracks.first { $0.type == type && $0.isSelected }?.mpvID ?? desiredProperties[slot].flatMap(Int.init)
        guard let selected, failedIDs.contains(.init(type: type, mpvID: selected)) else { return false }

        let alternatives = tracks.filter { $0.type == type && !failedIDs.contains($0.id) }
        let value: String
        switch previous {
        case .disabled:
            value = "no"
        case let .selected(id) where alternatives.contains(where: { $0.id == id }):
            value = String(id.mpvID)
        default:
            let fallback = alternatives.first(where: { !$0.isExternal && $0.isDefault }) ?? alternatives.first
            value = fallback.map { String($0.mpvID) } ?? "auto"
        }
        desiredProperties[slot] = value
        _ = setPropertyImmediately(slot, to: value)
        return true
    }

    private func discardTracksAdded(by request: ExternalTrackRequest, from tracks: [MPVMediaTrack]) {
        // Cancellation or a reader failure can race with native track discovery.
        guard let previousIDs = request.previousIDs else { return }

        let added = tracks.filter { !previousIDs.contains($0.id) }
        guard !added.isEmpty else { return }

        for track in added {
            removeNativeTrack(track.id)
        }
        restoreSelections(after: request)
        refreshMediaInformation()
    }

    private func removeNativeTrack(_ id: MPVMediaTrackIdentifier) {
        _ = runCommand([id.type == .subtitle ? "sub-remove" : "\(id.type.rawValue)-remove", String(id.mpvID)])
    }

    private func selectSubtitleImmediatelyOrDefer(
        _ id: MPVMediaTrackIdentifier?,
        for role: MPVSubtitleRole = .primary,
        from request: ExternalTrackRequest? = nil
    ) {
        dispatchPrecondition(condition: .onQueue(queue))

        if let id {
            // mpv cannot decode the same track in both slots. Explicitly
            // move it, and retain the resulting Off state for recreation.
            let other = role.other.selectionProperty
            let selected = getString(other) ?? desiredProperties[other]

            if selected == String(id.mpvID) {
                // A delayed import cannot move a track out of a role the user just chose.
                if let request, trackSelectionRevisions[other, default: 0] != request.selectionRevisions[other, default: 0] {
                    return
                }
                setPropertyImmediatelyOrDefer(other, to: "no", supersedesSelection: request == nil)
            }
        }

        setPropertyImmediatelyOrDefer(
            role.selectionProperty,
            to: id.map { String($0.mpvID) } ?? "no",
            supersedesSelection: request == nil
        )
    }

    private func externalTracks(at url: URL) -> [MPVMediaTrack] {
        Self.parseTracks(getNode("track-list")).filter { $0.isExternal && $0.externalURL == url }
    }

    private func restoreSelections(after request: ExternalTrackRequest) {
        // Adding with "auto" normally preserves selection. Explicitly restore it
        // for native auto-selection cases, including selections made during I/O.
        var selections = request.previousSelections
        for (name, value) in desiredProperties where ["vid", "aid", "sid", "secondary-sid"].contains(name) {
            selections[name] = value
        }
        if selections["sid"] != nil, selections["secondary-sid"] != nil {
            _ = setPropertyImmediately("sid", to: "no")
            _ = setPropertyImmediately("secondary-sid", to: "no")
        }
        for name in ["vid", "aid", "sid", "secondary-sid"] {
            guard let value = selections[name] else {
                continue
            }

            _ = setPropertyImmediately(name, to: selectionWhileRestoring(value, for: name))
        }
    }

    private func startExternalSecurityScopedAccessIfNeeded(for url: URL) {
        guard url.isFileURL, !externalSecurityScopedURLs.contains(url), platform.beginSourceAccess(url) else {
            return
        }

        externalSecurityScopedURLs.insert(url)
    }
}
