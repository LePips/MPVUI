import AVFoundation
import Foundation
import MPVCore
import Observation

/// Manages AirPlay playback through ``MPVPlayer/externalPlayback``.
///
/// Add ``MPVRoutePicker`` to your custom controls to prepare media after a destination is selected.
/// Keep ``MPVVideoPlayer`` attached for system video output. Use ``MPVPlayer`` to control
/// play, pause, seek, volume, mute, and playback rate. Call ``stop()`` to return to mpv
/// at the current position.
///
/// Compatible sources play directly. Other sources are packaged into HLS on this device
/// as playback advances. Compatible H.264, HEVC, AAC, AC-3, and E-AC-3 tracks are copied,
/// preserving HDR and surround sound when supported by the receiver. Each incompatible
/// track is converted independently to H.264 SDR video up to 1080p30 or AAC audio with up
/// to eight channels. Visible subtitles and mpv-specific input or timing options require
/// rendering through mpv, which produces H.264 video and stereo AAC audio.
///
/// Packaging requires explicit permission through ``allowsUnencryptedLocalStreaming``,
/// native HLS support, a local network, `NSLocalNetworkUsageDescription`,
/// and an App Transport Security allowance for local networking. Background playback requires
/// the host app's audio background mode. HDR-to-SDR conversion uses the GPU and pauses while
/// iOS is inactive. Copying HDR tracks can continue in the background.
///
/// Select embedded tracks before starting external playback. External track files are unsupported.
/// Direct playback uses AVKit's track selection. Return to local playback to change mpv tracks.
/// Use ``makePreparationPlan(using:)`` to inspect the required work before starting playback.
/// ``preparationPlan`` reports the processing selected by the current preparation.
///
/// - Important: Experimental.
@MainActor
@Observable
public final class MPVExternalPlaybackController {

    private struct SeekTarget {

        let time: Duration
        var toleranceBefore: CMTime = .zero
        var toleranceAfter: CMTime = .zero
    }

    private struct SeekRequest: Sendable {

        let id: UUID
        let generation: UInt64
        let target: Duration
        let continuation: CheckedContinuation<MPVSeekResult, any Error>
        var timeout: Task<Void, Never>?
    }

    /// The error returned when playback requires permission to serve HLS over local HTTP.
    public static let localStreamingPermissionRequired = MPVPlayerError.externalPlaybackFailed(
        "This media requires unencrypted streaming on your local network. Only allow it on a network you trust."
    )

    /// Allows the next external playback session to serve converted media over unencrypted HTTP.
    ///
    /// Off by default. Anyone who can observe the local network traffic could read the media.
    /// Set this only on a trusted network. Permission expires when the session ends.
    /// Setting it to false stops an active local stream. Direct playback needs no permission.
    public var allowsUnencryptedLocalStreaming = false {
        didSet {
            if !allowsUnencryptedLocalStreaming, stream != nil {
                stop()
            }
        }
    }

    /// Whether media is being prepared for system playback.
    public private(set) var isPreparing = false
    /// Whether the system player is ready to play, even if no AirPlay destination is selected.
    public private(set) var isPrepared = false
    /// Whether AVFoundation reports active external video playback.
    public private(set) var isActive = false
    /// The current preparation's processing plan, or `nil` before it is resolved or after stopping.
    public private(set) var preparationPlan: MPVExternalPlaybackPlan?
    /// The most recent external playback error, cleared when a new session starts.
    public private(set) var lastError: MPVPlayerError?

    @ObservationIgnored
    @MPVMainActorResource
    private(set) var systemPlayer: AVPlayer
    @ObservationIgnored
    private weak var player: MPVPlayer?
    @ObservationIgnored
    private var stream: MPVHLSStream?
    @ObservationIgnored
    private var preparation: Task<Void, Error>?
    @ObservationIgnored
    private var monitoring: Task<Void, Never>?
    @ObservationIgnored
    private var videoActivityObservation: NSKeyValueObservation?
    @ObservationIgnored
    private var requestID = UUID()
    @ObservationIgnored
    private var desiredPaused = true
    @ObservationIgnored
    private var timelineOrigin = 0.0
    @ObservationIgnored
    private var sourceDuration: Duration = .zero
    @ObservationIgnored
    private var sourceIsSeekable = false
    @ObservationIgnored
    private var overrideURL: URL?
    @ObservationIgnored
    private var securityScopedURL: URL?
    @ObservationIgnored
    private var requestedPosition: Duration?
    @ObservationIgnored
    private var systemSeeks = MPVReceiverSeeks()
    @ObservationIgnored
    private var pendingSeek: SeekRequest?

    @ObservationIgnored
    private var routePreparation: Task<Void, Never>?
    @ObservationIgnored
    private var airPlayRouteSelected = false
    @ObservationIgnored
    @MPVMainActorResource
    private var routeObserver: NSObjectProtocol?

    /// Whether the resolved preparation plan encodes tracks on this device.
    /// This is false while the plan is unknown and for direct playback or remuxing.
    public var isTranscoding: Bool {
        preparationPlan?.isTranscoding ?? false
    }

    var controlsPlayback: Bool {
        isPreparing || isPrepared
    }

    // An album cover can be the selected video track in a music session.
    var isAudioOnly: Bool {
        guard let tracks = player?.mediaInformation.tracks else { return false }

        return tracks.contains { $0.type == .audio && $0.isSelected }
            && !tracks.contains { $0.type == .video && $0.isSelected && !$0.isStillImage }
    }

    private var currentSourcePosition: Duration? {
        let seconds = systemPlayer.currentTime().seconds - timelineOrigin + (stream?.startTime.seconds ?? 0)
        return Duration(mpvSeconds: seconds)?.clampPositiveOrZero
    }

    init(player: MPVPlayer, systemPlayer: AVPlayer) {
        self.player = player
        _systemPlayer = MPVMainActorResource(wrappedValue: systemPlayer)
        systemPlayer.allowsExternalPlayback = true
        systemPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
    }

    nonisolated deinit {
        routePreparation?.cancel()
        preparation?.cancel()
        monitoring?.cancel()
        pendingSeek?.timeout?.cancel()
        pendingSeek?.continuation.resume(throwing: CancellationError())
        performMainActorCleanup { [_routeObserver, _systemPlayer, stream, securityScopedURL] in
            if let observer = _routeObserver.wrappedValue {
                NotificationCenter.default.removeObserver(observer)
            }
            _systemPlayer.wrappedValue.pause()
            _systemPlayer.wrappedValue.replaceCurrentItem(with: nil)
            _routeObserver.release()
            _systemPlayer.release()
            if let stream {
                Task { await stream.stop() }
            }
            securityScopedURL?.stopAccessingSecurityScopedResource()
        }
    }

    // A direct item lets AVKit choose the streams again. Package the original
    // when that could restore a disabled track or change the audio language.
    static func requiresTrackPackaging(_ tracks: [MPVMediaTrack], options: MPVMediaPackagingOptions) -> Bool {
        var hasAudio = false
        for track in tracks where !track.isExternal {
            if track.type == .video, !track.isStillImage, options.videoIndex == -2 {
                return true
            }
            if track.type == .audio {
                if options.audioIndex == -2 || hasAudio {
                    return true
                }
                hasAudio = true
            }
        }
        return false
    }

    /// Clears the most recent media preparation or external playback error.
    public func clearLastError() {
        lastError = nil
    }

    /// Inspects the current source and selected tracks without changing playback or constructing HLS.
    ///
    /// Native inspection may read media and decode a keyframe, but does not open encoders or start a server.
    /// The optional URL supplies an alternate compatible rendition with the same timeline.
    /// Reevaluate after changing the source, track selection, or playback options.
    ///
    /// - Throws: ``MPVPlayerError`` if media is unavailable, selected external tracks are unsupported,
    ///   or inspection fails. Cancellation or changed source options throw `CancellationError`.
    public func makePreparationPlan(using url: URL? = nil) async throws -> MPVExternalPlaybackPlan {
        try Task.checkCancellation()

        let (player, source) = try loadedMedia(using: url)
        let generation = player.mediaGeneration
        try validateSource(source)

        let position = player.state == .ended || player.state == .stopped ? .zero : player.position
        let options = await player.externalPlaybackOptions()

        try Task.checkCancellation()
        guard player.mediaGeneration == generation else { throw CancellationError() }

        let toneMapsHDR = player.mediaInformation.hdr.isHDRContent || player.dolbyVisionStatus.sourceProfile != nil
        let scoped = source.isFileURL && source.startAccessingSecurityScopedResource()

        defer {
            if scoped {
                source.stopAccessingSecurityScopedResource()
            }
        }

        do {
            if url == nil {
                try validateEmbeddedTracks(options)
            }

            let plan: MPVExternalPlaybackPlan = if try await canPlayDirectly(
                AVURLAsset(url: source),
                options: options,
                isAlternate: url != nil
            ) {
                .direct
            } else if options.requiresRenderer {
                .init(rendering: options, toneMapsHDR: toneMapsHDR)
            } else {
                try await MPVMediaPackager().inspect(source: source, startTime: position, options: options)
            }

            let currentOptions = await player.externalPlaybackOptions()

            try Task.checkCancellation()
            guard player.mediaGeneration == generation, currentOptions == options else { throw CancellationError() }

            return plan
        } catch {
            try Task.checkCancellation()
            guard player.mediaGeneration == generation else { throw CancellationError() }

            throw error
        }
    }

    /// Prepares system playback at the current position, remuxing or converting media as needed.
    ///
    /// The optional URL provides compatible media with the same timeline, such as HLS from a server.
    /// mpv's HTTP options apply to on-device packaging and are not forwarded to the receiver.
    /// For authenticated media, provide a URL the receiver can access directly.
    /// Cancellation or failure restores local playback. The user selects the playback destination.
    public func start(using url: URL? = nil) async throws {
        try Task.checkCancellation()
        let (player, source) = try loadedMedia(using: url)

        if isPrepared, url == overrideURL {
            return
        }

        // A session-local reader cannot be handed off. Reject it before taking control of mpv.
        do {
            try validateSource(source)
        } catch {
            lastError = error
            throw error
        }

        let allowLocalStreaming = allowsUnencryptedLocalStreaming
        invalidate(restore: true)
        allowsUnencryptedLocalStreaming = allowLocalStreaming
        overrideURL = url
        sourceDuration = player.duration
        sourceIsSeekable = player.isSeekable
        desiredPaused = player.isPlaybackPausedForPictureInPicture
        lastError = nil
        isPreparing = true

        let id = requestID
        let position = player.state == .ended || player.state == .stopped ? .zero : player.position
        requestedPosition = position
        let task = Task { try await self.prepare(at: .init(time: position), request: id) }
        preparation = task

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }

            if requestID == id {
                preparation = nil
            }
        } catch {
            guard requestID == id else { throw CancellationError() }

            let description = (error as? MPVHTTPMediaServer.ServerError)?.message ?? MPVDiagnosticPrivacy.redact(error.localizedDescription)
            let failure = (error as? MPVPlayerError) ?? .externalPlaybackFailed(description)

            if !(error is CancellationError) {
                lastError = failure
            }

            invalidate(restore: true)

            if error is CancellationError {
                throw error
            }

            throw failure
        }
    }

    /// Returns playback to mpv at the current position, preserving whether playback is paused.
    public func stop() {
        refresh()
        returnToLocalPlayback()
    }

    #if os(iOS)
    func observeAirPlayRoutes() {
        guard routeObserver == nil else { return }

        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?
                    .updateAirPlayRoute(isSelected: AVAudioSession.sharedInstance()
                        .currentRoute
                        .outputs
                        .contains { $0.portType == .airPlay })
            }
        }
    }

    func prepareForRouteSelection() {
        observeAirPlayRoutes()

        do {
            try configureAudioSession()
        } catch {
            lastError = .externalPlaybackFailed(MPVDiagnosticPrivacy.redact(error.localizedDescription))
        }
    }
    #endif

    // Both route changes and picker dismissal can report the same selection.
    // Handle them together so each selection starts at most one preparation task.
    func updateAirPlayRoute(isSelected: Bool, retry: Bool = false) {
        let changed = airPlayRouteSelected != isSelected

        airPlayRouteSelected = isSelected

        guard isSelected else {
            if changed {
                // Once the destination is gone, AVPlayer's clock can already
                // describe the local item's origin rather than the receiver.
                returnToLocalPlayback()
            }

            return
        }
        guard changed || retry,
              !controlsPlayback,
              routePreparation == nil,
              let player, player.mediaInformation.sourceURL != nil,
              !player.mediaInformation.tracks.isEmpty
        else {
            return
        }

        routePreparation = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }

            // Once started, the regular preparation task owns cancellation.
            self.routePreparation = nil
            do {
                try await self.start()
            } catch {
                // start() already records the error and restores local playback.
            }
        }
    }

    func invalidate(restore: Bool, preservingSeek: Bool = false) {
        let handbackPosition = restore && controlsPlayback ? player?.position : nil
        let handbackPaused = desiredPaused

        if !preservingSeek {
            finishSeek(throwing: CancellationError())
        }

        routePreparation?.cancel()
        routePreparation = nil
        requestID = UUID()
        systemSeeks = MPVReceiverSeeks()
        preparation?.cancel()
        preparation = nil
        monitoring?.cancel()
        monitoring = nil
        videoActivityObservation?.invalidate()
        videoActivityObservation = nil
        isPreparing = false
        isPrepared = false
        isActive = false
        systemPlayer.pause()
        systemPlayer.replaceCurrentItem(with: nil)

        if let stream {
            Task {
                await stream.stop()
            }
        }

        stream = nil
        if !preservingSeek {
            allowsUnencryptedLocalStreaming = false
        }
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
        preparationPlan = nil
        requestedPosition = nil

        if let handbackPosition {
            player?.resumeAfterExternalPlayback(at: handbackPosition, paused: handbackPaused)
        }
    }

    func setPlaying(_ playing: Bool) {
        desiredPaused = !playing

        if let player, requestedPosition != nil {
            player.updateExternalPlayback(
                position: player.position,
                duration: sourceDuration,
                seekable: sourceIsSeekable,
                paused: desiredPaused,
                state: player.state
            )
        }

        guard isPrepared, requestedPosition == nil else { return }

        if playing {
            systemPlayer.playImmediately(atRate: Float(player?.playbackRate ?? 1))
        } else {
            systemPlayer.pause()
        }

        refresh()
    }

    func updateAudio() {
        guard let player else { return }

        systemPlayer.volume = Float(player.volume / 100)
        systemPlayer.isMuted = player.isMuted

        if isPrepared, !desiredPaused, requestedPosition == nil {
            systemPlayer.rate = Float(player.playbackRate)
        }
    }

    func seekAndWait(_ position: MPVSeekPosition, precision: MPVSeekPrecision, timeout: Duration) async throws -> MPVSeekResult {
        try Task.checkCancellation()
        guard let player, controlsPlayback, sourceIsSeekable else {
            throw MPVPlayerError.seekUnavailable
        }
        guard timeout > .zero else {
            throw MPVPlayerError.seekTimedOut
        }

        finishSeek(throwing: CancellationError())
        let id = UUID()
        let generation = player.mediaGeneration
        let target = resolve(position, precision: precision, player: player)
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingSeek = SeekRequest(id: id, generation: generation, target: target.time, continuation: continuation)
                pendingSeek?.timeout = Task { [weak self] in
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard self?.pendingSeek?.id == id else {
                        return
                    }

                    self?.finishSeek(throwing: MPVPlayerError.seekTimedOut)
                    self?.releaseUnconfirmedSystemSeek()
                }
                seek(to: target, player: player)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.pendingSeek?.id == id else {
                    return
                }

                self?.finishSeek(throwing: CancellationError())
                self?.releaseUnconfirmedSystemSeek()
            }
        }
        try Task.checkCancellation()
        guard player.mediaGeneration == generation else {
            throw CancellationError()
        }

        return result
    }

    func seek(_ position: MPVSeekPosition, precision: MPVSeekPrecision = .exact) {
        finishSeek(throwing: CancellationError())
        guard let player, controlsPlayback, sourceIsSeekable else { return }

        seek(to: resolve(position, precision: precision, player: player), player: player)
    }

    func updateExternalVideoActivity(isActive active: Bool) {
        guard isPrepared, isActive != active else { return }

        isActive = active
        if !active {
            returnToLocalPlayback()
        }
    }

    private func returnToLocalPlayback() {
        guard controlsPlayback || routePreparation != nil else { return }

        invalidate(restore: true)
    }

    private func resolve(_ position: MPVSeekPosition, precision: MPVSeekPrecision, player: MPVPlayer) -> SeekTarget {
        let time: Duration = switch position {
        case let .absolute(timestamp):
            timestamp
        case let .relative(offset):
            (requestedPosition ?? currentSourcePosition ?? player.position) + offset
        }
        let target = sourceDuration > .zero ? clamped(time, to: .zero ... sourceDuration) : time.clampPositiveOrZero
        guard precision == .keyframes else { return .init(time: target) }

        switch position {
        case let .relative(offset) where offset > .zero:
            return .init(time: target, toleranceAfter: .positiveInfinity)
        case let .relative(offset) where offset < .zero:
            return .init(time: target, toleranceBefore: .positiveInfinity)
        case .relative:
            return .init(time: target)
        case .absolute:
            return .init(time: target, toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity)
        }
    }

    private func isInCurrentWindow(_ seconds: Double) -> Bool {
        let time = CMTime(seconds: seconds, preferredTimescale: MPVReceiverSeeks.timescale)
        return systemPlayer.currentItem?.seekableTimeRanges.contains {
            CMTimeRangeContainsTime($0.timeRangeValue, time: time)
        } == true
    }

    private func seek(to target: SeekTarget, player: MPVPlayer) {
        let seconds = target.time.seconds - (stream?.startTime.seconds ?? 0) + timelineOrigin
        if isPreparing || (stream != nil && !isInCurrentWindow(seconds)) {
            restart(at: target)
            return
        }

        guard let item = systemPlayer.currentItem else {
            finishSeek(throwing: MPVPlayerError.seekUnavailable)
            return
        }

        // A pause requested during an outstanding seek can still be waiting for that seek to finish.
        let pausedReceiver = desiredPaused && systemPlayer.isExternalPlaybackActive && systemPlayer.timeControlStatus == .paused
        let seek = MPVReceiverSeeks.Request(
            itemID: ObjectIdentifier(item),
            target: seconds,
            pausedOrigin: pausedReceiver ? systemPlayer.currentTime().seconds : nil,
            toleranceBefore: target.toleranceBefore,
            toleranceAfter: target.toleranceAfter
        )
        systemSeeks.submit(seek)
        requestedPosition = target.time

        player.updateExternalPlayback(
            position: target.time,
            duration: sourceDuration,
            seekable: sourceIsSeekable,
            paused: desiredPaused,
            state: .seeking
        )

        submit(seek) { [weak self, id = seek.id] finished in
            Task { @MainActor in
                self?.completeSystemSeek(id, finished: finished)
            }
        }
    }

    private func submit(_ seek: MPVReceiverSeeks.Request, completion: @escaping @Sendable (Bool) -> Void) {
        systemPlayer.seek(
            to: CMTime(seconds: seek.target, preferredTimescale: MPVReceiverSeeks.timescale),
            toleranceBefore: seek.toleranceBefore,
            toleranceAfter: seek.toleranceAfter,
            completionHandler: completion
        )
    }

    private func pausedReceiverTime(for item: AVPlayerItem) -> Double? {
        guard systemPlayer.isExternalPlaybackActive, systemPlayer.timeControlStatus == .paused,
              item.status == .readyToPlay, item.error == nil else { return nil }

        let clock = systemPlayer.currentTime()
        let inRange = item.seekableTimeRanges.contains {
            CMTimeRangeContainsTime($0.timeRangeValue, time: clock) || CMTimeCompare($0.timeRangeValue.end, clock) == 0
        }
        return inRange ? clock.seconds : nil
    }

    private func observeSystemSeek() {
        guard requestedPosition != nil, let observation = systemSeeks.current, isPrepared, let item = systemPlayer.currentItem,
              observation.itemID == ObjectIdentifier(item) else { return }

        let time = pausedReceiverTime(for: item)
        if systemSeeks.observesLanding(at: time) {
            completeSystemSeek(observation.id, finished: true)
        } else if pendingSeek == nil, observation.started.duration(to: .now) >= .seconds(8) {
            releaseUnconfirmedSystemSeek()
        }
    }

    private func releaseUnconfirmedSystemSeek() {
        // Release transport controls, but keep the possible landing ranges until the
        // receiver acknowledges the seek. A late clock change can overlap the next seek.
        guard systemSeeks.current != nil else { return }

        requestedPosition = nil
        setPlaying(!desiredPaused)
    }

    private func completeSystemSeek(_ id: UUID, finished: Bool) {
        guard isPrepared, systemSeeks.complete(id, finished: finished), requestedPosition != nil else { return }

        requestedPosition = nil
        if !finished {
            lastError = .externalPlaybackFailed("The system player could not complete the seek.")
        }
        setPlaying(!desiredPaused)
        finishSeek(throwing: finished ? nil : lastError)
    }

    #if os(iOS) || os(tvOS)
    private func configureAudioSession() throws {
        guard player?.configuration.audio.audioSession == .automatic else { return }

        let session = AVAudioSession.sharedInstance()
        // The selected speaker belongs to the active route-sharing policy. Changing
        // policies here can move a movie's audio back to the iPhone during handoff.
        // AirPlay Video can also have a system-owned independent route.
        if session.category == .playback,
           session.routeSharingPolicy == .independent || session.currentRoute.outputs.contains(where: { $0.portType == .airPlay })
        {
            try session.setActive(true)
            return
        }
        if isAudioOnly {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        } else {
            #if os(iOS)
            try session.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo)
            #else
            try session.setCategory(.playback, mode: .moviePlayback)
            #endif
        }
        try session.setActive(true)
    }
    #endif

    private func finishSeek(throwing error: (any Error)? = nil) {
        guard let request = pendingSeek else {
            return
        }

        pendingSeek = nil
        request.timeout?.cancel()
        if let error {
            request.continuation.resume(throwing: error)
        } else if let player, player.mediaGeneration == request.generation {
            request.continuation.resume(returning: .init(generation: request.generation, target: request.target, position: player.position))
        } else {
            request.continuation.resume(throwing: CancellationError())
        }
    }

    private func restart(at target: SeekTarget) {
        let paused = desiredPaused

        invalidate(restore: false, preservingSeek: true)
        desiredPaused = paused
        requestedPosition = target.time
        isPreparing = true

        let id = requestID

        player?.updateExternalPlayback(
            position: target.time,
            duration: sourceDuration,
            seekable: sourceIsSeekable,
            paused: paused,
            state: .seeking
        )

        preparation = Task { [weak self] in
            guard let self else {
                return
            }

            do {
                try await self.prepare(at: target, request: id)

                if self.requestID == id {
                    self.preparation = nil
                }
            } catch {
                guard self.requestID == id else {
                    return
                }

                let description = (error as? MPVHTTPMediaServer.ServerError)?.message ?? MPVDiagnosticPrivacy
                    .redact(error.localizedDescription)
                self.lastError = (error as? MPVPlayerError) ?? .externalPlaybackFailed(description)
                self.finishSeek(throwing: self.lastError)
                self.invalidate(restore: true)
            }
        }
    }

    // Preparation runs before regular receiver monitoring. Race the acknowledgement
    // against the same stable clock evidence, even when AVPlayer never calls back.
    private func seekForPreparation(
        _ seek: MPVReceiverSeeks.Request,
        on item: AVPlayerItem,
        until deadline: ContinuousClock.Instant
    ) async -> Bool {
        let (results, completion) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let monitor = Task {
            defer { completion.finish() }
            var observation = MPVReceiverSeeks()
            observation.submit(seek)
            while ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
                guard systemPlayer.currentItem === item, item.status != .failed else { return }

                if observation.observesLanding(at: pausedReceiverTime(for: item)) {
                    completion.yield(true)
                    return
                }
            }
        }
        defer {
            monitor.cancel()
            completion.finish()
        }

        submit(seek) { completion.yield($0) }
        var iterator = results.makeAsyncIterator()
        guard let finished = await iterator.next() else {
            // Cancellation or timeout must also retire the underlying AVPlayer seek.
            item.cancelPendingSeeks()
            return false
        }

        return finished
    }

    private func prepare(at destination: SeekTarget, request id: UUID) async throws {
        try validate(id)
        let position = destination.time
        guard let player, let originalURL = player.mediaInformation.sourceURL else {
            throw CancellationError()
        }

        let candidate = overrideURL ?? originalURL
        await player.pauseForExternalPlayback()
        try validate(id)
        #if os(iOS) || os(tvOS)
        try configureAudioSession()
        #endif
        player.updateExternalPlayback(
            position: position,
            duration: sourceDuration,
            seekable: sourceIsSeekable,
            paused: desiredPaused,
            state: .loading
        )

        if candidate.isFileURL, candidate.startAccessingSecurityScopedResource() {
            securityScopedURL = candidate
        }

        let options = await player.externalPlaybackOptions()

        try validate(id)

        if overrideURL == nil {
            try validateEmbeddedTracks(options)
        }

        let asset = AVURLAsset(url: candidate)
        let direct = try await canPlayDirectly(asset, options: options, isAlternate: overrideURL != nil)

        try validate(id)

        let item: AVPlayerItem

        if direct {
            preparationPlan = .direct
            item = AVPlayerItem(asset: asset)
            timelineOrigin = 0
        } else {
            guard allowsUnencryptedLocalStreaming else {
                throw Self.localStreamingPermissionRequired
            }

            let stream = try MPVHLSStream(startTime: position)
            self.stream = stream

            let url = try await stream.start(
                source: originalURL,
                packaging: options,
                toneMapHDR: player.mediaInformation.hdr.isHDRContent || player.dolbyVisionStatus.sourceProfile != nil,
                onPreparation: { [weak self] plan in
                    guard let self, self.requestID == id else {
                        return
                    }

                    self.preparationPlan = plan
                }
            )

            try validate(id)
            item = AVPlayerItem(url: url)
        }

        item.preferredForwardBufferDuration = 6
        systemPlayer.replaceCurrentItem(with: item)
        updateAudio()

        let deadline = ContinuousClock.now + .seconds(60)

        while item.status == .unknown {
            try validate(id)

            guard ContinuousClock.now < deadline
            else {
                throw MPVPlayerError.externalPlaybackFailed("System playback preparation timed out.")
            }

            try await Task.sleep(for: .milliseconds(50))
        }

        try validate(id)

        guard item.status == .readyToPlay else {
            throw MPVPlayerError
                .externalPlaybackFailed(item.error
                    .map { MPVDiagnosticPrivacy.redact($0.localizedDescription) } ?? "The system player cannot open this media.")
        }

        if stream != nil {
            // The player can become ready before the HLS timeline is available.
            // Wait for its start time because MPEG-TS timestamps may not begin at zero.
            while true {
                try validate(id)

                guard item.status != .failed, ContinuousClock.now < deadline else {
                    throw MPVPlayerError
                        .externalPlaybackFailed(item.error
                            .map { MPVDiagnosticPrivacy.redact($0.localizedDescription) } ?? "The HLS timeline is unavailable.")
                }

                if let origin = item.seekableTimeRanges.first?.timeRangeValue.start.seconds, origin.isFinite {
                    timelineOrigin = origin
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        let target = stream.map { timelineOrigin + max(0, position.seconds - $0.startTime.seconds) } ?? position.seconds

        if target > 0 || stream != nil {
            let seekDeadline = ContinuousClock.now + .seconds(15)
            var finished = false
            repeat {
                try validate(id)
                // A new HLS window already starts at the requested time. Seek exactly within it.
                let seek = MPVReceiverSeeks.Request(
                    itemID: ObjectIdentifier(item),
                    target: target,
                    pausedOrigin: systemPlayer.timeControlStatus == .paused ? systemPlayer.currentTime().seconds : nil,
                    toleranceBefore: stream == nil ? destination.toleranceBefore : .zero,
                    toleranceAfter: stream == nil ? destination.toleranceAfter : .zero
                )
                let completed = await seekForPreparation(seek, on: item, until: seekDeadline)
                try validate(id)
                guard completed else { break }

                // A newly opened HLS item can acknowledge its first seek at the live edge.
                if stream == nil || abs(systemPlayer.currentTime().seconds - target) < 0.1 {
                    finished = true
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            } while ContinuousClock.now < seekDeadline

            guard finished else {
                let clock = systemPlayer.currentTime().seconds
                let range = item.seekableTimeRanges.first?.timeRangeValue
                throw MPVPlayerError.externalPlaybackFailed(
                    "The system player reached \(clock)s while seeking to \(target)s (seekable \(range?.start.seconds ?? .nan)s to \(range?.end.seconds ?? .nan)s)."
                )
            }
        }

        try validate(id)
        isPreparing = false
        isPrepared = true
        requestedPosition = nil
        // A receiver may connect and leave between periodic time samples, even
        // while a paused seek is awaiting completion. Observe only this item.
        videoActivityObservation = systemPlayer.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, change in
            guard let active = change.newValue else { return }

            Task { @MainActor [weak self] in
                guard let self, self.requestID == id else { return }

                if active || !self.systemPlayer.isExternalPlaybackActive {
                    self.updateExternalVideoActivity(isActive: active)
                }
            }
        }
        setPlaying(!desiredPaused)
        finishSeek()

        monitoring = Task { [weak self] in
            while !Task.isCancelled {
                self?.observeSystemSeek()
                self?.refresh()

                do {
                    try await Task.sleep(for: .milliseconds(200))
                } catch {
                    return
                }
            }
        }
    }

    private func refresh() {
        // Detect a receiver disconnect before reading the reset clock or rate.
        updateExternalVideoActivity(isActive: systemPlayer.isExternalPlaybackActive)
        guard isPrepared, let player, let item = systemPlayer.currentItem else { return }

        if item.status == .failed || stream?.failure != nil {
            lastError = .externalPlaybackFailed(stream?.failure ?? item.error
                .map { MPVDiagnosticPrivacy.redact($0.localizedDescription) } ?? "External playback failed.")
            finishSeek(throwing: lastError)
            invalidate(restore: true)
            return
        }

        guard requestedPosition == nil else { return }

        let position = currentSourcePosition ?? player.position
        stream?.updatePlaybackPosition(position)

        if stream == nil, let value = Duration(mpvSeconds: item.duration.seconds), value > .zero {
            sourceDuration = value
            sourceIsSeekable = !item.seekableTimeRanges.isEmpty
        }

        let ended = sourceDuration > .zero && position >= sourceDuration - .milliseconds(100)
        let state: MPVPlaybackState

        switch systemPlayer.timeControlStatus {
        case .paused:
            desiredPaused = true
            state = ended ? .ended : .paused

        case .waitingToPlayAtSpecifiedRate:
            state = .buffering

        case .playing:
            desiredPaused = false
            state = .playing

        @unknown default:
            state = .buffering
        }

        player.updateExternalPlayback(
            position: position,
            duration: sourceDuration,
            seekable: sourceIsSeekable,
            paused: desiredPaused,
            state: state
        )
    }

    private func validate(_ id: UUID) throws {
        try Task.checkCancellation()
        guard requestID == id else { throw CancellationError() }
    }

    private func loadedMedia(using url: URL?) throws -> (MPVPlayer, URL) {
        guard let player, let originalURL = player.mediaInformation.sourceURL, !player.mediaInformation.tracks.isEmpty else {
            throw MPVPlayerError.externalPlaybackFailed("Wait for media to load before preparing external playback.")
        }

        return (player, url ?? originalURL)
    }

    private func validateSource(_ url: URL) throws(MPVPlayerError) {
        if url.scheme == MPVMediaSource.streamScheme {
            throw MPVPlayerError.externalPlaybackFailed("Provide an AirPlay-compatible URL for media supplied by a reader.")
        }
    }

    private func validateEmbeddedTracks(_ options: MPVMediaPackagingOptions) throws {
        guard !options.hasSelectedExternalTracks else {
            throw MPVPlayerError
                .externalPlaybackFailed("Select embedded tracks before preparing AirPlay. External track files are not supported.")
        }
    }

    private func canPlayDirectly(_ asset: AVURLAsset, options: MPVMediaPackagingOptions, isAlternate: Bool) async throws -> Bool {
        let tracks = player?.mediaInformation.tracks ?? []
        let hasVideo = tracks.contains { $0.type == .video && !$0.isStillImage }
        if !isAlternate {
            if Self.requiresTrackPackaging(tracks, options: options) {
                return false
            }
            if options.requiresRenderer || options.mpv.keys.contains(where: { MPVMediaPackagingOptions.sourceOptionNames.contains($0) }) {
                try Task.checkCancellation()
                return false
            }
        }

        let timeout = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            asset.cancelLoading()
        }
        defer { timeout.cancel() }

        let compatible = try? await withTaskCancellationHandler {
            // The device decodes music routed to a speaker. Only video delivery
            // to a receiver requires an AirPlay Video compatible asset.
            if !isAlternate, !hasVideo, isAudioOnly {
                return try await asset.load(.isPlayable)
            }
            let (playable, airPlayVideo) = try await asset.load(.isPlayable, .isCompatibleWithAirPlayVideo)
            guard playable else { return false }

            if airPlayVideo {
                return true
            }
            guard isAlternate, isAudioOnly else { return false }

            let tracks = try await asset.load(.tracks)
            return tracks.contains { $0.mediaType == .audio } && !tracks.contains { $0.mediaType == .video }
        } onCancel: {
            asset.cancelLoading()
        }

        try Task.checkCancellation()

        let direct = compatible == true

        if isAlternate, !direct {
            throw MPVPlayerError.externalPlaybackFailed("The alternate URL must provide media compatible with AirPlay.")
        }

        return direct
    }
}
