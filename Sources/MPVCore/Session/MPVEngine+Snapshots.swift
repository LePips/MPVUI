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

    static func parseTracks(_ node: MPVNodeValue?, externalTracks: [ExternalTrack] = []) -> [MPVMediaTrack] {
        parseTrackList(node?.arrayValue ?? [], externalTracks: externalTracks).tracks
    }

    static func parseTrackList(
        _ values: [MPVNodeValue],
        externalTracks: [ExternalTrack] = [],
        reusing previous: [MPVMediaTrack] = []
    ) -> (tracks: [MPVMediaTrack], video: MPVNodeValue?, audio: MPVNodeValue?) {
        struct ExternalKey: Hashable {

            let type: MPVTrackType
            let path: String
        }

        // Resolve each playback path once, only if a native track needs the index.
        lazy var descriptors = Dictionary(
            externalTracks.lazy.map { (ExternalKey(type: $0.type, path: mpvPath(for: $0.url)), $0.descriptor) },
            uniquingKeysWith: { first, _ in first }
        )

        var video: MPVNodeValue?
        var audio: MPVNodeValue?
        let tracks = values.compactMap(reusing: previous) { value in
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

            let selected = track["selected"]?.boolValue ?? false
            let selection = track["main-selection"]?.integerValue
            // mpv's current-tracks uses the main selection, falling back to the
            // first selected input for a lavfi graph without a main track.
            if selected {
                if type == .video, selection == 0 || video == nil {
                    video = value
                } else if type == .audio, selection == 0 || audio == nil {
                    audio = value
                }
            }

            let subtitleRole: MPVSubtitleRole? = switch selection {
            case 0:
                .primary
            case 1:
                .secondary
            default:
                nil
            }

            let path = track["external-filename"]?.stringValue
            let external = path.flatMap { path -> MPVExternalTrack? in
                guard externalTracks.count > 1 else {
                    return externalTracks.first { $0.type == type && path == mpvPath(for: $0.url) }?.descriptor
                }

                return descriptors[ExternalKey(type: type, path: path)]
            }
            let externalURL = external?.url ?? path.flatMap { value in
                value.hasPrefix("/") ? URL(fileURLWithPath: value) : URL(string: value)
            }

            return MPVMediaTrack(
                id: Int(id),
                type: type,
                title: external?.title ?? track["title"]?.stringValue,
                language: external?.language ?? track["lang"]?.stringValue,
                codec: track["codec"]?.stringValue,
                isSelected: selected,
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
        }

        return (tracks, video, audio)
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
        let pausedForCache = getFlag("paused-for-cache")
        isPausedForCache = pausedForCache ?? isPausedForCache
        #if canImport(Darwin)
        isWaitingForAudioOutput = getFlag("audio-output-waiting") ?? false
        #endif
        completeBufferingIfReady(pausedForCache: pausedForCache)
    }

    func refreshAll() {
        refreshBufferWaits()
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

        let cache = withNode("demuxer-cache-state") {
            MPVDemuxCache($0, reusing: latestSnapshot.buffer.seekableRanges)
        }

        // mpv reports 100% outside a cache pause. Only query partial progress
        // during a wait or when the loaded demuxer's state is unavailable.
        let resumeProgress = isFileLoaded && cache != nil && !isPausedForCache
            ? 1.0 : Double(getInt64("cache-buffering-state") ?? 0) / 100
        let duration = cache == nil ? getDouble("demuxer-cache-duration") : cache?.duration

        var buffer = MPVBufferStatus(
            waitReasons: bufferWaitReasons,
            progress: resumeProgress,
            bufferedDurationAhead: duration.flatMap(Duration.init(mpvSeconds:)) ?? .zero,
            bufferedEnd: cache?.end,
            bytesAhead: cache?.bytesAhead ?? 0,
            totalBytes: cache?.totalBytes,
            inputRate: cache?.inputRate ?? 0,
            seekableRanges: cache?.seekableRanges ?? []
        )
        if mediaSource?.open != nil, let stream = streams.primaryFeedback {
            // An initial cache wait already supplies download and packet-rate
            // evidence. Seek refills and intentional holds do not.
            let measuring = isFileLoaded &&
                !isPaused && !isSeeking && seeks.inFlight == nil && !isPlaybackHeldForDisplay &&
                !didReachEnd && fatalPlaybackError == nil && (buffer.waitReasons.isEmpty || buffer.waitReasons.contains(.cache))
            let idle = cache?.isIdle == true || buffer.bytesAhead >= configuration.cache.maximumBytes
            buffer.httpRanges = stream.updatePlayback(.init(
                buffer: buffer,
                position: lastPosition,
                duration: lastDuration,
                rate: latestSnapshot.playbackRate,
                isActive: measuring && hasPlaybackStarted && bufferingPhase == .playback,
                isIdle: idle,
                isFillingInitialBuffer: measuring && isPausedForCache && bufferingPhase == .initial
            ))
        }
        publish(.buffer(buffer))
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

    func refreshMediaInformation(reuseContainer: Bool = false) {
        latestSnapshot.nativeVideoOutput = getString("current-vo")
        lifecycleDiagnostics.engineActivity.mediaSnapshots &+= 1

        // current-tracks and both codec aliases resolve to entries in this list.
        // Query them separately only if the list itself was unavailable.
        let list = getNode("track-list")?.arrayValue
        let (tracks, video, audio) = Self.parseTrackList(
            list ?? [],
            externalTracks: externalTracks,
            reusing: latestSnapshot.mediaInformation.tracks
        )

        // Keep an active selection when a route change temporarily hides the tracks.
        // An unselected list must not carry stale metadata into the next item.
        if tracks.isEmpty, isLoading || (isFileLoaded && latestSnapshot.mediaInformation.tracks.contains(where: \.isSelected)) {
            return
        }

        // Native track and output reconfigurations leave container fields
        // alone. File loads and explicit metadata invalidations read them all.
        let previous = latestSnapshot.mediaInformation
        let chapters = reuseContainer ? previous.chapters : Self.parseChapters(getNode("chapter-list"))
        let metadata = reuseContainer ? previous.metadata : Self.parseMetadata(getNode("metadata"))

        // Never merge stages: a filter can tone-map PQ to SDR, while native
        // display conversion and physical presentation may remain unobservable.
        let track = list == nil ? getNode("current-tracks/video") : video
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
                    title: reuseContainer ? previous.title : getString("media-title"),
                    duration: reportedDuration,
                    container: reuseContainer ? previous.container : getString("file-format"),
                    fileSize: reuseContainer ? previous.fileSize : getInt64("file-size"),
                    videoCodec: list == nil ? getString("video-format") : video?.mapValue?["codec"]?.stringValue,
                    audioCodec: list == nil ? getString("audio-codec-name") : audio?.mapValue?["codec"]?.stringValue,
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
