import CMPV
import Dispatch
import Foundation

public extension MPVSession {

    /// Returns the linear RMS level across channels at the audio playback clock, before volume and mute.
    /// The range is `0...1`, with zero for silence. Returns `nil` when metering is disabled,
    /// playback is not advancing, or decoded PCM is unavailable.
    func audioLevel() async -> Double? {
        await readAudioMeter { $0.getDouble("audio-level") }
    }

    /// Returns five linear RMS levels in `0...1` from bass to treble, before volume and mute.
    /// The bands cross over near 120, 400, 1,400 and 4,500 Hz.
    /// Returns `nil` under the same conditions as ``audioLevel()``.
    func audioBandLevels() async -> [Double]? {
        await readAudioMeter { session in
            guard let bands = session.getNode("audio-band-levels")?.arrayValue, bands.count == 5 else { return nil }

            let levels = bands.compactMap(\.doubleValue)
            guard levels.count == bands.count, levels.allSatisfy({ (0 ... 1).contains($0) }) else { return nil }

            return levels
        }
    }

    private func readAudioMeter<Value: Sendable>(_ read: @escaping @Sendable (MPVSession) -> Value?) async -> Value? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: lastState == .playing ? read(self) : nil)
            }
        }
    }
}

// Loads sources and applies playback controls.
package extension MPVSession {

    private static let transportStreamSeekOffset = 0.5

    var requestedVideoSelection: String {
        let value = desiredProperties["vid"]
            ?? configuration.additionalOptions["vid"]
            ?? configuration.additionalOptions["video"]
            ?? "auto"
        return selectionWhileRestoring(value, for: "vid")
    }

    static func pauseValue(playing: Bool, heldForDisplay: Bool) -> String {
        playing && !heldForDisplay ? "no" : "yes"
    }

    /// Track discovery is authoritative only at on_preloaded. An empty track
    /// list before that point does not establish that a source is audio-only.
    static func requiresVideoSurface(tracks: @autoclosure () -> MPVNodeValue?, selection: String) -> Bool {
        guard selection != "no", selection != "-2" else { return false }

        let selectedID = Int64(selection)
        return (tracks()?.arrayValue ?? []).contains { node in
            guard let track = node.mapValue, track["type"]?.stringValue == "video" else { return false }

            if let id = selectedID, id >= 0 {
                return track["id"]?.integerValue == id
            }

            // Embedded cover art must not prevent an audio file from playing.
            return track["albumart"]?.boolValue != true
        }
    }

    static func preciseSeekDemuxerOffset(for format: String?, startingAt start: Duration = .zero) -> Double {
        // HLS can contain transport-stream segments, even without a .ts URL.
        let formats = (format ?? "").lowercased().split(separator: ",")
        guard formats.contains(where: { $0 == "mpegts" || $0 == "mpegtsraw" }) else {
            return formats.contains("hls") ? transportStreamSeekOffset : 0
        }

        // An unindexed TS can seek past its first keyframe before the packet
        // cache fills. For starts in the first two seconds include that frame
        // and its decode lead, without increasing work for later targets.
        return start > .zero && start <= .seconds(2) ? start.seconds + transportStreamSeekOffset : transportStreamSeekOffset
    }

    func load(
        _ url: URL,
        playAutomatically: Bool?,
        startTime: Duration?,
        generation: UInt64,
        sourceArgument: String? = nil,
        waitForDisplayMatching: Bool = false
    ) {
        load(
            .init(url: url),
            playAutomatically: playAutomatically,
            startTime: startTime,
            generation: generation,
            sourceArgument: sourceArgument,
            waitForDisplayMatching: waitForDisplayMatching
        )
    }

    func load(
        _ source: MPVMediaSource,
        playAutomatically: Bool?,
        startTime: Duration?,
        generation: UInt64,
        sourceArgument: String? = nil,
        waitForDisplayMatching: Bool = false
    ) {
        let url = source.url
        let startTime = startTime ?? source.startTime
        queue.async { [weak self] in
            guard let self, !self.isClosed else {
                return
            }

            self.cancelSubtitleQueries()
            self.cancelExternalTrackRequests()
            self.resetPlaylistExpansion()

            if self.usesAndroidOutput {
                self.didFallbackFromAndroidNative = false
                self.androidNativeFallbackReason = nil
                self.desiredProperties.removeValue(forKey: "hwdec")

                let display = self.renderTarget?.displayCapabilities ?? .unknown
                let output = MPVAndroidOutputPolicy.output(
                    self.configuration,
                    display: display,
                    renderingQuality: self.requestedRenderingQuality
                )

                if output != self.videoOutput {
                    self.destroyHandle(preservePlayback: false)
                    self.videoOutput = output
                }
            }

            self.isStoppedForResourceRelease = false
            self.resetMediaObservations()
            self.didRejectNativeOutput = false
            self.currentGeneration = generation

            let previousSnapshot = self.latestSnapshot

            self.latestSnapshot = .loading(
                source: url,
                configuration: self.configuration,
                generation: generation,
                automaticallyPlays: playAutomatically,
                startTime: startTime
            )

            self.latestSnapshot.audioEqualizer = previousSnapshot.audioEqualizer
            self.latestSnapshot.audioEqualizerStatus = previousSnapshot.audioEqualizer.initialStatus
            self.latestSnapshot.videoShaders = previousSnapshot.videoShaders
            self.latestSnapshot.volume = previousSnapshot.volume
            self.latestSnapshot.isMuted = previousSnapshot.isMuted
            self.latestSnapshot.playbackRate = previousSnapshot.playbackRate
            self.playbackDiagnostics = MPVPlaybackDiagnostics()
            self.stallTracker = MPVStallTracker()
            self.requestedLoadUptime = DispatchTime.now().uptimeNanoseconds
            self.dolbyVisionResolver.reset()
            self.videoToolboxSessionUsesHardware = nil
            self.seeks.reset(startTime: startTime?.clampPositiveOrZero ?? self.configuration.startTime)
            self.clearTextSubtitleSnapshot()
            self.stopSecurityScopedAccess()
            self.stopExternalSecurityScopedAccess()
            self.externalTracks.removeAll()
            self.streams.reset()
            self.mediaSource = source
            self.sourceArgument = sourceArgument

            self.needsSourceLoad = true
            self.shouldAutoPlay = playAutomatically ?? self.configuration.automaticallyPlays
            self.isWaitingForDisplayPreparation = waitForDisplayMatching && self.shouldAutoPlay
            self.isPaused = !self.shouldAutoPlay
            self.didReachEnd = false
            self.hasPlaybackStarted = false
            self.playbackRequestIsActive = true
            self.fatalPlaybackError = nil
            self.isLoading = true
            self.isFileLoaded = false
            self.lastPosition = self.seeks.startTime?.clampPositiveOrZero ?? .zero
            self.lastDuration = .zero
            self.lastSeekable = false
            self.desiredProperties.removeValue(forKey: "vid")
            self.desiredProperties.removeValue(forKey: "aid")
            self.desiredProperties.removeValue(forKey: "sid")
            self.desiredProperties.removeValue(forKey: "secondary-sid")

            // Clear per-item timing on the retained client as well as in its
            // recreation state. The configured VO stays attached across loads.
            for property in ["audio-delay", "sub-delay", "secondary-sub-delay"] {
                if self.desiredProperties.removeValue(forKey: property) != nil, self.handle != nil {
                    let value = self.configuration.additionalOptions[property] ?? "0"
                    let status = self.setPropertyImmediately(property, to: value)

                    if status < 0 {
                        self.publishCommandError(status, context: "Reset \(property)")
                    }
                }
            }

            self.publishState(.loading)
            self.startSecurityScopedAccessIfNeeded(for: url)

            if self.handle == nil {
                // Discover tracks before deciding whether playback needs a view.
                self.createHandle()
            } else {
                self.loadPendingSourceIfPossible()
            }
        }
    }

    func play() {
        queue.async { [weak self] in
            self?.setPlayingImmediately(true)
        }
    }

    func pause() {
        queue.async { [weak self] in
            self?.setPlayingImmediately(false)
        }
    }

    /// Reopens a stopped or finished item for track discovery without starting local audio.
    func replayPausedForHandoff() {
        queue.async { [weak self] in
            guard let self, !self.isClosed, !self.isLoading, self.sourceURL != nil else { return }

            self.shouldAutoPlay = false
            self.isPaused = true
            self.replayCurrentSource()
        }
    }

    /// Waits for mpv to pause before another player takes over audio playback.
    func pauseAndWait() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                self?.setPlayingImmediately(false)
                continuation.resume()
            }
        }
    }

    /// Discards events from the previous session, then restores the local position and pause state.
    func resumeAfterHandoff(at position: Duration, paused: Bool, generation: UInt64) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }

            self.drainEvents()
            self.currentGeneration = generation
            self.isWaitingForDisplayPreparation = false
            // Replay the current tracks even if they changed while the receiver
            // owned playback and the UI ignored the local player's snapshots.
            if self.isFileLoaded {
                self.refreshMediaInformation()
            }

            if self.requestSeek(.absolute(position), precision: .exact) {
                self.lastPosition = position
            }
            self.setPlayingImmediately(!paused)
            self.publishTiming()
        }
    }

    func togglePlayback() {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }

            self.setPlayingImmediately(self.isPaused || self.didReachEnd || (!self.isFileLoaded && !self.isLoading))
        }
    }

    /// HDMI mode changes temporarily suspend the media clock. Keep this
    /// mechanical pause separate from the user's play/pause intention.
    func setDisplaySwitchInProgress(_ switching: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, self.isDisplaySwitchInProgress != switching else { return }

            if switching, self.isFileLoaded {
                // A raw command can precede its property notification on this queue.
                self.refreshPauseState()
            }
            self.isDisplaySwitchInProgress = switching
            self.applyDisplayPause()
            if self.playbackRequestIsActive {
                self.refreshState()
            }
        }
    }

    func finishDisplayPreparation(generation: UInt64) {
        queue.async { [weak self] in
            guard let self, self.currentGeneration == generation, self.isWaitingForDisplayPreparation else { return }

            self.releaseDisplayPreparation()
        }
    }

    func stop(generation: UInt64? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else {
                return
            }

            self.latestSnapshot.requestedVideoFeatures = nil
            self.cancelSubtitleQueries()
            self.cancelExternalTrackRequests()
            self.seeks.reset()

            // Snapshot before stop unloads the file and track selections.
            self.snapshotRuntimeProperties()

            if let generation {
                self.currentGeneration = generation
            }

            // Subtitle clears, command errors and timing updates can all publish
            // before the final state notification. They belong to the stopped generation.
            self.latestSnapshot.apply(.state(.stopped))
            self.clearTextSubtitleSnapshot()
            self.fatalPlaybackError = nil

            if self.handle != nil, self.isFileLoaded || self.isLoading {
                let status = self.runCommand(["stop"])

                if status < 0 {
                    // Even if mpv rejects stop, retiring its client below stops output.
                    self.publishCommandError(status, context: "Stop")
                }
            }

            self.retirePlayback()
            self.lastPosition = .zero
            self.publish(.paused(true))
            self.publish(.buffer(.empty))
            self.publishTiming()
            self.publishState(.stopped)
        }
    }

    /// Lost lifecycle events and rejected transport writes invalidate the
    /// connection between the public state and the client's actual clock.
    internal func failActivePlayback(_ error: MPVPlayerError) {
        seeks.reset(throwing: error)
        retirePlayback()
        publishFatalError(error)
    }

    // An unusable client cannot service seeks or track imports. Preserve the
    // destination and pause intent so a different surface can retry the load.
    internal func failInitialization(_ error: MPVPlayerError, globally: Bool) {
        guard playbackRequestIsActive else {
            destroyHandle(preservePlayback: true)
            publishFatalError(error, globally: globally)
            return
        }

        // A failed, unsent wait must not move the retry position.
        seeks.cancelWaiter(throwing: error)
        let destination = seeks.pendingDestination() ?? .init(position: lastPosition, precision: .exact)
        if isFileLoaded {
            refreshPauseState()
        }
        retirePlayback(forSurfaceRetry: true)
        publishFatalError(error, globally: globally)
        seeks.prepareLoad(at: destination)
        needsSourceLoad = true
    }

    func frameStep(backward: Bool) {
        command(.init([backward ? "frame-back-step" : "frame-step"]))
    }

    func setVolume(_ volume: Double) {
        guard !volume.isNaN else { return }

        setProperty("volume", to: Self.format(MPVSessionConfiguration.normalizedVolume(volume)))
    }

    func setMuted(_ muted: Bool) {
        setProperty("mute", to: muted ? "yes" : "no")
    }

    func toggleMute() {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }

            let muted =
                self.getFlag("mute")
                ?? (self.desiredProperties["mute"] == "yes")
            self.setPropertyImmediatelyOrDefer("mute", to: muted ? "no" : "yes")
        }
    }

    func setPlaybackRate(_ rate: Double) {
        guard rate.isFinite, rate > 0 else { return }

        setProperty("speed", to: Self.format(MPVSessionConfiguration.normalizedPlaybackRate(rate)))
    }

    func loadPendingSourceIfPossible() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard needsSourceLoad, handle != nil, let mediaSource else { return }

        resetFileLocalPlaybackPolicyOverrides()
        // Each replay or native recreation gets fresh failure state and reader factories.
        streams.reset()
        let url = bindStream(mediaSource, as: .primary)
        var arguments = ["loadfile", sourceArgument ?? platform.mediaPath(url), "replace"]
        var options: [String] = []
        if let start = seeks.startTime, start > .zero {
            options.append("start=\(Self.format(start))")
        }
        // Unloading a file with a local cache policy can restore the old global
        // value. Supply the accepted runtime choice before the next demuxer opens.
        if let cache = desiredProperties["cache"].flatMap(MPVCacheConfiguration.Mode.init(rawValue:)) {
            options.append("cache=\(cache.rawValue)")
        } else if mediaSource.streamPolicy == .network, configuration.cache.mode == .automatic,
                  playbackPolicyOverride(for: "cache") == nil
        {
            options.append("cache=yes")
        }
        if !options.isEmpty {
            arguments += ["-1", options.joined(separator: ",")]
        }

        requestedPlaylistEntryID = nil
        resetPlaylistExpansion()

        nativeLoadStart = requestedLoadUptime == nil ? nil : mpv_get_time_ns(handle)
        let (status, result) = runCommandReturningValue(arguments)

        guard status >= 0 else {
            // A rejected replacement leaves the previous file running.
            failActivePlayback(.loadFailed(code: status, message: mpvErrorMessage(status)))
            return
        }

        requestedPlaylistEntryID = result?.mapValue?["playlist_entry_id"]?.integerValue

        // Replace the previous item before changing pause. Otherwise it can briefly
        // resume or reassert keep-open's EOF pause. The preload hook gates decoding.
        let pauseStatus = applyNativePause()
        guard pauseStatus >= 0 else {
            failActivePlayback(.loadFailed(code: pauseStatus, message: mpvErrorMessage(pauseStatus)))
            return
        }

        // The replacement command aborts the old item before its held hook is
        // released, so it cannot briefly start audio during source changes.
        releasePendingPreload()

        // START_FILE is delivered asynchronously. Mark the submitted load now
        // so another immediate surface rebuild preserves and resubmits it.
        isLoading = true
        needsSourceLoad = false
        seeks.didSubmitLoad()
    }

    func continuePreloadIfPossible() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard pendingPreloadHookID != nil, handle != nil else { return }

        let selection = requestedVideoSelection
        guard renderTarget != nil || !Self.requiresVideoSurface(tracks: getNode("track-list"), selection: selection) else { return }

        configurePreciseSeekOffset()

        applyStartupSeek()

        // mpv restores the previous file's option backups and can reset track
        // IDs when the layout changes. Reapply the available selections here,
        // before decoding starts, including an explicit Off after reader failure.
        for name in ["aid", "sid", "secondary-sid"] {
            guard let desired = desiredProperties[name] else { continue }

            let available = selectionWhileRestoring(desired, for: name)
            let status = setPropertyImmediately("file-local-options/\(name)", to: available)
            if status < 0 {
                publishCommandError(status, context: "Restore \(name)")
            }
        }

        // Apply the current item's selection before mpv creates either decoder.
        // Without a surface, video stays disabled even for embedded cover art.
        let status = setPropertyImmediately("vid", to: selection)

        guard status >= 0 else {
            failActivePlayback(.loadFailed(code: status, message: mpvErrorMessage(status)))
            return
        }

        adaptiveReadAhead = MPVAdaptiveReadAhead()
        hlsAdaptation = MPVHLSAdaptation()
        applyBufferingPolicy(.initial)
        if isWaitingForDisplayPreparation {
            if renderTarget != nil, Self.requiresVideoSurface(tracks: getNode("track-list"), selection: selection) {
                // Continue decoding while the clock is held so Dolby Vision and
                // frame-rate metadata can refine the display criteria.
                publish(.prepareDisplayForAutoplay)
            } else {
                releaseDisplayPreparation()
            }
        }
        releasePendingPreload(startingPlayback: true)
    }

    /// Transport streams need earlier packets to find the keyframe before an
    /// exact target. Apply the workaround after demuxer discovery, before any
    /// initial seek, without adding decoding work to indexed containers.
    func configurePreciseSeekOffset() {
        guard !usesAndroidOutput else { return }

        let name = "hr-seek-demuxer-offset"
        let value: String
        if let override = playbackPolicyOverride(for: name) {
            value = override
        } else {
            let format = getString("file-format")
            let start = seeks.queued?.position ?? lastPosition
            let offset = Self.preciseSeekDemuxerOffset(for: format, startingAt: start)
            if offset > Self.transportStreamSeekOffset {
                seekOffsetAfterStartup = Self.transportStreamSeekOffset
            }
            value = Self.format(offset)
        }
        setPreciseSeekOffset(value)
    }

    func restoreSeekOffsetAfterStartup() {
        guard let offset = seekOffsetAfterStartup else { return }

        seekOffsetAfterStartup = nil
        guard playbackPolicyOverride(for: "hr-seek-demuxer-offset") == nil else { return }

        setPreciseSeekOffset(Self.format(offset))
    }

    func releasePendingPreload(startingPlayback: Bool = false) {
        guard let hook = pendingPreloadHookID, let handle else { return }

        pendingPreloadHookID = nil
        continuePreload(hook, on: handle, startingPlayback: startingPlayback)
    }

    func continuePreload(_ hook: UInt64, on handle: OpaquePointer, startingPlayback: Bool = false) {
        let status = native.continueHook(handle, hook)
        guard status < 0 else { return }

        if startingPlayback {
            failActivePlayback(.commandFailed(context: "Continue media loading", code: status, message: mpvErrorMessage(status)))
        } else {
            // A cancelled or replaced item must not fail its successor.
            publishCommandError(status, context: "Continue media loading")
        }
    }

    func startSecurityScopedAccessIfNeeded(for url: URL) {
        guard securityScopedURL == nil, platform.beginSourceAccess(url) else {
            return
        }

        securityScopedURL = url
    }

    func stopSecurityScopedAccess() {
        if let securityScopedURL {
            platform.endSourceAccess(securityScopedURL)
        }

        securityScopedURL = nil
    }

    /// Reopens the same item and its retained tracks without changing the client's load generation.
    internal func reloadCurrentSource(at destination: MPVSeekCoordinator.Destination) {
        guard let sourceURL else { return }

        isStoppedForResourceRelease = false
        needsSourceLoad = true
        seeks.prepareLoad(at: destination)
        lastPosition = destination.position
        didReachEnd = false
        playbackRequestIsActive = true
        fatalPlaybackError = nil
        isFileLoaded = false
        isLoading = true
        hasPlaybackStarted = false
        for index in externalTracks.indices {
            externalTracks[index].isLoaded = false
        }
        startSecurityScopedAccessIfNeeded(for: sourceURL)
        publishState(.loading)
        if handle == nil {
            createHandle()
        } else {
            loadPendingSourceIfPossible()
        }
    }

    internal func replayCurrentSource() {
        reloadCurrentSource(at: seeks.queued ?? .init(position: seeks.startTime?.clampPositiveOrZero ?? .zero, precision: .exact))
    }

    internal func applyDisplayPause() {
        guard playbackRequestIsActive, handle != nil else { return }

        let status = applyNativePause()
        if status < 0 {
            failActivePlayback(.commandFailed(
                context: "Apply playback intent during display matching",
                code: status,
                message: mpvErrorMessage(status)
            ))
        }
    }

    // Native commands and frame stepping can change intent. A display hold or
    // mpv's automatic keep-open pause at EOF must not replace it.
    func refreshPauseState() {
        if isPlaybackHeldForDisplay {
            isPaused = !shouldAutoPlay
        } else if let paused = getFlag("pause") {
            isPaused = paused
            if !paused || getFlag("eof-reached") != true {
                shouldAutoPlay = !paused
            }
        }
    }

    internal func setPlayingImmediately(_ playing: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isClosed else { return }

        shouldAutoPlay = playing
        isPaused = !playing

        if playing, !isLoading, sourceURL != nil, !isFileLoaded || (didReachEnd && seeks.inFlight == nil) {
            replayCurrentSource()
            return
        }

        if handle != nil {
            let status = applyNativePause()
            guard status >= 0 else {
                failActivePlayback(.commandFailed(context: playing ? "Play" : "Pause", code: status, message: mpvErrorMessage(status)))
                return
            }
        }

        publish(.paused(isPaused))
        if handle != nil {
            refreshState()
        }
    }

    private func setPreciseSeekOffset(_ value: String) {
        let status = setPropertyImmediately("file-local-options/hr-seek-demuxer-offset", to: value)

        if status < 0 {
            publishCommandError(status, context: "Configure precise seek offset")
        }
    }

    private func retirePlayback(forSurfaceRetry: Bool = false) {
        // Keep the source for explicit replay. Surface changes must not restart a stopped item.
        playbackRequestIsActive = false
        if !forSurfaceRetry {
            isStoppedForResourceRelease = true
            isPaused = true
            shouldAutoPlay = false
            isWaitingForDisplayPreparation = false
        }
        requestedPlaylistEntryID = nil
        activePlaylistEntryID = nil
        isLoading = false
        isFileLoaded = false
        isSeeking = false
        isPausedForCache = false
        isIdle = true
        didReachEnd = false
        hasPlaybackStarted = false
        needsSourceLoad = false
        destroyHandle(preservePlayback: true)
        stopSecurityScopedAccess()
        stopExternalSecurityScopedAccess()
    }

    private func releaseDisplayPreparation() {
        isWaitingForDisplayPreparation = false
        guard playbackRequestIsActive, fatalPlaybackError == nil else { return }

        applyDisplayPause()
        refreshState()
    }

    private func applyNativePause() -> Int32 {
        setPropertyImmediately("pause", to: Self.pauseValue(playing: shouldAutoPlay, heldForDisplay: isPlaybackHeldForDisplay))
    }
}
