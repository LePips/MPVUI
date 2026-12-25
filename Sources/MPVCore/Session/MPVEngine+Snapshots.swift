import Foundation

// Builds playback and media snapshots and publishes generation-tagged updates.
package extension MPVSession {

    private var bufferWaitReasons: MPVBufferStatus.WaitReasons {
        guard fatalPlaybackError == nil, !didReachEnd else { return [] }

        var reasons: MPVBufferStatus.WaitReasons = isPausedForCache ? .cache : []
        if isWaitingForAudioOutput, playbackRequestIsActive, isFileLoaded,
           !isPaused, !isSeeking, !isLoading, !isPlaybackHeldForDisplay
        {
            reasons.insert(.audioOutput)
        }
        return reasons
    }

    static func resolvedPresentationFallback(
        backend: MPVPresentationStatus.FallbackReason?,
        policy: MPVPresentationStatus.FallbackReason?,
        liveFailure: String?
    ) -> MPVPresentationStatus.FallbackReason? {
        if let liveFailure {
            return .liveConfigurationFailed(liveFailure)
        }

        // A missing optional native option must not hide a policy the operating
        // system cannot enforce. Backend replacement reasons preserve the original cause.
        if backend == .unsupportedSubtitleLuminance {
            return policy ?? backend
        }

        return backend ?? policy
    }

    static func hdrFallbackReason(
        source: MPVVideoSignal,
        display: MPVDisplayCapabilities,
        configuredDynamicRange: MPVPresentationStatus.DynamicRange,
        requestedPolicy: MPVSessionConfiguration.HDRPolicy
    ) -> MPVPresentationStatus.FallbackReason? {
        guard requestedPolicy != .disabled,
              source.isHDR || requestedPolicy == .always || requestedPolicy == .constrained
        else { return nil }

        if display.hdrSupport == .unsupported {
            return .displayDoesNotSupportHDR
        }

        if let currentHeadroom = display.currentEDRHeadroom, currentHeadroom <= 1 {
            return .insufficientCurrentHeadroom
        }

        return nil
    }

    static func parseSeekableRanges(_ node: MPVNodeValue?) -> [ClosedRange<Duration>] {
        node?.arrayValue?.compactMap { value in
            guard let range = value.mapValue,
                  let start = range["start"]?.doubleValue.flatMap(Duration.init(mpvSeconds:)),
                  let end = range["end"]?.doubleValue.flatMap(Duration.init(mpvSeconds:)),
                  start <= end
            else { return nil }

            return start ... end
        } ?? []
    }

    static func parseTracks(_ node: MPVNodeValue?, externalTracks: [ExternalTrack] = []) -> [MPVMediaTrack] {
        node?.arrayValue?.compactMap { value in
            guard let track = value.mapValue,
                  let id = track["id"]?.integerValue,
                  let rawType = track["type"]?.stringValue
            else {
                return nil
            }

            let type: MPVTrackType

            switch rawType {
            case "video":
                type = .video
            case "audio":
                type = .audio
            case "sub":
                type = .subtitle
            default:
                return nil
            }

            let subtitleRole: MPVSubtitleRole? = switch track["main-selection"]?.integerValue {
            case 0:
                .primary
            case 1:
                .secondary
            default:
                nil
            }

            let path = track["external-filename"]?.stringValue
            let external = externalTracks.first {
                $0.type == type && path == mpvPath(for: $0.url)
            }?.descriptor
            let externalURL = path.flatMap { value in
                value.hasPrefix("/") ? URL(fileURLWithPath: value) : URL(string: value)
            }

            return MPVMediaTrack(
                id: Int(id),
                type: type,
                title: external?.title ?? track["title"]?.stringValue,
                language: external?.language ?? track["lang"]?.stringValue,
                codec: track["codec"]?.stringValue,
                isSelected: track["selected"]?.boolValue ?? false,
                subtitleRole: subtitleRole,
                isDefault: track["default"]?.boolValue ?? false,
                isForced: track["forced"]?.boolValue ?? false,
                isExternal: track["external"]?.boolValue ?? false,
                externalURL: externalURL,
                clientID: external?.clientID,
                sourceStreamIndex: track["ff-index"]?.integerValue.flatMap(Int.init(exactly:)),
                sourceID: track["src-id"]?.integerValue.flatMap(Int.init(exactly:)),
                isHearingImpaired: track["hearing-impaired"]?.boolValue ?? false,
                isVisualImpaired: track["visual-impaired"]?.boolValue ?? false,
                isCommentary: track["commentary"]?.boolValue ?? false,
                isStillImage: track["albumart"]?.boolValue == true || track["image"]?.boolValue == true,
                hlsBitrate: track["hls-bitrate"]?.integerValue
            )
        } ?? []
    }

    static func parseChapters(_ node: MPVNodeValue?) -> [MPVChapter] {
        guard let values = node?.arrayValue else { return [] }

        var chapters: [MPVChapter] = []
        chapters.reserveCapacity(values.count)

        var nextStart: Duration?

        // A reverse scan finds the next valid boundary once per chapter,
        // including when malformed entries must be skipped.
        for (index, value) in values.enumerated().reversed() {
            guard let chapter = value.mapValue else { continue }

            let start = chapter["time"]?.doubleValue.flatMap(Duration.init(mpvSeconds:))

            chapters.append(MPVChapter(
                id: index,
                title: chapter["title"]?.stringValue,
                startTime: start ?? .zero,
                endTime: nextStart
            ))

            if let start {
                nextStart = start
            }
        }

        chapters.reverse()

        return chapters
    }

    static func parseMetadata(_ node: MPVNodeValue?) -> [String: String] {
        guard let values = node?.mapValue else { return [:] }

        return values.reduce(into: [:]) { result, pair in
            if let string = pair.value.stringValue {
                result[pair.key] = string
            }
        }
    }

    static func normalizedFrameRate(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0, value <= 1000 else { return nil }

        return (value * 1000).rounded() / 1000
    }

    func refreshBufferWaits() {
        isPausedForCache = getFlag("paused-for-cache") ?? isPausedForCache
        #if canImport(Darwin)
        isWaitingForAudioOutput = getFlag("audio-output-waiting") ?? false
        #endif
    }

    func refreshAll() {
        refreshBufferWaits()
        completeBufferingIfReady()
        refreshTiming()
        refreshBuffer()
        refreshAudioState()
        refreshMediaInformation()
        refreshTextSubtitleSnapshot()
        refreshState()
    }

    func refreshState() {
        let state: MPVPlaybackState =
            if let fatalPlaybackError {
                .failed(fatalPlaybackError)
            } else if didReachEnd {
                .ended
            } else if isLoading {
                .loading
            } else if isSeeking {
                .seeking
            } else if !bufferWaitReasons.isEmpty {
                .buffering
            } else if isIdle, !isFileLoaded {
                sourceURL == nil ? .idle : .stopped
            } else if isPaused {
                .paused
            } else if isFileLoaded, hasPlaybackStarted, !isPlaybackHeldForDisplay {
                .playing
            } else if isFileLoaded {
                .ready
            } else {
                .idle
            }

        publishState(state)
    }

    func publishState(_ state: MPVPlaybackState) {
        if state.isTerminal {
            nativeLoadStart = nil
        }
        if state.isTerminal || isPaused || state == .seeking {
            cancelAudioStartupObservation()
        }
        if state.isTerminal {
            requestedLoadUptime = nil
            seekUptime = nil
        }

        if latestSnapshot.buffer.waitReasons != bufferWaitReasons {
            refreshBuffer()
        }
        updateStalls(state)
        // A stall-triggered HLS change may have retired the client.
        guard fatalPlaybackError == nil || state.isTerminal else { return }

        if lastPublishedPaused != isPaused {
            publish(.paused(isPaused))
        }

        startDiagnosticsTimer()
        guard state != lastState else { return }

        lastState = state

        switch state {
        case .loading:
            lifecycleDiagnostics.loadingStateTransitions &+= 1
        case .buffering:
            lifecycleDiagnostics.bufferingStateTransitions &+= 1
        case .seeking:
            lifecycleDiagnostics.seekingStateTransitions &+= 1
        default:
            break
        }

        publish(.state(state))
    }

    func refreshTiming() {
        lastPosition = (getDouble("time-pos").flatMap(Duration.init(mpvSeconds:)) ?? lastPosition).clampPositiveOrZero
        lastDuration = (getDouble("duration").flatMap(Duration.init(mpvSeconds:)) ?? lastDuration).clampPositiveOrZero
        lastSeekable = getFlag("seekable") ?? lastSeekable
        publishTiming()
    }

    func publishTiming() {
        publish(
            .timing(
                position: lastPosition,
                duration: lastDuration,
                isSeekable: lastSeekable
            )
        )
    }

    func refreshBuffer() {
        lifecycleDiagnostics.engineActivity.bufferSnapshots &+= 1

        let cache = getNode("demuxer-cache-state")?.mapValue ?? [:]
        let ranges = Self.parseSeekableRanges(cache["seekable-ranges"])

        let resumeProgress = Double(getInt64("cache-buffering-state") ?? 0) / 100

        publish(
            .buffer(
                MPVBufferStatus(
                    waitReasons: bufferWaitReasons,
                    progress: resumeProgress,
                    bufferedDurationAhead: (cache["cache-duration"]?.doubleValue
                        ?? getDouble("demuxer-cache-duration")).flatMap(Duration.init(mpvSeconds:))
                        ?? .zero,
                    bufferedEnd: cache["cache-end"]?.doubleValue.flatMap(
                        Duration.init(mpvSeconds:)
                    ),
                    bytesAhead: cache["fw-bytes"]?.integerValue ?? 0,
                    totalBytes: cache["total-bytes"]?.integerValue,
                    inputRate: cache["raw-input-rate"]?.integerValue ?? 0,
                    seekableRanges: ranges
                )
            )
        )
        if lastState == .playing, !isPaused, !isSeeking, !isPlaybackHeldForDisplay, bufferWaitReasons.isEmpty {
            updateReadAhead(state: .playing, sample: latestSnapshot.buffer)
            updateHLSRendition(state: .playing, newCacheStall: false)
        }
    }

    func refreshAudioState() {
        let savedVolume = desiredProperties["volume"].flatMap(Double.init)
        let savedRate = desiredProperties["speed"].flatMap(Double.init)
        let volume = clamped(getDouble("volume") ?? savedVolume ?? configuration.volume, to: 0 ... 100)
        let isMuted = getFlag("mute") ?? (desiredProperties["mute"] == "yes")
        let playbackRate = getDouble("speed") ?? savedRate ?? configuration.playbackRate

        // Typed controls already saved the formatted value before their native
        // notifications arrive. Reconcile only values changed by the client.
        if savedVolume != volume {
            desiredProperties["volume"] = Self.format(volume)
        }
        if savedRate != playbackRate {
            desiredProperties["speed"] = Self.format(playbackRate)
        }
        let mute = isMuted ? "yes" : "no"
        if desiredProperties["mute"] != mute {
            desiredProperties["mute"] = mute
        }
        publish(.audio(volume: volume, isMuted: isMuted, playbackRate: playbackRate))
    }

    func hdrStatus(
        source: MPVVideoSignal,
        decoded: MPVVideoSignal,
        videoOutputInput: MPVVideoSignal,
        output: MPVVideoSignal,
        removingDisplay: Bool = false
    ) -> MPVHDRStatus {
        let display = removingDisplay ? .unknown : renderTarget?.displayCapabilities ?? .unknown

        let configured: MPVPresentationStatus.DynamicRange = liveConfigurationFailure == nil
            ? renderTarget?.configuredDynamicRange ?? .unknown : .unknown

        let policy = renderTarget?.policyFallbackReason
        let fallback = Self.resolvedPresentationFallback(
            backend: presentationFallbackReason,
            policy: removingDisplay && policy != .unsupportedPolicy ? nil : policy,
            liveFailure: liveConfigurationFailure
        )
            ?? Self.hdrFallbackReason(
                source: source,
                display: display,
                configuredDynamicRange: configured,
                requestedPolicy: configuration.hdrPolicy
            )

        return MPVHDRStatus(
            source: source,
            decoded: decoded,
            videoOutputInput: videoOutputInput,
            output: output,
            displayCapabilities: display,
            presentation: MPVPresentationStatus(
                requestedPolicy: configuration.hdrPolicy,
                backend: videoOutput,
                configuredDynamicRange: configured,
                actualDynamicRange: .unknown,
                fallbackReason: fallback
            )
        )
    }

    func refreshMediaInformation() {
        latestSnapshot.nativeVideoOutput = getString("current-vo")
        lifecycleDiagnostics.engineActivity.mediaSnapshots &+= 1

        let tracks = Self.parseTracks(getNode("track-list"), externalTracks: externalTracks)

        // Keep discovered tracks while a pending load waits for a surface.
        if isLoading, tracks.isEmpty {
            return
        }

        let chapters = Self.parseChapters(getNode("chapter-list"))
        let metadata = Self.parseMetadata(getNode("metadata"))

        // Never merge stages: a filter can tone-map PQ to SDR, while native
        // display conversion and physical presentation may remain unobservable.
        let track = getNode("current-tracks/video")
        let source = MPVVideoSignalParser.parse(getNode("video-dec-params"), track: track)
        let videoParameters = getNode("video-params")
        let videoOutputParameters = getNode("video-out-params")
        let decoded = MPVVideoSignalParser.parse(videoParameters)
        let videoOutputInput = MPVVideoSignalParser.parse(videoOutputParameters)
        let output = MPVVideoSignalParser.parse(getNode("video-target-params"))

        // Dimensions and rotation are part of these nodes. Reuse the same
        // snapshots instead of making another libmpv call for each field.
        let parameters = videoParameters?.mapValue
        let outputParameters = videoOutputParameters?.mapValue
        let width = parameters?["w"]?.integerValue ?? outputParameters?["w"]?.integerValue ?? 0
        let height = parameters?["h"]?.integerValue ?? outputParameters?["h"]?.integerValue ?? 0
        let dimensions: MPVVideoDimensions? =
            width > 0 && height > 0
                ? MPVVideoDimensions(
                    width: Int(width),
                    height: Int(height),
                    displayWidth: (parameters?["dw"]?.integerValue
                        ?? outputParameters?["dw"]?.integerValue).map(Int.init),
                    displayHeight: (parameters?["dh"]?.integerValue
                        ?? outputParameters?["dh"]?.integerValue).map(Int.init)
                )
                : nil

        let reportedDuration: Duration? =
            if let duration = getDouble("duration").flatMap(Duration.init(mpvSeconds:)) {
                duration
            } else {
                lastDuration > .zero ? lastDuration : nil
            }

        lastContainerFramesPerSecond = Self.normalizedFrameRate(getDouble("container-fps"))
        lastEstimatedFramesPerSecond = Self.normalizedFrameRate(getDouble("estimated-vf-fps"))

        // Filter output describes presentation cadence, including field-rate
        // deinterlacing. Container timing is a fallback while it is unavailable.
        let framesPerSecond = lastEstimatedFramesPerSecond ?? lastContainerFramesPerSecond

        publish(
            .media(
                MPVMediaInformation(
                    sourceURL: sourceURL,
                    title: getString("media-title"),
                    duration: reportedDuration,
                    container: getString("file-format"),
                    fileSize: getInt64("file-size"),
                    videoCodec: getString("video-format"),
                    audioCodec: getString("audio-codec-name"),
                    hardwareDecoder: getString("hwdec-current"),
                    dimensions: dimensions,
                    framesPerSecond: framesPerSecond,
                    rotation: Int(
                        parameters?["rotate"]?.integerValue
                            ?? outputParameters?["rotate"]?.integerValue
                            ?? 0
                    ),
                    metadata: metadata,
                    chapters: chapters,
                    tracks: tracks,
                    hdr: hdrStatus(source: source, decoded: decoded, videoOutputInput: videoOutputInput, output: output)
                )
            )
        )

        publish(.dolbyVision(dolbyVisionResolver.status(source: source, backend: videoOutput)))

        if let color = renderTarget?.colorConfiguration?.status {
            publish(.color(color))
        }
    }

    func publish(_ update: MPVEngineUpdate) {
        publish(update, generation: currentGeneration)
    }

    func publishFatalError(_ error: MPVPlayerError, globally: Bool = false) {
        nativeLoadStart = nil
        cancelAudioStartupObservation()
        seeks.reset(throwing: error)
        requestedLoadUptime = nil
        seekUptime = nil
        cancelExternalTrackRequests()
        fatalPlaybackError = error
        lastState = .failed(error)
        if latestSnapshot.buffer.isBuffering {
            refreshBuffer()
        }
        updateStalls(lastState)

        let update = MPVEngineUpdate.error(error, fatal: true)

        if globally {
            publishGlobally(update)
        } else {
            publish(update)
        }
    }

    func publishCommandError(_ code: Int32, context: String) {
        publish(
            .error(
                .commandFailed(context: context, code: code, message: mpvErrorMessage(code)),
                fatal: false
            )
        )
    }

    func publishGlobally(_ update: MPVEngineUpdate) {
        publish(update, generation: nil)
    }

    private func publish(_ update: MPVEngineUpdate, generation: UInt64?) {
        record(update)
        lifecycleDiagnostics.engineActivity.publishedUpdates &+= 1
        guard case let .presentation(sink) = updateDelivery else { return }

        // Dispatch directly from the serial engine queue. Retain only the
        // copied emission and its sink while the main queue catches up.
        let emission = MPVEngineEmission(generation: generation, update: update, snapshot: latestSnapshot)
        DispatchQueue.main.async { sink(emission) }
    }

    private func updateStalls(_ state: MPVPlaybackState) {
        let intentionalHold = !state.isTerminal && (isPaused || isPlaybackHeldForDisplay)
        let effectiveState: MPVPlaybackState = intentionalHold ? .paused : state
        let changed = stallTracker.update(state: effectiveState, reasons: bufferWaitReasons)
        let newCacheStall = changed && stallTracker.snapshot().cache.count > playbackDiagnostics.stalls.cache.count
        updateReadAhead(state: effectiveState, newCacheStall: newCacheStall)
        if newCacheStall || effectiveState != .playing {
            updateHLSRendition(state: effectiveState, newCacheStall: newCacheStall)
        }
        if changed {
            playbackDiagnostics.stalls = stallTracker.snapshot()
            publish(.diagnostics(playbackDiagnostics))
        }
    }
}
