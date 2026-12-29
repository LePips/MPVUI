import AVFoundation
import Foundation
import MPVCore
import Observation
#if os(iOS)
import AVRouting
import UIKit
#endif

/// Manages AirPlay playback through ``MPVPlayer/externalPlayback``.
///
/// Add ``MPVRoutePicker`` to your custom controls to prepare media after a destination is selected.
/// Keep ``MPVVideoPlayer`` attached for system video output. Use ``MPVPlayer`` to control
/// play, pause, seek, chapter navigation, volume, mute, and playback rate. Call ``stop()`` to return to mpv
/// at the current position.
///
/// Compatible sources play directly. Other sources are packaged into HLS on this device
/// as playback advances. Compatible H.264, HEVC, AAC, AC-3, E-AC-3, FLAC, and ALAC tracks
/// are copied, preserving HDR and surround sound when supported by the receiver.
/// If the system rejects copied FLAC or ALAC audio or Dolby Vision Profile 5 or 8 video
/// at Level 8 or 9, playback can retry once per rejected track. Each incompatible track
/// is converted independently to H.264 SDR video up to 1080p30 or AAC audio with up to
/// eight channels. Visible subtitles and mpv-specific input or timing options require
/// rendering through mpv, which produces H.264 video and stereo AAC audio.
///
/// Locally packaged media uses AES-128 HLS with an in-memory AVFoundation content key.
/// The HTTP playlists and request metadata remain visible on the network. Receivers that
/// reject encrypted playback can retry with explicit consent through ``startUnencrypted(for:)``.
/// Use ``requiresUnencryptedStreamingConsent(for:)`` to check a plan against the current route.
/// Packaging requires native HLS support, a local network, `NSLocalNetworkUsageDescription`,
/// and an App Transport Security allowance for local networking. Background playback requires
/// the host app's audio background mode. HDR-to-SDR conversion uses the GPU and pauses while
/// iOS is inactive. Copying HDR tracks can continue in the background.
///
/// Select embedded tracks before starting external playback. External track files are unsupported.
/// Direct playback lets AVKit choose HLS quality when no video rendition is pinned.
/// A non-flat equalizer requires local audio encoding. Alternate URLs play directly without
/// equalization. Observe ``MPVPlayer/audioEqualizerStatus`` for the effective route.
/// Return to local playback to change mpv tracks.
/// Use ``makePreparationPlan(using:)`` to inspect the required work before starting playback.
/// ``preparationPlan`` reports the processing selected by the current preparation.
///
/// - Important: Experimental.
@MainActor
@Observable
public final class MPVExternalPlaybackController {

    /// Evidence from encrypted local HLS on the current, uninterrupted AirPlay route.
    public enum ClearKeyCompatibility: Equatable, Sendable {

        /// No receiver-specific result is available. Try encrypted playback first.
        case unknown
        /// The external video clock advanced while playing encrypted local HLS.
        case observedPlayback
        /// This route rejected encrypted HLS. A new local stream requires a decision.
        case rejected
    }

    /// A single-use request for approval tied to the current media and destination.
    public struct UnencryptedStreamingRequest: Equatable, Sendable {

        fileprivate let id = UUID()
    }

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

    /// The error returned when a destination rejects protection and retrying in clear requires consent.
    public static let localStreamingPermissionRequired = MPVPlayerError.externalPlaybackFailed(
        "This route rejected encrypted playback. Stream without encryption? Anyone who can observe your local network traffic could read the media."
    )

    /// The current route's previous ClearKey result. Apple doesn't advertise this before first use.
    /// An observed success doesn't guarantee compatibility with another item.
    public private(set) var clearKeyCompatibility: ClearKeyCompatibility = .unknown

    /// Present a consent prompt for this request. Dismiss it with ``clearLastError()``.
    public private(set) var unencryptedStreamingRequest: UnencryptedStreamingRequest?

    /// Selects unencrypted HLS for the next external playback session.
    ///
    /// Off by default. Anyone who can observe the local network traffic could read the media.
    /// Only set this after explicit consent. For an asynchronous prompt, prefer ``startUnencrypted(for:)``.
    /// Permission expires when the session ends or the observed destination changes.
    /// Setting it to false stops an active unencrypted stream. Direct playback is unaffected.
    public var allowsUnencryptedLocalStreaming = false {
        didSet {
            if !allowsUnencryptedLocalStreaming, stream?.isEncrypted == false {
                stop()
            }
        }
    }

    /// Whether media is being prepared for system playback.
    public private(set) var isPreparing = false
    /// Whether the system player is ready to play, even if no AirPlay destination is selected.
    public private(set) var isPrepared = false
    /// Whether AVFoundation reports active external playback. An audio-only item can
    /// activate this flag, and a speaker-only route can play audio while it remains false.
    public private(set) var isActive = false
    /// The current preparation's processing plan, or `nil` before it is resolved or after stopping.
    public private(set) var preparationPlan: MPVExternalPlaybackPlan?
    /// The most recent external playback error, cleared when a new session starts.
    public private(set) var lastError: MPVPlayerError? {
        didSet {
            if oldValue != lastError {
                unencryptedStreamingRequest = lastError == Self.localStreamingPermissionRequired ? .init() : nil
            }
        }
    }

    @ObservationIgnored
    @MPVMainActorResource
    private(set) var systemPlayer: AVPlayer
    // A route can precede the first track list, or outlive several successive sources.
    @ObservationIgnored
    private(set) var pendingRoutePlayback: Bool?
    @ObservationIgnored
    private weak var player: MPVPlayer?
    @ObservationIgnored
    private var stream: MPVHLSStream?
    @ObservationIgnored
    private var forcedTranscodes: Set<MPVTrackType> = []
    @ObservationIgnored
    @MPVMainActorResource
    private var failureObserver: NSObjectProtocol?
    @ObservationIgnored
    private var preparation: Task<Void, Error>?
    @ObservationIgnored
    private var monitoring: Task<Void, Never>?
    @ObservationIgnored
    private var equalizerUpdate: Task<Void, Never>?
    @ObservationIgnored
    private var preparedEqualizer = MPVAudioEqualizer()
    @ObservationIgnored
    private var equalizerSampleRate = 48000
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
    private var selectedOutputIDs: Set<String>?
    @ObservationIgnored
    private var encryptedVideoPosition: Duration?
    #if os(iOS)
    @ObservationIgnored
    private var followsRoutePicker = false
    #endif
    @ObservationIgnored
    private var routeRetry: (play: Bool, needsPermission: Bool)?
    @ObservationIgnored
    @MPVMainActorResource
    private var routeObservers: [NSObjectProtocol] = []

    /// Whether the resolved preparation plan encodes tracks on this device.
    /// This is false while the plan is unknown and for direct playback or remuxing.
    public var isTranscoding: Bool {
        preparationPlan?.isTranscoding ?? false
    }

    /// Whether the source has selected audio without a selected moving video track.
    /// Album artwork counts as a still image. This describes the source, independent of the route.
    public var isAudioOnly: Bool {
        guard let tracks = player?.mediaInformation.tracks else { return false }

        return tracks.contains { $0.type == .audio && $0.isSelected }
            && !tracks.contains { $0.type == .video && $0.isSelected && !$0.isStillImage }
    }

    var controlsPlayback: Bool {
        isPreparing || isPrepared
    }

    private var currentSourcePosition: Duration? {
        let seconds = systemPlayer.currentTime().seconds - timelineOrigin + (stream?.startTime.seconds ?? 0)
        return Duration(mpvSeconds: seconds)?.clampPositiveOrZero
    }

    private var canRouteLocalAudio: Bool {
        #if os(iOS) || os(tvOS)
        airPlayRouteSelected && isAudioOnly && AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #else
        false
        #endif
    }

    private var needsStreamingConsent: Bool {
        clearKeyCompatibility == .rejected && !allowsUnencryptedLocalStreaming
    }

    init(player: MPVPlayer, systemPlayer: AVPlayer) {
        self.player = player
        _systemPlayer = MPVMainActorResource(wrappedValue: systemPlayer)
        systemPlayer.allowsExternalPlayback = true
        #if os(iOS)
        systemPlayer.usesExternalPlaybackWhileExternalScreenIsActive = true
        #endif
        systemPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
    }

    nonisolated deinit {
        equalizerUpdate?.cancel()
        routePreparation?.cancel()
        preparation?.cancel()
        monitoring?.cancel()
        pendingSeek?.timeout?.cancel()
        pendingSeek?.continuation.resume(throwing: CancellationError())
        performMainActorCleanup { [_routeObservers, _failureObserver, _systemPlayer, stream, securityScopedURL] in
            _routeObservers.wrappedValue.forEach { NotificationCenter.default.removeObserver($0) }
            if let observer = _failureObserver.wrappedValue {
                NotificationCenter.default.removeObserver(observer)
            }
            _systemPlayer.wrappedValue.pause()
            _systemPlayer.wrappedValue.replaceCurrentItem(with: nil)
            _routeObservers.release()
            _failureObserver.release()
            _systemPlayer.release()
            if let stream {
                Task { await stream.stop() }
            }
            securityScopedURL?.stopAccessingSecurityScopedResource()
        }
    }

    // A direct item lets AVKit choose the streams again. Package the original
    // when that could restore a disabled track or change the selected video or audio.
    static func requiresTrackPackaging(_ tracks: [MPVMediaTrack], options: MPVMediaPackagingOptions) -> Bool {
        var hasAudio = false
        var hasVideo = false
        for track in tracks where !track.isExternal {
            if track.type == .video, !track.isStillImage {
                // AVPlayer can keep adapting a master playlist unless the
                // caller has pinned a video track or rendition.
                if options.videoIndex == -2 || (hasVideo && !options.allowsAutomaticHLSVideo) {
                    return true
                }
                hasVideo = true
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

    // A different encode cannot repair a network failure or a lost route.
    static func remuxFallback(_ info: MPVMediaPackager.Info?, failure: String?, error: NSError?) -> MPVTrackType? {
        guard let info else { return nil }

        if let failure {
            // Even a lower-level dvhe stream can change its in-band parameter sets.
            return info.hasCopiedDolbyVision && failure.hasPrefix("Dolby Vision configuration changed") ? .video : nil
        }

        var video = info.isHighLevelDolbyVisionRemux
        var audio = info.isLosslessAudioRemux
        var cause = error
        var incompatible = false
        while let current = cause {
            guard current.domain != NSURLErrorDomain, current.domain != NSPOSIXErrorDomain else { return nil }

            if let type = current.userInfo[AVErrorMediaTypeKey] as? String {
                video = video && type == AVMediaType.video.rawValue
                audio = audio && type == AVMediaType.audio.rawValue
            }

            if current.domain == AVFoundationErrorDomain {
                switch AVError.Code(rawValue: current.code) {
                case .noCompatibleAlternatesForExternalDisplay, .externalPlaybackNotSupportedForAsset, .formatUnsupported,
                     .incompatibleAsset, .decoderNotFound, .decodeFailed, .undecodableMediaData, .fileFormatNotRecognized,
                     .fileFailedToParse, .failedToParse:
                    incompatible = true
                case .unknown, .noLongerPlayable:
                    break
                default:
                    return nil
                }
            }
            cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        // When both tracks are candidates, only a track-specific failure can
        // identify which one needs conversion.
        guard incompatible, video != audio else { return nil }

        return video ? .video : .audio
    }

    /// Clears the most recent media preparation or external playback error.
    public func clearLastError() {
        if !airPlayRouteSelected {
            routeRetry = nil
        }
        lastError = nil
    }

    /// Whether this plan would prompt before starting a local stream on the current route.
    /// An unknown route tries encryption and can still request consent if the receiver rejects it.
    /// Check again after a route or media change.
    public func requiresUnencryptedStreamingConsent(for plan: MPVExternalPlaybackPlan) -> Bool {
        plan.requiresLocalHLS && needsStreamingConsent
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
    /// Cancellation or failure returns control to mpv. If a selected AirPlay route fails,
    /// playback stays paused until the user retries or chooses a different destination.
    public func start(using url: URL? = nil) async throws {
        try await start(using: url, approval: nil)
    }

    /// Starts unencrypted HLS after the user approves the presented request.
    /// Throws `CancellationError` if the request expired, was dismissed, or was already used.
    public func startUnencrypted(for request: UnencryptedStreamingRequest) async throws {
        try await start(using: overrideURL, approval: request)
    }

    /// Returns playback to mpv at the current position, preserving whether playback is paused.
    public func stop() {
        refresh()
        returnToLocalPlayback()
    }

    #if os(iOS)
    func observeAirPlayRoutes() {
        followsRoutePicker = true
        installRouteObservers()
        refreshAirPlayRoute()
    }

    private func installRouteObservers() {
        guard routeObservers.isEmpty else { return }

        routeObservers = [AVAudioSession.routeChangeNotification, UIApplication.didBecomeActiveNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                let changed = reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .override
                    || reason == .routeConfigurationChange
                MainActor.assumeIsolated { self?.refreshAirPlayRoute(destinationMayHaveChanged: changed) }
            }
        }
    }

    func refreshAirPlayRoute(retry: Bool = false, destinationMayHaveChanged: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        let independent = session.routeSharingPolicy == .independent
        let outputs = session.currentRoute.outputs.filter { $0.portType == .airPlay }
        var outputIDs = Set(outputs.map { $0.uid + "\u{0}" + $0.portName })
        if independent {
            outputIDs.insert("independent")
        }
        // A video destination chosen in the picker can have an independent route
        // without an AirPlay port. Treat an opaque route change as a new destination.
        updateAirPlayRoute(
            isSelected: independent || !outputs.isEmpty,
            retry: retry,
            outputIDs: outputIDs,
            destinationMayHaveChanged: independent && destinationMayHaveChanged,
            automaticallyPrepare: followsRoutePicker
        )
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

    // Load the local decoder paused for track discovery. Only the selected route
    // should start playing a new source, even when preparation takes time.
    func willLoadMedia(autoplay: Bool) -> Bool {
        invalidate(restore: false)
        overrideURL = nil
        lastError = nil
        if airPlayRouteSelected {
            pendingRoutePlayback = autoplay
        }
        return airPlayRouteSelected
    }

    func deferPlaybackToRoute(_ playing: Bool) -> Bool {
        if !airPlayRouteSelected, unencryptedStreamingRequest != nil, routeRetry != nil {
            routeRetry?.play = playing
            return true
        }
        guard airPlayRouteSelected, let player else { return false }

        if pendingRoutePlayback == nil, let retry = routeRetry {
            routeRetry?.play = playing
            if playing {
                if retry.needsPermission && !allowsUnencryptedLocalStreaming {
                    lastError = Self.localStreamingPermissionRequired
                } else {
                    updateAirPlayRoute(isSelected: true, retry: true, outputIDs: selectedOutputIDs ?? [])
                }
            }
            return true
        }
        guard pendingRoutePlayback != nil || (playing && player.state.isTerminal && player.mediaInformation.sourceURL != nil) else {
            return false
        }

        pendingRoutePlayback = playing
        return true
    }

    // Both route changes and picker dismissal can report the same selection.
    // Handle them together so each selection starts at most one preparation task.
    func updateAirPlayRoute(
        isSelected: Bool,
        retry: Bool = false,
        outputIDs: Set<String> = [],
        destinationMayHaveChanged: Bool = false,
        automaticallyPrepare: Bool = true
    ) {
        let outputs = isSelected ? outputIDs : nil
        let hadDestination = selectedOutputIDs != nil
        let destinationChanged = selectedOutputIDs != outputs || (isSelected && destinationMayHaveChanged)
        let selected = isSelected && automaticallyPrepare
        let changed = airPlayRouteSelected != selected || destinationChanged
        let retryPlayback = routeRetry?.play
        selectedOutputIDs = outputs
        airPlayRouteSelected = selected

        if destinationChanged {
            clearKeyCompatibility = .unknown
            encryptedVideoPosition = nil
            if unencryptedStreamingRequest != nil {
                lastError = nil
            }
            routeRetry = nil
            // A late error from the old item must not describe the new receiver.
            // Replacing the stream also retires any previous plaintext approval.
            if controlsPlayback, isSelected, stream != nil || allowsUnencryptedLocalStreaming, let player {
                restart(at: .init(time: requestedPosition ?? player.position), changingRoute: true)
                return
            }
            if controlsPlayback, !isSelected, allowsUnencryptedLocalStreaming {
                returnToLocalPlayback()
                return
            }
            if hadDestination {
                allowsUnencryptedLocalStreaming = false
            }
        }

        guard selected else {
            // Audio and video routing notifications can arrive in either order.
            if changed, automaticallyPrepare, !isActive {
                returnToLocalPlayback()
            }

            return
        }
        guard changed || retry, unencryptedStreamingRequest == nil, !controlsPlayback, pendingRoutePlayback == nil, routePreparation == nil,
              let player, !player.state.isTerminal, player.mediaInformation.sourceURL != nil else { return }

        pendingRoutePlayback = retryPlayback ?? !player.isPlaybackPausedForPictureInPicture
        prepareSelectedRouteIfReady()
    }

    func prepareSelectedRouteIfReady() {
        guard pendingRoutePlayback != nil, airPlayRouteSelected, !controlsPlayback, routePreparation == nil,
              let player, player.isPlaybackReady, !player.state.isTerminal,
              !player.mediaInformation.tracks.isEmpty else { return }

        // AVAudioSession already routes PCM to this speaker. Keep mpv's
        // clock and filters, including for sources backed by local readers.
        if canRouteLocalAudio, player.audioEqualizer.requiresProcessing {
            let play = pendingRoutePlayback == true
            pendingRoutePlayback = nil
            if play {
                player.play()
            } else {
                player.pause()
            }
            return
        }

        routePreparation = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }

            // Once started, the regular preparation task owns cancellation.
            self.routePreparation = nil
            guard let player = self.player, player.isPlaybackReady, !player.state.isTerminal else { return }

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

        equalizerUpdate?.cancel()
        routePreparation?.cancel()
        routePreparation = nil
        equalizerUpdate = nil
        player?.externalEqualizerStatus = nil
        pendingRoutePlayback = nil
        if unencryptedStreamingRequest != nil {
            lastError = nil
        }
        routeRetry = nil
        requestID = UUID()
        systemSeeks = MPVReceiverSeeks()
        preparation?.cancel()
        preparation = nil
        monitoring?.cancel()
        monitoring = nil
        isPreparing = false
        isPrepared = false
        releaseItem()
        if !preservingSeek {
            forcedTranscodes.removeAll()
            allowsUnencryptedLocalStreaming = false
        }
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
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

        if playing, player?.state == .ended {
            seek(.absolute(.zero))
            return
        }

        if playing {
            systemPlayer.playImmediately(atRate: Float(player?.playbackRate ?? 1))
        } else {
            systemPlayer.pause()
        }

        refresh()
    }

    func updateEqualizer(allowHandback: Bool = true) {
        equalizerUpdate?.cancel()
        guard controlsPlayback, let player else { return }

        let curve = player.audioEqualizer
        if isPreparing {
            player.externalEqualizerStatus = .pending
            return
        }
        if overrideURL != nil || !player.audioTracks.contains(where: \.isSelected) {
            player.externalEqualizerStatus = curve.requiresProcessing ? .externalUnavailable : curve.initialStatus
            return
        }
        if allowHandback && canRouteLocalAudio && curve.requiresProcessing {
            returnToLocalPlayback()
            return
        }
        if preparedEqualizer == curve || (!preparedEqualizer.requiresProcessing(sampleRate: equalizerSampleRate)
            && !curve.requiresProcessing(sampleRate: equalizerSampleRate))
        {
            if !curve.requiresProcessing {
                player.externalEqualizerStatus = curve.initialStatus
            } else if curve.bands.contains(where: { $0.gain != 0 && $0.frequency >= Double(equalizerSampleRate) / 2 }) {
                player.externalEqualizerStatus = .limitedBySampleRate
            } else {
                player.externalEqualizerStatus = .external
            }
            return
        }

        // A live stream cannot revisit the receiver's current timestamp.
        guard sourceIsSeekable, MPVMediaPackager.supportsEqualization || preparationPlan?.method == .rendering else {
            player.externalEqualizerStatus = .externalUnavailable
            return
        }

        player.externalEqualizerStatus = .pending
        // The packager can be many segments ahead. Replace the window once
        // after a drag, retaining its position, pause state and consent.
        equalizerUpdate = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, self.isPrepared, let player = self.player else { return }

            let curve = player.audioEqualizer
            if self.preparedEqualizer.filterChain(sampleRate: self.equalizerSampleRate) == curve
                .filterChain(sampleRate: self.equalizerSampleRate)
            {
                self.preparedEqualizer = curve
                self.updateEqualizer()
                return
            }
            self.restart(at: .init(time: self.requestedPosition ?? self.currentSourcePosition ?? player.position))
        }
    }

    func updateAudio() {
        guard let player else { return }

        systemPlayer.volume = Float(player.volume / 100)
        systemPlayer.isMuted = player.isMuted
    }

    func updatePlaybackRate() {
        // The receiver may already have paused between clock samples. Setting
        // a nonzero rate would resume it without a play command.
        guard let player, controlsPlayback else { return }

        systemPlayer.defaultRate = Float(player.playbackRate)
        guard isPrepared, requestedPosition == nil, systemPlayer.timeControlStatus != .paused else { return }

        systemPlayer.rate = Float(player.playbackRate)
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
        guard controlsPlayback, isActive != active else { return }

        isActive = active
        encryptedVideoPosition = nil
        if !active, !airPlayRouteSelected {
            returnToLocalPlayback()
        }
    }

    private func start(using url: URL?, approval: UnencryptedStreamingRequest?) async throws {
        try Task.checkCancellation()
        #if os(iOS)
        if routeObservers.isEmpty, selectedOutputIDs == nil {
            installRouteObservers()
        }
        if !routeObservers.isEmpty {
            let queuedHandoff = pendingRoutePlayback != nil
            refreshAirPlayRoute()
            if queuedHandoff, !airPlayRouteSelected {
                throw CancellationError()
            }
        }
        #endif
        if let approval, unencryptedStreamingRequest != approval {
            throw CancellationError()
        }
        let (player, source) = try loadedMedia(using: url)

        if isPrepared, url == overrideURL {
            return
        }

        // A session-local reader cannot be handed off. Reject it before taking control of mpv.
        do {
            try validateSource(source)
        } catch {
            if let playing = pendingRoutePlayback {
                pendingRoutePlayback = nil
                player.pause()
                routeRetry = (playing, false)
            }
            lastError = error
            throw error
        }

        let allowLocalStreaming = approval != nil || allowsUnencryptedLocalStreaming
        let shouldPlay = pendingRoutePlayback ?? routeRetry?.play ?? !player.isPlaybackPausedForPictureInPicture
        invalidate(restore: true)
        allowsUnencryptedLocalStreaming = allowLocalStreaming
        overrideURL = url
        sourceDuration = player.duration
        sourceIsSeekable = player.isSeekable
        desiredPaused = !shouldPlay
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

            if error is CancellationError {
                invalidate(restore: true)
                throw error
            }

            let description = (error as? MPVHTTPMediaServer.ServerError)?.message ?? MPVDiagnosticPrivacy.redact(error.localizedDescription)
            let failure = (error as? MPVPlayerError) ?? .externalPlaybackFailed(description)
            failPlayback(failure)
            throw failure
        }
    }

    private func releaseItem() {
        encryptedVideoPosition = nil
        videoActivityObservation?.invalidate()
        videoActivityObservation = nil
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
            self.failureObserver = nil
        }
        isActive = false
        systemPlayer.pause()
        #if os(iOS)
        if #available(iOS 26, *), systemPlayer.currentItem != nil {
            let arbiter = AVRoutingPlaybackArbiter.shared()
            if arbiter.preferredParticipantForExternalPlayback === systemPlayer {
                arbiter.preferredParticipantForExternalPlayback = nil
            }
        }
        #endif
        systemPlayer.replaceCurrentItem(with: nil)
        if let stream {
            Task { await stream.stop() }
        }
        stream = nil
        preparationPlan = nil
    }

    private func observeVideoActivity(for item: AVPlayerItem, request id: UUID) {
        // A receiver can leave while the initial seek is awaiting a reply.
        // Observe after replacement so the previous item's teardown is ignored.
        let itemID = ObjectIdentifier(item)
        videoActivityObservation = systemPlayer.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] _, change in
            guard let active = change.newValue else { return }

            Task { @MainActor [weak self] in
                guard let self, self.requestID == id, let current = self.systemPlayer.currentItem,
                      ObjectIdentifier(current) == itemID else { return }
                guard active == self.systemPlayer.isExternalPlaybackActive else { return }

                self.updateExternalVideoActivity(isActive: active)
            }
        }
    }

    // A receiver can reject the format after the item becomes ready without
    // changing its status to failed. Never act on a retired item's notification.
    private func observePlaybackFailure(for item: AVPlayerItem, request id: UUID) {
        let itemID = ObjectIdentifier(item)
        failureObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            Task { @MainActor [weak self] in
                guard let self, self.requestID == id, let current = self.systemPlayer.currentItem,
                      ObjectIdentifier(current) == itemID else { return }

                self.refresh(failedToPlayToEnd: true, playbackError: error)
            }
        }
    }

    private func beginRemuxFallback(error: NSError?) -> Bool {
        guard let stream,
              let track = Self.remuxFallback(stream.packagingInfo, failure: stream.failure, error: error) else { return false }

        // Retry each track once and keep that decision across HLS window rebuilds.
        return forcedTranscodes.insert(track).inserted
    }

    private func failPlayback(_ failure: MPVPlayerError) {
        if failure == Self.localStreamingPermissionRequired, stream?.isEncrypted == true, selectedOutputIDs != nil {
            clearKeyCompatibility = .rejected
        }
        // A failed receiver must not start local audio behind the error or permission prompt.
        let play = !desiredPaused
        if selectedOutputIDs != nil {
            desiredPaused = true
        }
        finishSeek(throwing: failure)
        invalidate(restore: true)
        if selectedOutputIDs != nil {
            routeRetry = (play, failure == Self.localStreamingPermissionRequired)
        }
        lastError = failure
    }

    private func returnToLocalPlayback() {
        if controlsPlayback {
            invalidate(restore: true)
        } else if pendingRoutePlayback != nil || routeRetry != nil || unencryptedStreamingRequest != nil {
            let resume = pendingRoutePlayback == true
            invalidate(restore: false)
            if resume {
                player?.play()
            }
        }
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
        encryptedVideoPosition = nil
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

        // A format failure can interrupt a seek. Keep its target through any fallback.
        if stream?.failure != nil || systemPlayer.currentItem?.status == .failed {
            refresh()
            return
        }

        let request = requestID
        requestedPosition = nil
        if !finished {
            lastError = .externalPlaybackFailed("The system player could not complete the seek.")
        }
        setPlaying(!desiredPaused)
        guard requestID == request else { return }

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

    private func restart(at target: SeekTarget, changingRoute: Bool = false) {
        let paused = desiredPaused

        invalidate(restore: false, preservingSeek: !changingRoute)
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
                self.failPlayback((error as? MPVPlayerError) ?? .externalPlaybackFailed(description))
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
                guard systemPlayer.currentItem === item, item.status != .failed, stream?.failure == nil else { return }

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

    private func rejectedEncryption(_ item: AVPlayerItem, error: NSError?) -> Bool {
        guard stream?.isEncrypted == true, stream?.failure == nil else { return false }

        // All the media URLs in a locally generated playlist use the same HTTP
        // origin. Only the ClearKey identifier needs a custom URL scheme.
        if item.errorLog()?.events.contains(where: { $0.errorStatusCode == NSURLErrorUnsupportedURL }) == true {
            return true
        }
        var cause = error
        while let current = cause {
            if current.domain == AVFoundationErrorDomain, current.code == AVError.contentIsProtected.rawValue {
                return true
            }
            if current.domain == NSURLErrorDomain, current.code == NSURLErrorUnsupportedURL {
                return true
            }
            cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private func checkPreparationFailure(_ item: AVPlayerItem) throws {
        if let failure = stream?.failure {
            throw MPVHTTPMediaServer.ServerError(failure)
        }
        if rejectedEncryption(item, error: item.error as NSError?) {
            throw Self.localStreamingPermissionRequired
        }
        if item.status == .failed {
            throw MPVPlayerError.externalPlaybackFailed(item.error
                .map { MPVDiagnosticPrivacy.redact($0.localizedDescription) } ?? "The system player cannot open this media.")
        }
    }

    private func waitForReadyItem(_ item: AVPlayerItem, request id: UUID) async throws -> Double {
        // An HLS item can become playable before its first seekable range arrives.
        // Observe both properties before reading them so neither transition can be missed.
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let status = item.observe(\.status, options: [.initial]) { _, _ in signal.yield() }
        let pendingStream = stream
        let ranges = pendingStream == nil ? nil : item.observe(\.seekableTimeRanges) { _, _ in signal.yield() }
        // Unsupported key URLs can be reported long before AVPlayer finishes retrying.
        let errors = pendingStream?.isEncrypted == true ? NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: item,
            queue: nil
        ) { _ in signal.yield() } : nil
        pendingStream?.onFailure = { signal.yield() }
        let timeout = Task {
            try await Task.sleep(for: .seconds(60))
            signal.finish()
        }
        defer {
            status.invalidate()
            ranges?.invalidate()
            if let errors {
                NotificationCenter.default.removeObserver(errors)
            }
            pendingStream?.onFailure = nil
            timeout.cancel()
            signal.finish()
        }

        for await _ in changes {
            try validate(id)
            try checkPreparationFailure(item)
            guard item.status == .readyToPlay else { continue }
            guard stream != nil else { return 0 }

            if let origin = item.seekableTimeRanges.first?.timeRangeValue.start.seconds, origin.isFinite {
                return origin
            }
        }
        try validate(id)
        throw MPVPlayerError.externalPlaybackFailed(
            item.status == .readyToPlay ? "The HLS timeline is unavailable." : "System playback preparation timed out."
        )
    }

    private func prepare(at destination: SeekTarget, request id: UUID) async throws {
        try validate(id)
        let position = destination.time
        guard let player, let originalURL = player.mediaInformation.sourceURL else {
            throw CancellationError()
        }

        player.externalEqualizerStatus = player.audioEqualizer.initialStatus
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
        let direct = forcedTranscodes.isEmpty ? try await canPlayDirectly(asset, options: options, isAlternate: overrideURL != nil) : false

        try validate(id)

        while true {
            do {
                try await prepareItem(at: destination, source: originalURL, asset: direct ? asset : nil, options: options, request: id)
                break
            } catch {
                try validate(id)
                guard !(error is CancellationError), (error as? MPVPlayerError) != Self.localStreamingPermissionRequired,
                      beginRemuxFallback(error: systemPlayer.currentItem?.error as NSError?)
                else {
                    throw error
                }

                // Keep the caller's task, security scope, pending seek and playback intent.
                releaseItem()
            }
        }

        try validate(id)
        isPreparing = false
        isPrepared = true
        equalizerSampleRate = options.equalizerSampleRate
        preparedEqualizer = direct ? .init() : options.equalizer
        updateEqualizer(allowHandback: false)
        requestedPosition = nil
        setPlaying(!desiredPaused)
        try validate(id)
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

    private func prepareItem(
        at destination: SeekTarget,
        source: URL,
        asset: AVURLAsset?,
        options: MPVMediaPackagingOptions,
        request id: UUID
    ) async throws {
        let position = destination.time
        let item: AVPlayerItem

        if let asset {
            preparationPlan = .direct
            item = AVPlayerItem(asset: asset)
        } else {
            guard let player else { throw CancellationError() }
            guard !needsStreamingConsent else { throw Self.localStreamingPermissionRequired }

            let stream = try MPVHLSStream(startTime: position, allowsUnencryptedStreaming: allowsUnencryptedLocalStreaming)
            self.stream = stream

            var options = options
            for track in forcedTranscodes {
                options.input["mpvui-force-\(track.rawValue)-transcode"] = "1"
            }
            let url = try await stream.start(
                source: source,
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
            item = AVPlayerItem(asset: stream.asset(url: url))
        }

        item.preferredForwardBufferDuration = 6
        #if os(iOS)
        // The local audio renderer can also own a player. Give the selected
        // movie priority on AirPlay without overriding another host preference.
        if #available(iOS 26, *), airPlayRouteSelected, !isAudioOnly {
            let arbiter = AVRoutingPlaybackArbiter.shared()
            if arbiter.preferredParticipantForExternalPlayback == nil {
                arbiter.preferredParticipantForExternalPlayback = systemPlayer
            }
        }
        #endif
        systemPlayer.replaceCurrentItem(with: item)
        observeVideoActivity(for: item, request: id)
        updateAudio()
        updatePlaybackRate()

        let origin = try await waitForReadyItem(item, request: id)
        try validate(id)
        timelineOrigin = origin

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
                try checkPreparationFailure(item)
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

        try checkPreparationFailure(item)
        observePlaybackFailure(for: item, request: id)
    }

    private func refresh(failedToPlayToEnd: Bool = false, playbackError: NSError? = nil) {
        // Detect a receiver disconnect before reading the reset clock or rate.
        updateExternalVideoActivity(isActive: systemPlayer.isExternalPlaybackActive)
        guard isPrepared, let player, let item = systemPlayer.currentItem else { return }

        if item.status == .failed || stream?.failure != nil || failedToPlayToEnd {
            let error = playbackError ?? item.error as NSError?
            if rejectedEncryption(item, error: error) {
                failPlayback(Self.localStreamingPermissionRequired)
                return
            }
            if beginRemuxFallback(error: error) {
                restart(at: .init(time: requestedPosition ?? player.position))
                return
            }
            failPlayback(.externalPlaybackFailed(stream?.failure ?? error
                    .map { MPVDiagnosticPrivacy.redact($0.localizedDescription) } ?? "External playback failed."))
            return
        }

        guard requestedPosition == nil else { return }

        let receiverPosition = currentSourcePosition
        let position = receiverPosition ?? player.position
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

        if clearKeyCompatibility == .unknown, selectedOutputIDs != nil, isActive, state == .playing,
           stream?.isEncrypted == true, !isAudioOnly, let receiverPosition
        {
            if let encryptedVideoPosition, receiverPosition > encryptedVideoPosition {
                clearKeyCompatibility = .observedPlayback
            }
            encryptedVideoPosition = receiverPosition
        } else {
            encryptedVideoPosition = nil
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
            if options.audioIndex != -2, tracks.contains(where: { $0.type == .audio && $0.isSelected }),
               options.equalizer.requiresProcessing(sampleRate: options.equalizerSampleRate)
            {
                if !options.requiresRenderer, !MPVMediaPackager.supportsEqualization {
                    throw MPVMediaPackager.equalizerUnavailable
                }
                return false
            }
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
