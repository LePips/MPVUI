import CMPV
import Dispatch
import Foundation

// Collects lifecycle and playback diagnostics and processes native output logs.
package extension MPVSession {

    static let audioStartupObservationID = UInt64.max - 2

    static func nativeOutputRejectionReason(_ log: MPVLogMessage) -> String? {
        let reason = MPVNativeDiagnosticParser.payload(
            log,
            sentinel: "MPVUI_NATIVE_DOLBY_VISION_UNSUPPORTED:",
            allowsDecoder: true
        ) ?? MPVNativeDiagnosticParser.payload(log, sentinel: "MPVUI_NATIVE_VIDEO_UNSUPPORTED:")

        return reason.flatMap { $0.isEmpty ? nil : $0 }
    }

    func lifecycleSnapshot() async -> MPVEngineLifecycleDiagnostics {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.lifecycleDiagnostics ?? .init())
            }
        }
    }

    /// One-shot rendered-pixel inspection for integration validation. PiP uses
    /// native frame delivery and never calls this diagnostic.
    func renderedScreenshotForTesting() async -> MPVNodeValue? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }

                let (status, value) = self.runCommandReturningValue(["screenshot-raw", "window", "bgr0"])
                continuation.resume(returning: status >= 0 ? value : nil)
            }
        }
    }

    func recordAcceptedCommand(_ command: MPVOptionOwnership.Command, status: Int32) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard status >= 0 else { return }

        recordPersistentCommandMutation(command)

        switch command.name {
        case "loadfile":
            lifecycleDiagnostics.loadCommands &+= 1
        case "seek":
            lifecycleDiagnostics.seekCommands &+= 1
        case "stop", "quit", "quit-watch-later":
            // mpv processes transport commands during hooks, but cannot finish
            // unloading until every client releases its pending continuation.
            releasePendingPreload()
        default:
            break
        }
    }

    func handleLogMessage(_ event: mpv_event) {
        guard let data = event.data else {
            return
        }

        let message = data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
        // A graph can fail asynchronously when its first frame arrives.
        if let label = equalizer.label, equalizer.installed != nil, !equalizer.failed,
           let text = message.text, strstr(text, "Disabling filter ") != nil, strstr(text, label) != nil
        {
            equalizer.failed = true
            publish(.audioEqualizer(latestSnapshot.audioEqualizer, .unavailable))
        }
        // Check borrowed bytes before allocating Swift strings. Even the two
        // diagnostic sources emit ordinary messages without a capability marker.
        let diagnosticSource = message.prefix.map {
            strcmp($0, "ffmpeg/video") == 0 || (videoOutput == .sampleBuffer && strcmp($0, "vo/avfoundation") == 0)
        } ?? false
        let carriesNativeDiagnostics = diagnosticSource && message.text.map { strstr($0, "MPVUI_") != nil } == true
        guard configuration.logLevel != .none || carriesNativeDiagnostics else {
            return
        }

        let level = message.level.flatMap {
            MPVSessionConfiguration.LogLevel(rawValue: String(cString: $0))
        } ?? .info
        let shouldPublish = level.diagnosticPriority > 0 && level.diagnosticPriority <= configuration.logLevel.diagnosticPriority
        guard shouldPublish || carriesNativeDiagnostics else {
            return
        }

        // Copy before retiring a rejected native handle invalidates event data.
        let log = MPVLogMessage(
            prefix: message.prefix.map { String(cString: $0) } ?? "mpv",
            level: level,
            message: message.text.map { String(cString: $0) } ?? ""
        )

        // Ignored native logs can interleave related reconfiguration events.
        // Only a log that reaches a consumer needs an ordering boundary.
        flushPropertySnapshots()

        guard carriesNativeDiagnostics else {
            publish(.log(log))
            return
        }

        if isRequestedPlaylistEntryActive, let hardware = MPVPlaybackDiagnosticsParser.videoToolboxSession(log) {
            updateVideoToolboxSession(hardware, hardwareDecoder: getString("hwdec-current"))
        }

        if videoOutput == .sampleBuffer,
           isRequestedPlaylistEntryActive,
           dolbyVisionResolver.consume(log: log)
        {
            refreshMediaInformation()
        }

        if videoOutput == .sampleBuffer,
           !didRejectNativeOutput,
           let reason = Self.nativeOutputRejectionReason(log),
           Self.nativeDiagnosticMatchesCurrentEntry(requested: requestedPlaylistEntryID, active: activePlaylistEntryID),
           sourceURL != nil
        {
            // Retire the rejected client without changing the configured renderer.
            // A later explicit load may retry using the same native surface.
            didRejectNativeOutput = true
            destroyHandle(preservePlayback: false)
            needsSourceLoad = false
            playbackRequestIsActive = false
            isLoading = false
            isFileLoaded = false
            publishFatalError(.nativeVideoOutputUnavailable(reason))
        }

        if shouldPublish {
            publish(.log(log))
        }
    }

    // Observe only until the first advance. Querying PTS on every position
    // change would add a synchronous libmpv round trip throughout playback.
    func observeAudioStartup() {
        guard let handle, let nativeLoadStart, !isPaused, audioStartupLoadTime == nil,
              playbackDiagnostics.audio.output != nil, playbackDiagnostics.firstAudioClockAdvanceSeconds == nil
        else { return }

        if mpv_observe_property(handle, Self.audioStartupObservationID, "audio-pts", MPV_FORMAT_DOUBLE) >= 0 {
            audioStartupLoadTime = nativeLoadStart
        }
    }

    func cancelAudioStartupObservation() {
        guard audioStartupLoadTime != nil else { return }

        audioStartupLoadTime = nil
        initialAudioPTS = nil
        if let handle {
            mpv_unobserve_property(handle, Self.audioStartupObservationID)
        }
    }

    func observeAudioClock(_ pts: Double?) {
        guard let audioStartupLoadTime, let handle, isRequestedPlaylistEntryActive,
              isFileLoaded, !isSeeking, !isPaused, let pts, pts.isFinite
        else { return }
        guard let initialAudioPTS else {
            self.initialAudioPTS = pts
            return
        }
        guard pts > initialAudioPTS else { return }

        let now = mpv_get_time_ns(handle)
        cancelAudioStartupObservation()
        guard now >= audioStartupLoadTime else { return }

        playbackDiagnostics.firstAudioClockAdvanceSeconds = Double(now - audioStartupLoadTime) / 1_000_000_000
        publish(.diagnostics(playbackDiagnostics))
    }

    func setDiagnosticsEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, self.isDiagnosticsEnabled != enabled else { return }

            self.isDiagnosticsEnabled = enabled
            self.publish(.diagnostics(self.playbackDiagnostics))

            if enabled {
                self.refreshPlaybackDiagnostics()
            } else {
                self.cancelAudioStartupObservation()
                self.nativeLoadStart = nil
            }

            self.startDiagnosticsTimer()
        }
    }

    func startDiagnosticsTimer() {
        guard isDiagnosticsEnabled, handle != nil, isFileLoaded, !isPaused, !isIdle, !didReachEnd, fatalPlaybackError == nil else {
            diagnosticsTimer?.cancel()
            diagnosticsTimer = nil
            return
        }
        guard diagnosticsTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Opt-in and playback restart already refresh synchronously. Avoid
        // immediately repeating the same native queries on timer creation.
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500), leeway: .milliseconds(100))

        timer.setEventHandler { [weak self] in
            guard let self, self.isRequestedPlaylistEntryActive, self.isFileLoaded else { return }

            self.refreshPlaybackDiagnostics()
        }

        diagnosticsTimer = timer
        timer.resume()
    }

    func refreshPlaybackDiagnostics() {
        guard isDiagnosticsEnabled, handle != nil else { return }

        lifecycleDiagnostics.engineActivity.diagnosticsSnapshots &+= 1

        var result = playbackDiagnostics
        result.stalls = stallTracker.snapshot()

        result.audio = audioDiagnostics()

        result.decoderDroppedFrames = MPVPlaybackDiagnosticsParser.nonnegative(getInt64("decoder-frame-drop-count"))
        result.outputDroppedFrames = MPVPlaybackDiagnosticsParser.nonnegative(getInt64("frame-drop-count"))
        result.mistimedFrames = MPVPlaybackDiagnosticsParser.nonnegative(getInt64("mistimed-frame-count"))
        result.delayedFrames = MPVPlaybackDiagnosticsParser.nonnegative(getInt64("vo-delayed-frame-count"))
        result.audioVideoDriftSeconds = MPVPlaybackDiagnosticsParser.finite(getDouble("avsync"))
        result.totalAudioVideoCorrectionSeconds = MPVPlaybackDiagnosticsParser.finite(getDouble("total-avsync-change"))
        result.containerFramesPerSecond = MPVPlaybackDiagnosticsParser.finite(getDouble("container-fps"))
        result.estimatedFilterFramesPerSecond = MPVPlaybackDiagnosticsParser.finite(getDouble("estimated-vf-fps"))
        result.nominalDisplayFramesPerSecond = MPVPlaybackDiagnosticsParser.finite(getDouble("display-fps"))
        result.estimatedDisplayFramesPerSecond = MPVPlaybackDiagnosticsParser.finite(getDouble("estimated-display-fps"))

        let passes = (videoOutput == .metal || videoOutput == .gpu)
            ? withNode("vo-passes", MPVPlaybackDiagnosticsParser.renderPasses) : nil
        result.freshRenderPasses = passes?.fresh
        result.redrawRenderPasses = passes?.redraw

        let statistics = videoOutput == .sampleBuffer
            ? withNode("avfoundation-video-statistics", MPVPlaybackDiagnosticsParser.nativeStatistics) : nil
        result.nativeOutputStatistics = statistics?.output
        if result.firstVideoEnqueueSeconds == nil, let nativeLoadStart,
           let enqueued = statistics?.firstEnqueue,
           enqueued >= nativeLoadStart, isRequestedPlaylistEntryActive, isFileLoaded, hasPlaybackStarted
        {
            result.firstVideoEnqueueSeconds = Double(enqueued - nativeLoadStart) / 1_000_000_000
        }

        let hardwareDecoder = getString("hwdec-current")
        result.decoder = decoderDiagnostics(hardwareDecoder: hardwareDecoder)

        result.deinterlace = MPVRenderingOptions.deinterlaceStatus(
            policy: configuration.deinterlace,
            interlaced: getFlag("video-frame-info/interlaced"),
            hardwareDecoder: hardwareDecoder,
            automaticFilterIsActive: getFlag("deinterlace-active")
        )

        // Filter-output cadence is a decoded cadence estimate only if the filter
        // chain has no configured processing capable of changing timestamps.
        if let cadence = result.estimatedFilterFramesPerSecond,
           configuration.deinterlace.mode == .disabled,
           getNode("vf")?.arrayValue?.isEmpty == true
        {
            result.estimatedDecodedFramesPerSecond = cadence
        } else {
            result.estimatedDecodedFramesPerSecond = nil
        }

        if renderingOptionsDirty, let resolution = renderingResolution {
            var effective: [String: String] = [:]

            for name in resolution.options.keys {
                if let value = getString(name) {
                    effective[name] = value
                }
            }

            if !resolution.shaderPaths.isEmpty {
                effective["glsl-shaders"] = getNode("glsl-shaders")?.arrayValue?
                    .compactMap(\.stringValue)
                    .map { $0.hasPrefix("memory://") ? "inline GLSL" : $0 }
                    .joined(separator: ":")
            }

            result.renderingQuality = MPVRenderingQualityStatus(
                requested: requestedRenderingQuality,
                resolvedPreset: resolution.preset,
                backend: videoOutput,
                effectiveOptions: effective,
                unsupportedFeatures: resolution.unsupportedFeatures
            )

            renderingOptionsDirty = false
        }

        result.fallbackReasons = diagnosticFallbackReasons(result)
        result.engineActivity = lifecycleDiagnostics.engineActivity
        playbackDiagnostics = result
        publish(.diagnostics(result))
    }

    func refreshAudioDiagnostics() {
        guard handle != nil else { return }

        let audio = audioDiagnostics()
        guard playbackDiagnostics.audio != audio else { return }

        playbackDiagnostics.audio = audio
        publish(.diagnostics(playbackDiagnostics))
    }

    func decoderDiagnostics(hardwareDecoder: String?) -> MPVPlaybackDiagnostics.Decoder {
        let codec = getString("video-format")

        // Headless audio has no decoder pixel format or renderer interop.
        // Keep querying while either the decoder or output is transitioning.
        guard codec != nil || hardwareDecoder != nil || renderTarget != nil || latestSnapshot.nativeVideoOutput != nil else {
            return .init()
        }

        return MPVPlaybackDiagnosticsParser.decoder(
            codec: codec,
            hardwareDecoder: hardwareDecoder,
            interop: getString("hwdec-interop"),
            pixelFormat: getString("video-dec-params/pixelformat"),
            requested: configuration.hardwareDecoding,
            sessionUsesHardware: videoToolboxSessionUsesHardware,
            codecSupportsHardware: platform.codecSupportsHardware(codec)
        )
    }

    // Session logs and copied selected-decoder events can expose a fallback that
    // starts and ends between periodic snapshots. Publish each delivered change.
    func updateVideoToolboxSession(
        _ session: MPVPlaybackDiagnosticsParser.VideoToolboxSessionResult,
        hardwareDecoder: String?
    ) {
        videoToolboxSessionUsesHardware = switch session {
        case .hardware: true
        case .software: false
        case .unknown: nil
        }

        refreshDecoderDiagnostics(hardwareDecoder: hardwareDecoder)
    }

    func refreshDecoderDiagnostics(hardwareDecoder: String?) {
        guard handle != nil else { return }

        var result = playbackDiagnostics
        result.decoder = decoderDiagnostics(hardwareDecoder: hardwareDecoder)
        result.fallbackReasons = diagnosticFallbackReasons(result)
        guard result != playbackDiagnostics else { return }

        // This updates decoder fields only; diagnosticsSnapshots is the
        // revision of full timer/native snapshots used by timing collectors.
        result.engineActivity = lifecycleDiagnostics.engineActivity
        playbackDiagnostics = result
        publish(.diagnostics(result))
    }

    func publishRenderSurfaceDiagnostic(_ message: @autoclosure () -> String) {
        switch configuration.logLevel {
        case .verbose, .debug, .trace:
            publish(
                .log(
                    MPVLogMessage(
                        prefix: "mpvui/render-surface",
                        level: .debug,
                        message: message()
                    )
                )
            )

        case .none, .fatal, .error, .warning, .info, .status:
            break
        }
    }

    private func audioDiagnostics() -> MPVAudioStatus {
        let output = getString("current-ao")
        // Each audio-out-params query builds a native audio frame. Read the
        // format and layout from the same frame, while its strings are valid.
        let parameters = output == nil ? nil : withNode("audio-out-params") { node in
            (
                channels: node.field("channels")?.borrowedString.flatMap { String(validatingCString: $0) },
                format: node.field("format")?.borrowedString.flatMap { String(validatingCString: $0) }
            )
        }
        return MPVAudioStatusParser.parse(
            output: output,
            codec: getString("audio-codec-name"),
            sourceChannels: getString("current-tracks/audio/demux-channels"),
            outputChannels: parameters?.channels,
            outputFormat: parameters?.format,
            native: output == "avfoundation" ? getNode("avfoundation-audio-spatialization") : nil
        )
    }

    private func diagnosticFallbackReasons(_ result: MPVPlaybackDiagnostics) -> [String] {
        [result.decoder.fallbackReason, result.deinterlace.reason, liveConfigurationFailure, androidNativeFallbackReason]
            .compactMap(\.self)
    }
}

private extension MPVSessionConfiguration.LogLevel {

    var diagnosticPriority: Int {
        switch self {
        case .none: 0
        case .fatal: 1
        case .error: 2
        case .warning: 3
        case .info: 4
        case .status: 5
        case .verbose: 6
        case .debug: 7
        case .trace: 8
        }
    }
}
