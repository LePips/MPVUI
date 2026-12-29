import AVFoundation
import Foundation
import MPVCore
import Observation

/// Playback control and observable state for one mpv session.
/// For overlapping transitions between songs, use ``MPVAudioQueue``.
///
/// Keep the player alive across view updates and attach an ``MPVVideoPlayer``
/// for rendering. Configure and load media on the main actor:
///
/// ```swift
/// let player = MPVPlayer(configuration: .init(automaticallyPlays: false))
/// player.load(URL(filePath: "/path/to/movie.mp4"), startTime: .seconds(30))
/// ```
@MainActor
@Observable
public final class MPVPlayer {

    /// Immutable settings used to create the underlying mpv client.
    /// Runtime controls update the player's state, leaving these defaults unchanged.
    public let configuration: MPVPlayerConfiguration

    /// The playback lifecycle state.
    public private(set) var state: MPVPlaybackState = .idle

    /// Current playback position.
    public private(set) var position: Duration = .zero

    /// Current media duration, or zero when unknown.
    public private(set) var duration: Duration = .zero

    /// Whether the current source supports seeking.
    public private(set) var isSeekable = false

    /// Whether playback is intended to remain paused, including while seeking or buffering.
    public private(set) var isPaused = true

    /// Whether the source completed its initial playback restart, including audio-only and paused playback.
    /// Remains true during seeks and buffering. Loading, stop, EOF, and fatal failure clear it.
    public private(set) var isPlaybackReady = false

    /// Current chapter index, or `nil` when no chapter is active.
    public private(set) var currentChapterIndex: Int?

    /// Whether detailed playback counters are sampled. Disabled by default.
    public private(set) var isDiagnosticsEnabled = false

    /// Current demuxer and network buffer state.
    public private(set) var bufferStatus: MPVBufferStatus = .empty

    /// Metadata, tracks, codecs, dimensions, and HDR information.
    public private(set) var mediaInformation: MPVMediaInformation = .empty {
        didSet {
            if !tracksByType.isEmpty, oldValue.tracks != mediaInformation.tracks {
                tracksByType.removeAll(keepingCapacity: true)
            }
        }
    }

    /// Decoder and rendering counters reported by the active engine.
    public private(set) var playbackDiagnostics = MPVPlaybackDiagnostics()

    /// The ordered GLSL hooks selected for local Metal playback, including hooks queued before a video opens.
    public private(set) var videoShaders: [MPVRenderingQuality.ShaderSource]

    /// Configured color target and its evidence, separate from screen luminance.
    public private(set) var renderColorStatus: MPVRenderColorStatus = .unknown

    /// The current item's source profile, validated native output, and lossy conversion status.
    public private(set) var dolbyVisionStatus: MPVDolbyVisionStatus = .unknown

    /// The most recent feature request evaluated against the configured renderer.
    public private(set) var videoFeatureRequestResult: MPVVideoFeatureRequestResult?

    /// Requested curve, including live edits made while playback is stopped.
    public private(set) var audioEqualizer: MPVAudioEqualizer
    /// Playback volume in mpv's `0...100` range.
    public private(set) var volume: Double
    /// Whether audio output is muted.
    public private(set) var isMuted = false

    /// Current playback-rate multiplier.
    public private(set) var playbackRate: Double

    /// The most recent playback error.
    public private(set) var lastError: MPVPlayerError?

    /// Receives mpv log messages on the main actor at the configured log level.
    @ObservationIgnored
    public var logHandler: (@MainActor @Sendable (MPVLogMessage) -> Void)?

    /// Whether plain text subtitles are intercepted for app presentation.
    public private(set) var isTextSubtitleInterceptionEnabled = false
    var externalEqualizerStatus: MPVAudioEqualizer.Status?
    private var localEqualizerStatus: MPVAudioEqualizer.Status

    private var hasPlaybackFrame = false
    @ObservationIgnored
    private var tracksByType: [MPVTrackType: [MPVMediaTrack]] = [:]

    @ObservationIgnored
    private var storedExternalPlayback: MPVExternalPlaybackController?

    @ObservationIgnored
    private var storedPictureInPicture: MPVPictureInPictureController?
    @ObservationIgnored
    private var storedSampleBufferDisplayLayer: AVSampleBufferDisplayLayer?
    private var storedSampleBufferOSDLayer: AVSampleBufferDisplayLayer?
    @ObservationIgnored
    private var pictureInPictureSurfaceToken: UUID?
    @ObservationIgnored
    private var hasAttachedSampleBufferOutput = false
    @ObservationIgnored
    private var sampleBufferRenderTarget: MPVRenderTarget?
    @ObservationIgnored
    private weak var activePlatformSurface: MPVPlatformVideoPlayer?
    @ObservationIgnored
    private weak var renderingPlatformSurface: MPVPlatformVideoPlayer?
    private var displaySwitch: MPVDisplayMatchingCoordinator.ModeSwitch = .idle
    @ObservationIgnored
    private var autoplayDisplayTask: Task<Void, Never>?
    @ObservationIgnored
    private var autoplayDisplayDeadline: ContinuousClock.Instant?

    @ObservationIgnored
    private var requestedVideoFeatures: Set<MPVVideoFeature> = []

    @ObservationIgnored
    private var engine: MPVSession?
    @ObservationIgnored
    private var activeRenderSurfaceToken: UUID?
    private var playbackGeneration: UInt64 = 0

    private let prefetchCandidates = MPVPrefetchCandidates()
    private let textSubtitleSnapshots = TextSubtitleSnapshotBroadcaster()
    @ObservationIgnored
    private let playbackEvents = MPVPlaybackEventBroadcaster()

    /// Effective processing or the limitation of the current playback route.
    public var audioEqualizerStatus: MPVAudioEqualizer.Status {
        externalEqualizerStatus ?? localEqualizerStatus
    }

    /// Whether the platform currently reports a display mode switch.
    /// This remains true if playback resumes before the platform reports the end.
    public var isDisplayModeSwitchInProgress: Bool {
        displaySwitch != .idle
    }

    /// Identity of the active playback generation. Loading and stopping invalidate older work,
    /// even when the same URL is loaded again. Values are local to this player instance.
    public var generation: UInt64 {
        playbackGeneration
    }

    /// Whether the current item has produced a video frame.
    public var hasVideoFrame: Bool {
        hasPlaybackFrame && mediaInformation.dimensions != nil
    }

    /// The configured video output. It remains unchanged for this player's lifetime.
    public var videoOutput: MPVPlayerConfiguration.VideoOutput {
        configuration.videoOutput
    }

    /// AirPlay playback with on-device remuxing and conversion when needed.
    ///
    /// - Important: Experimental.
    public var externalPlayback: MPVExternalPlaybackController {
        externalPlayback(using: AVPlayer.init)
    }

    /// System picture-in-picture controls for this playback session.
    public var pictureInPicture: MPVPictureInPictureController {
        if let storedPictureInPicture {
            return storedPictureInPicture
        }

        let controller = MPVPictureInPictureController(player: self)
        storedPictureInPicture = controller

        if let activePlatformSurface {
            controller.attach(to: activePlatformSurface)
        }

        return controller
    }

    /// Features supported by the current item and backend. Distinguishes inline
    /// SwiftUI content from graphics composited into native video samples.
    public var videoFeatureCapabilities: MPVVideoFeatureCapabilities {
        MPVVideoFeatureCapabilities(
            backend: videoOutput.coreValue,
            dolbyVision: dolbyVisionStatus,
            hasVideo: mediaInformation.videoCodec != nil || dolbyVisionStatus.sourceProfile != nil,
            pictureInPictureRequiresNativeOutput: Self.pictureInPictureRequiresNativeOutput,
            supportsPictureInPicture: Self.platformSupportsPictureInPicture
        )
    }

    /// All reported video tracks.
    ///
    /// - Complexity: O(n), where n is the number of reported tracks.
    public var videoTracks: [MPVMediaTrack] {
        tracks(of: .video)
    }

    /// All reported audio tracks.
    ///
    /// - Complexity: O(n), where n is the number of reported tracks.
    public var audioTracks: [MPVMediaTrack] {
        tracks(of: .audio)
    }

    /// All reported subtitle tracks.
    ///
    /// - Complexity: O(n), where n is the number of reported tracks.
    public var subtitleTracks: [MPVMediaTrack] {
        tracks(of: .subtitle)
    }

    var isUsingExternalPlayback: Bool {
        storedExternalPlayback?.controlsPlayback == true
    }

    /// Creates an empty player with the supplied configuration.
    public init(configuration: MPVPlayerConfiguration = .init()) {
        self.configuration = configuration
        videoShaders = configuration.videoOutput == .metal ? configuration.renderingQuality.shaderSources : []
        dolbyVisionStatus = MPVDolbyVisionStatus(requestedPolicy: configuration.dolbyVisionPolicy)
        audioEqualizer = configuration.audio.equalizer
        localEqualizerStatus = configuration.audio.equalizer.initialStatus
        volume = configuration.volume
        playbackRate = configuration.playbackRate
        playbackEvents.reset(makePlaybackSnapshot())

        engine = MPVSession(configuration: configuration) { [weak self] emission in
            self?.apply(emission)
        }
    }

    /// Creates a player and loads the URL. Video waits for an attached view.
    public convenience init(
        url: URL,
        configuration: MPVPlayerConfiguration = .init()
    ) {
        self.init(configuration: configuration)
        load(url)
    }

    nonisolated deinit {
        autoplayDisplayTask?.cancel()
        performMainActorCleanup { [storedExternalPlayback, storedPictureInPicture, textSubtitleSnapshots, playbackEvents, engine] in
            storedExternalPlayback?.invalidate(restore: false)
            storedPictureInPicture?.invalidate()
            textSubtitleSnapshots.terminate()
            playbackEvents.terminate()
            engine?.shutdownSynchronously()
        }
    }

    /// Ordered lifecycle and operation events from this player's existing session.
    /// Replays a snapshot on subscription. Buffers without dropping events until consumed
    /// or canceled, and finishes when the player is released. Position ticks, diagnostics,
    /// subtitles, and logs use their own APIs. Events are enqueued after observable state updates.
    public func makeEventStream() -> AsyncStream<MPVPlaybackEvent> {
        // Player settings and cue clears can precede the corresponding engine update.
        var snapshot = playbackEvents.snapshot
        snapshot.volume = volume
        snapshot.isMuted = isMuted
        snapshot.playbackRate = playbackRate
        snapshot.isDiagnosticsEnabled = isDiagnosticsEnabled
        snapshot.interceptsTextSubtitles = isTextSubtitleInterceptionEnabled
        snapshot.subtitles = textSubtitleSnapshots.latest
        snapshot.error = lastError
        snapshot.audioEqualizer = audioEqualizer
        snapshot.audioEqualizerStatus = audioEqualizerStatus
        snapshot.videoShaders = videoShaders
        return playbackEvents.subscribe(replaying: snapshot)
    }

    /// Replays the current timeline, then buffers only the newest update for each subscriber.
    /// Slow consumers may skip positions. Lifecycle and terminal events remain in ``makeEventStream()``.
    public func makeTimingStream() -> AsyncStream<MPVPlaybackTiming> {
        playbackEvents.subscribeToTiming()
    }

    /// Returns the current PCM level as linear RMS in `0...1`, before volume and mute.
    /// Enable ``MPVAudioConfiguration/isLevelMeteringEnabled`` when creating the player.
    /// Returns `nil` when the player has no measurement, including during pause or passthrough.
    public func audioLevel() async -> Double? {
        await readAudioMeter { await $0.audioLevel() }
    }

    /// Returns five linear RMS levels in `0...1` from bass to treble, before volume and mute.
    /// The bands cross over near 120, 400, 1,400 and 4,500 Hz.
    /// Requires ``MPVAudioConfiguration/isLevelMeteringEnabled`` and returns `nil` when unavailable.
    public func audioBandLevels() async -> [Double]? {
        await readAudioMeter { await $0.audioBandLevels() }
    }

    /// Starts preparing a finite HTTP resource without disturbing playback. Keep the handle until selection or cancellation.
    /// Loading the handle or an unambiguous matching URL takes over its validated ranges and active request.
    /// A nonzero start uses mpv to locate the container metadata and packets within the same byte budget.
    public nonisolated func startPrefetch(
        _ url: URL,
        startTime: Duration? = nil,
        maximumBytes: Int64 = 4 * 1024 * 1024,
        playbackCacheBytes: Int64 = 16 * 1024 * 1024,
        concurrency: MPVHTTPConcurrency = .adaptive()
    ) -> MPVPrefetchHandle {
        let candidate = startPrefetch(
            URLRequest(url: url),
            startTime: startTime,
            maximumBytes: maximumBytes,
            playbackCacheBytes: playbackCacheBytes,
            concurrency: concurrency
        )
        prefetchCandidates.register(candidate)
        return candidate
    }

    /// Starts a finite HTTP GET with byte ranges and a strong ETag. Load the handle explicitly for custom requests.
    /// Cross-origin redirects drop custom headers. The start defaults to the player configuration.
    /// Each candidate stores up to `maximumBytes` (at least one). Playback adds a rolling cache
    /// of `playbackCacheBytes` (at least 64 KiB) per reader for the remaining data.
    public nonisolated func startPrefetch(
        _ request: URLRequest,
        startTime: Duration? = nil,
        maximumBytes: Int64 = 4 * 1024 * 1024,
        playbackCacheBytes: Int64 = 16 * 1024 * 1024,
        concurrency: MPVHTTPConcurrency = .adaptive()
    ) -> MPVPrefetchHandle {
        MPVPrefetchHandle(
            request: request,
            startTime: startTime?.clampPositiveOrZero ?? configuration.startTime,
            maximumBytes: maximumBytes,
            playbackCacheBytes: playbackCacheBytes,
            concurrency: concurrency,
            options: configuration.additionalOptions
        )
    }

    /// Waits for a finite HTTP resource to be prepared. Use `startPrefetch` to load it before preparation finishes.
    /// Throws `URLError(.dataLengthExceedsMaximum)` if the metadata and seek require more than the byte budget.
    public nonisolated func prefetch(
        _ url: URL,
        startTime: Duration? = nil,
        maximumBytes: Int64 = 4 * 1024 * 1024,
        playbackCacheBytes: Int64 = 16 * 1024 * 1024,
        concurrency: MPVHTTPConcurrency = .adaptive()
    ) async throws -> MPVMediaSource {
        try Task.checkCancellation()
        return try await startPrefetch(
            url,
            startTime: startTime,
            maximumBytes: maximumBytes,
            playbackCacheBytes: playbackCacheBytes,
            concurrency: concurrency
        ).waitForPreparation()
    }

    /// Waits for a finite, range-capable HTTP GET to finish preparing. Cancelling the task discards unused ranges.
    public nonisolated func prefetch(
        _ request: URLRequest,
        startTime: Duration? = nil,
        maximumBytes: Int64 = 4 * 1024 * 1024,
        playbackCacheBytes: Int64 = 16 * 1024 * 1024,
        concurrency: MPVHTTPConcurrency = .adaptive()
    ) async throws -> MPVMediaSource {
        try Task.checkCancellation()
        return try await startPrefetch(
            request,
            startTime: startTime,
            maximumBytes: maximumBytes,
            playbackCacheBytes: playbackCacheBytes,
            concurrency: concurrency
        ).waitForPreparation()
    }

    /// Starts playback from the available bytes and continues the active request at playback priority.
    /// The handle's prepared position applies unless overridden.
    public func load(_ candidate: MPVPrefetchHandle, playAutomatically: Bool? = nil, startTime: Duration? = nil) {
        load(candidate.playbackSource(), playAutomatically: playAutomatically, startTime: startTime)
    }

    /// Loads new media. Audio-only media plays without a video view.
    ///
    /// Reuses a matching URL prefetch from this player when the choice is unambiguous.
    /// Omitted options use the prepared position or configuration. Negative start times become zero.
    /// Media containing video waits for a view before starting either stream.
    /// On tvOS, autoplay also waits for the active display to finish matching the video.
    /// Call ``disableTrack(_:)`` with `.video` after loading to play only its audio.
    public func load(
        _ url: URL,
        playAutomatically: Bool? = nil,
        startTime: Duration? = nil
    ) {
        load(.init(url: url), playAutomatically: playAutomatically, startTime: startTime)
    }

    /// Plays a media source. The start time defaults to the prepared position, then the player configuration.
    public func load(_ source: MPVMediaSource, playAutomatically: Bool? = nil, startTime: Duration? = nil) {
        let autoplay = playAutomatically ?? configuration.automaticallyPlays
        let waitForRoute = storedExternalPlayback?.willLoadMedia(autoplay: autoplay) == true
        cancelAutoplayDisplayPreparation()

        let source = prefetchCandidates.resolve(source, startTime: startTime?.clampPositiveOrZero ?? configuration.startTime)
        let normalizedStartTime = startTime?.clampPositiveOrZero ?? source.startTime

        isPaused = !autoplay

        let effectiveStartTime = normalizedStartTime ?? configuration.startTime ?? .zero

        playbackGeneration &+= 1

        if isTextSubtitleInterceptionEnabled {
            textSubtitleSnapshots.clear()
        }

        state = .loading
        localEqualizerStatus = audioEqualizer.initialStatus
        lastError = nil
        position = effectiveStartTime
        duration = .zero
        isSeekable = false
        currentChapterIndex = nil
        hasPlaybackFrame = false
        bufferStatus = .empty
        mediaInformation = MPVMediaInformation(sourceURL: source.url)
        playbackDiagnostics = MPVPlaybackDiagnostics()
        renderColorStatus = .unknown
        dolbyVisionStatus = MPVDolbyVisionStatus(requestedPolicy: configuration.dolbyVisionPolicy)
        requestedVideoFeatures = []
        videoFeatureRequestResult = nil
        isPlaybackReady = false
        playbackEvents.reset(makePlaybackSnapshot())

        #if os(tvOS)
        let waitForDisplayMatching = configuration.displayMatching != .disabled
        #else
        let waitForDisplayMatching = false
        #endif
        engine?.load(
            source,
            playAutomatically: waitForRoute ? false : playAutomatically,
            startTime: normalizedStartTime,
            generation: playbackGeneration,
            waitForDisplayMatching: waitForDisplayMatching
        )
    }

    /// Prepares tvOS display matching for the current item without starting playback.
    /// Load with `playAutomatically: false` and attach a video view before calling.
    /// Await the result before calling ``play()``. A paused first frame may be visible,
    /// so keep any startup cover in place until preparation finishes.
    ///
    /// Criteria must remain unchanged and the platform must report no switch for
    /// 500 milliseconds. The deadline includes metadata discovery. Cancellation,
    /// timeout, and unsupported routes leave the user's pause intent unchanged.
    /// Later metadata or display changes can still trigger another mode switch.
    public func prepareDisplayMatching(
        timeout: Duration = .seconds(8)
    ) async -> MPVDisplayMatchingPreparationResult {
        guard configuration.displayMatching != .disabled else { return .disabled }
        guard isPaused else { return .requiresPausedPlayback }
        guard let surface = renderingPlatformSurface else { return .unavailable }

        return await surface.displayMatchingForPreparation().prepare(timeout: timeout)
    }

    /// Enables or disables detailed diagnostics sampling.
    /// Decoder and fallback changes are reported regardless of this setting.
    public func setDiagnosticsEnabled(_ enabled: Bool) {
        isDiagnosticsEnabled = enabled
        engine?.setDiagnosticsEnabled(enabled)
    }

    /// Starts or resumes playback.
    public func play() {
        if handleExternalPlaybackRequest(true) {
            return
        }
        engine?.play()
    }

    /// Pauses playback.
    public func pause() {
        if handleExternalPlaybackRequest(false) {
            return
        }
        engine?.pause()
    }

    /// Toggles between playing and paused.
    public func togglePlayback() {
        if handleExternalPlaybackRequest(isPaused) {
            return
        }
        engine?.togglePlayback()
    }

    /// Stops the current item and retires its native playback session.
    /// The source and runtime settings remain available for replay with ``play()``.
    public func stop() {
        cancelAutoplayDisplayPreparation()
        storedExternalPlayback?.invalidate(restore: false)
        storedPictureInPicture?.stop()
        playbackGeneration &+= 1

        isPlaybackReady = false
        state = .stopped
        localEqualizerStatus = audioEqualizer.initialStatus
        isPaused = true
        position = .zero
        currentChapterIndex = nil
        hasPlaybackFrame = false
        bufferStatus = .empty
        playbackEvents.reset(makePlaybackSnapshot())

        if isTextSubtitleInterceptionEnabled {
            textSubtitleSnapshots.clear()
        }

        engine?.stop(generation: playbackGeneration)
    }

    /// Seeks to an absolute timeline position, clamped to the known media duration.
    /// Negative positions become zero, including when the duration is unknown.
    public func seek(to time: Duration) {
        seek(to: time, precision: .exact)
    }

    /// Seeks to a source timestamp with the requested precision.
    public func seek(to time: Duration, precision: MPVSeekPrecision) {
        // Each backend resolves its own timeline, including live cache windows.
        if isUsingExternalPlayback {
            storedExternalPlayback?.seek(.absolute(time), precision: precision)
            return
        }

        engine?.seek(to: time, precision: precision)
    }

    /// Seeks by a relative duration.
    public func seek(by offset: Duration) {
        seek(by: offset, precision: .exact)
    }

    /// Seeks forward or backward with the requested precision.
    public func seek(by offset: Duration, precision: MPVSeekPrecision) {
        if isUsingExternalPlayback {
            storedExternalPlayback?.seek(.relative(offset), precision: precision)
            return
        }

        engine?.seek(by: offset, precision: precision)
    }

    /// Seeks and returns the native destination after playback restarts, preserving play/pause intent.
    /// Requests during loading wait for readiness. Seeking back from EOF reopens the same source.
    /// A newer seek, stop, source replacement, or task cancellation cancels the wait.
    /// Canceling does not undo an already accepted seek. The timeout includes waiting for readiness.
    ///
    /// - Throws: `MPVPlayerError` on unavailability, failure, or timeout, or `CancellationError`.
    public func seekAndWait(to time: Duration, timeout: Duration = .seconds(8)) async throws -> MPVSeekResult {
        try await seekAndWait(to: time, precision: .exact, timeout: timeout)
    }

    /// Seeks to a timestamp with the requested precision and returns the native destination.
    public func seekAndWait(
        to time: Duration,
        precision: MPVSeekPrecision,
        timeout: Duration = .seconds(8)
    ) async throws -> MPVSeekResult {
        try await seekAndWait(.absolute(time), precision: precision, timeout: timeout)
    }

    /// Seeks relative to the current position and waits for the resolved destination.
    public func seekAndWait(by offset: Duration, timeout: Duration = .seconds(8)) async throws -> MPVSeekResult {
        try await seekAndWait(by: offset, precision: .exact, timeout: timeout)
    }

    /// Seeks by a signed offset with the requested precision and returns the native destination.
    public func seekAndWait(
        by offset: Duration,
        precision: MPVSeekPrecision,
        timeout: Duration = .seconds(8)
    ) async throws -> MPVSeekResult {
        try await seekAndWait(.relative(offset), precision: precision, timeout: timeout)
    }

    /// Advances one decoded frame and pauses playback.
    public func stepForward() {
        guard allowLocalPlaybackOperation("Frame stepping") else { return }

        engine?.frameStep(backward: false)
    }

    /// Moves backward by one decoded frame and pauses playback.
    public func stepBackward() {
        guard allowLocalPlaybackOperation("Frame stepping") else { return }

        engine?.frameStep(backward: true)
    }

    /// Replaces the equalizer without changing the media or track selection.
    /// Active HLS playback prepares a new window after edits settle because buffered AAC is immutable.
    public func setAudioEqualizer(_ value: MPVAudioEqualizer) {
        guard audioEqualizer != value else { return }

        audioEqualizer = value
        if !value.requiresProcessing || localEqualizerStatus != .active {
            localEqualizerStatus = value.initialStatus
        }
        engine?.setAudioEqualizer(value)
        storedExternalPlayback?.updateEqualizer()
    }

    /// Sets playback volume in mpv's `0...100` range.
    /// Values outside the range are clamped. NaN leaves the current volume unchanged.
    public func setVolume(_ newVolume: Double) {
        guard !newVolume.isNaN else { return }

        let normalized = MPVSessionConfiguration.normalizedVolume(newVolume)
        volume = normalized
        storedExternalPlayback?.updateAudio()
        publishExternalAudio()
        engine?.setVolume(normalized)
    }

    /// Sets whether audio is muted.
    public func setMuted(_ muted: Bool) {
        isMuted = muted
        storedExternalPlayback?.updateAudio()
        publishExternalAudio()
        engine?.setMuted(muted)
    }

    /// Toggles audio muting.
    public func toggleMute() {
        setMuted(!isMuted)
    }

    /// Sets a positive playback-rate multiplier.
    /// Values are clamped to `0.01...100`. Nonpositive or non-finite values are ignored.
    public func setPlaybackRate(_ rate: Double) {
        guard rate.isFinite, rate > 0 else { return }

        let normalized = MPVSessionConfiguration.normalizedPlaybackRate(rate)
        playbackRate = normalized
        storedExternalPlayback?.updatePlaybackRate()
        publishExternalAudio()
        engine?.setPlaybackRate(normalized)
    }

    /// Replaces the shader chain on the current Metal video. Pass an empty array to restore the original picture.
    /// The selection persists across loads. Observe ``videoShaders`` for accepted list changes,
    /// ``lastError`` for rejected updates, and ``logHandler`` for shader compiler messages.
    public func setVideoShaders(_ shaders: [MPVRenderingQuality.ShaderSource]) {
        guard allowLocalPlaybackOperation("Video shaders") else { return }

        engine?.setVideoShaders(shaders)
    }

    /// Selects a video, audio, or subtitle track using its ``MPVMediaTrack/id``.
    /// Selects subtitle tracks as primary. Use ``selectSubtitle(_:for:)``
    /// to choose a secondary track.
    public func selectTrack(_ id: MPVMediaTrackIdentifier) {
        guard allowLocalPlaybackOperation("Track selection") else { return }

        if id.type == .subtitle {
            selectSubtitle(id)
        } else {
            engine?.selectTrack(id)
        }
    }

    /// Disables the selected track of the given type.
    /// For subtitles, disables the primary selection only.
    public func disableTrack(_ type: MPVTrackType) {
        guard allowLocalPlaybackOperation("Track selection") else { return }

        engine?.disableTrack(type)
    }

    /// Selects a subtitle track for one role, or turns that role off with `nil`.
    /// Identifiers must come from ``subtitleTracks`` for the current item.
    /// Selecting a track already used by the other role moves it to this role.
    /// Selection is asynchronous. Observe ``selectedSubtitle(for:)`` for the result.
    /// Invalid identifiers report ``MPVPlayerError/invalidSubtitleTrack(_:)`` via ``lastError``.
    public func selectSubtitle(
        _ id: MPVMediaTrackIdentifier?,
        for role: MPVSubtitleRole = .primary
    ) {
        guard allowLocalPlaybackOperation("Subtitle selection") else { return }

        if let id {
            guard id.type == .subtitle,
                  let track = mediaInformation.tracks.first(where: { $0.id == id })
            else {
                lastError = .invalidSubtitleTrack(id)
                return
            }

            if subtitleUsesNativeComposition(codec: track.codec) {
                requestVideoFeatures([.inlineSubtitles])
            }
        }

        engine?.selectSubtitle(id, for: role)
    }

    /// Returns the selected track for a subtitle role, including when hidden.
    ///
    /// - Complexity: O(n), where n is the number of reported tracks.
    public func selectedSubtitle(for role: MPVSubtitleRole = .primary) -> MPVMediaTrack? {
        mediaInformation.tracks.first { $0.type == .subtitle && $0.subtitleRole == role }
    }

    /// Loads an external video, audio, or subtitle file.
    public func loadExternalTrack(
        _ url: URL,
        type: MPVTrackType,
        select: Bool = true
    ) {
        guard allowLocalPlaybackOperation("External tracks") else { return }

        engine?.loadExternalTrack(url, type: type, select: select)
    }

    /// Imports an external resource and returns its tracks after native loading finishes.
    ///
    /// Call after loading a source. Requests made before media readiness wait for it.
    /// Repeated loads of the same source and category reuse the existing tracks.
    /// A client identity identifies one resource per category within the current media item.
    /// Canceling the task, stopping, or replacing the source cancels an outstanding request.
    /// Newer track selections take precedence over the descriptor's selection.
    ///
    /// - Throws: `MPVPlayerError` on loading failure, or `CancellationError` on cancellation.
    public func loadExternalTrack(_ source: MPVExternalTrack) async throws -> MPVExternalTrackLoadResult {
        guard !isUsingExternalPlayback else {
            throw MPVPlayerError.externalPlaybackFailed("External tracks can be changed after returning to local playback.")
        }
        guard let engine else {
            throw MPVPlayerError.clientUnavailable
        }

        let generation = playbackGeneration
        let result: Result<MPVExternalTrackLoadResult, any Error>
        do {
            result = try await .success(engine.loadExternalTrack(source))
        } catch {
            result = .failure(error)
        }
        await engine.synchronizeUpdates()
        try Task.checkCancellation()
        guard generation == playbackGeneration else {
            throw CancellationError()
        }

        return try result.get()
    }

    /// Loads an external subtitle file and selects its first track in the given
    /// role. Pass `nil` to add the file without selecting it. You can queue this
    /// after ``load(_:playAutomatically:startTime:)``, before the media or render surface is ready.
    public func loadExternalSubtitle(_ url: URL, selecting role: MPVSubtitleRole? = .primary) {
        guard allowLocalPlaybackOperation("External subtitles") else { return }

        engine?.loadExternalTrack(
            url,
            type: .subtitle,
            select: role != nil,
            subtitleRole: role ?? .primary
        )
    }

    /// Sets audio delay. Negative values make audio play earlier.
    public func setAudioDelay(_ delay: Duration) {
        guard allowLocalPlaybackOperation("Audio delay") else { return }

        engine?.setAudioDelay(delay)
    }

    /// Sets subtitle delay. Negative values show subtitles earlier.
    public func setSubtitleDelay(_ delay: Duration, for role: MPVSubtitleRole = .primary) {
        guard allowLocalPlaybackOperation("Subtitle delay") else { return }

        engine?.setSubtitleDelay(delay, for: role)
    }

    /// Hides or shows one subtitle role without changing its selected track.
    public func setSubtitlesVisible(_ visible: Bool, for role: MPVSubtitleRole = .primary) {
        guard allowLocalPlaybackOperation("Subtitle visibility") else { return }

        engine?.setSubtitlesVisible(visible, for: role)
    }

    /// Enables or disables plain text interception. ASS and bitmap subtitles still use mpv.
    /// The app controls presentation of intercepted text inline and in Picture in Picture,
    /// even when it provides no video overlay.
    /// Enable before loading to avoid briefly displaying native text.
    /// Disabling clears the current subtitle presentation without finishing its streams.
    public func setTextSubtitleInterceptionEnabled(_ enabled: Bool) {
        guard enabled != isTextSubtitleInterceptionEnabled else { return }

        isTextSubtitleInterceptionEnabled = enabled
        textSubtitleSnapshots.clear()
        if !enabled {
            refreshVideoFeatureRequests(checkSubtitles: true)
        }
        engine?.setTextSubtitleInterceptionEnabled(enabled)
    }

    /// Creates a stream of complete text subtitle snapshots.
    /// Creating a stream does not enable interception. Each stream immediately yields the
    /// latest snapshot, skips duplicates, and buffers only the newest pending value.
    /// Canceling iteration removes that subscription. Releasing the player finishes every stream.
    public func makeTextSubtitleStream() -> AsyncStream<TextSubtitleSnapshot> {
        textSubtitleSnapshots.subscribe()
    }

    /// Returns every nonempty text presentation for a loaded subtitle track.
    ///
    /// Works for selected or disabled SubRip, WebVTT, TTML, and `mov_text`
    /// tracks, including external files. Does not enable interception or change
    /// selection, visibility, pause state, or playback position. Returns ordered,
    /// nonoverlapping intervals containing all overlapping cue regions. The result
    /// omits gaps. Times exclude subtitle delay and speed adjustments.
    ///
    /// This scans the subtitle source asynchronously, potentially reading the
    /// whole container or downloading it again. Retain the result for repeated
    /// lookups. Requires a finite, seekable source. Unsupported tracks and read
    /// failures throw. Canceling the task, replacing the source, or stopping
    /// playback cancels an outstanding query.
    ///
    /// - Parameter track: The identifier of a text subtitle track in the current media.
    /// - Returns: Nonoverlapping presentations in source-time order.
    /// - Throws: An `MPVPlayerError` for an unavailable client, unsupported track, or read failure,
    ///   or `CancellationError` if the query is canceled.
    public func textSubtitleSnapshots(
        for track: MPVMediaTrackIdentifier
    ) async throws -> [TimedTextSubtitleSnapshot] {
        try await readTextSubtitles { try await $0.textSubtitleSnapshots(for: track) }
    }

    /// Returns all text cues containing a source timestamp (`start <= time < end`).
    ///
    /// Returns an empty snapshot in a gap. Scans the same source as
    /// ``textSubtitleSnapshots(for:)`` and builds only the requested presentation.
    /// For repeated queries, read all snapshots once and use ``TimedTextSubtitleSnapshot/contains(_:)``.
    ///
    /// - Parameters:
    ///   - track: The identifier of a text subtitle track in the current media.
    ///   - timestamp: A position in the source timeline, before subtitle delay or speed adjustments.
    /// - Throws: The same errors as ``textSubtitleSnapshots(for:)``.
    public func textSubtitleSnapshot(
        for track: MPVMediaTrackIdentifier,
        at timestamp: Duration
    ) async throws -> TextSubtitleSnapshot {
        try await readTextSubtitles { try await $0.textSubtitleSnapshot(for: track, at: timestamp) }
    }

    /// Requests features before selecting native subtitles or configuring zoom and
    /// overlays. The player reevaluates requests made before metadata arrives
    /// once it identifies the item. Requests apply only to the current item.
    ///
    /// - Note: Native Dolby Vision keeps original frames intact. Picture in Picture manages composition separately.
    /// Unavailable features never switch the renderer or reload the item.
    @discardableResult
    public func requestVideoFeatures(_ features: Set<MPVVideoFeature>) -> MPVVideoFeatureRequestResult {
        if let videoFeatureRequestResult, features.isSubset(of: requestedVideoFeatures) {
            return videoFeatureRequestResult
        }

        requestedVideoFeatures.formUnion(features)
        return resolveRequestedVideoFeatures()
    }

    /// Seeks to the next chapter when one exists.
    public func seekToNextChapter() {
        seekToAdjacentChapter(1)
    }

    /// Seeks to the previous chapter when one exists.
    public func seekToPreviousChapter() {
        seekToAdjacentChapter(-1)
    }

    /// Sets an mpv property not covered by the typed API.
    ///
    /// Settings persist before surface attachment and across native client recreation.
    /// Timeline writes such as `time-pos` apply only to the current item and supersede pending seeks.
    /// Use typed methods for normalization and immediate state updates. MPVUI rejects
    /// properties it manages for rendering or playback and reports them through ``lastError``.
    /// - Note: Renderer-specific properties have no effect on outputs that do not support them.
    public func setProperty(_ name: String, to value: String) {
        guard allowLocalPlaybackOperation("mpv properties") else {
            return
        }

        let property = MPVOptionOwnership.normalizedProperty(name)

        if ["video-zoom", "video-pan-x", "video-pan-y"].contains(property),
           let amount = Double(value),
           amount.isFinite,
           amount != 0
        {
            requestVideoFeatures([.zoomAndPan])
        } else if ["video-scale-x", "video-scale-y"].contains(property),
                  let amount = Double(value),
                  amount.isFinite,
                  amount != 1
        {
            requestVideoFeatures([.zoomAndPan])
        }

        engine?.performPropertySet(name, value: value)
    }

    /// Executes an mpv command on the configured renderer. Commands require an attached
    /// surface. ``setProperty(_:to:)`` supports deferred settings.
    /// Commands cannot override the configured video output or its surface wiring.
    /// A command sent after stop creates an idle native client without reopening
    /// the source. Another ``stop()`` releases that client.
    public func executeCommand(_ name: String, arguments: [String] = []) {
        guard allowLocalPlaybackOperation("mpv commands") else { return }

        engine?.performCommand(name, arguments: arguments) { _ in stop() }
    }

    /// Clears the last nonfatal command error.
    public func clearLastError() {
        if case .failed = state {
            return
        }

        lastError = nil
        engine?.clearLastError()
    }

    // mpv's clock stays paused during handoff. Use the original timeline,
    // including when the current HLS window starts partway through a chapter.
    func externalChapterIndex(at position: Duration) -> Int? {
        let chapters = mediaInformation.chapters
        var lower = 0
        var upper = chapters.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if chapters[middle].startTime <= position {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower > 0 ? chapters[lower - 1].id : nil
    }

    func externalPlayback(using makeSystemPlayer: () -> AVPlayer) -> MPVExternalPlaybackController {
        if let storedExternalPlayback {
            return storedExternalPlayback
        }

        let controller = MPVExternalPlaybackController(player: self, systemPlayer: makeSystemPlayer())
        storedExternalPlayback = controller

        return controller
    }

    private func handleExternalPlaybackRequest(_ playing: Bool) -> Bool {
        guard let playback = storedExternalPlayback else { return false }

        if playback.controlsPlayback {
            playback.setPlaying(playing)
            return true
        }
        let replay = state.isTerminal && playback.pendingRoutePlayback == nil
        guard playback.deferPlaybackToRoute(playing) else { return false }

        isPaused = playback.pendingRoutePlayback != true
        if replay, !isPaused {
            engine?.replayPausedForHandoff()
        }
        return true
    }

    private func seekToAdjacentChapter(_ step: Int) {
        guard isUsingExternalPlayback else {
            executeCommand("add", arguments: ["chapter", String(step)])
            return
        }

        let chapters = mediaInformation.chapters
        let time = position
        let target: MPVChapter?
        if step > 0 {
            target = chapters.first { $0.startTime > time }
        } else {
            guard let current = chapters.last(where: { $0.startTime <= time }) else { return }

            target = chapters.last { $0.startTime < current.startTime }
        }
        guard let target else { return }

        // Rounding to the nearest receiver tick can land just before a chapter.
        let scale = Double(MPVReceiverSeeks.timescale)
        seek(to: .seconds((target.startTime.seconds * scale).rounded(.up) / scale))
    }

    private func tracks(of type: MPVTrackType) -> [MPVMediaTrack] {
        // Keep SwiftUI subscribed to media changes even on a cache hit.
        let tracks = mediaInformation.tracks
        if let cached = tracksByType[type] {
            return cached
        }

        let result = tracks.filter { $0.type == type }
        tracksByType[type] = result
        return result
    }

    private func readTextSubtitles<Value: Sendable>(_ read: @Sendable (MPVSession) async throws -> Value) async throws -> Value {
        guard let engine else { throw MPVPlayerError.clientUnavailable }

        let generation = playbackGeneration
        let result = try await read(engine)

        try Task.checkCancellation()
        guard generation == playbackGeneration else { throw CancellationError() }

        return result
    }

    private func readAudioMeter<Value: Sendable>(_ read: @Sendable (MPVSession) async -> Value?) async -> Value? {
        guard state == .playing, !isUsingExternalPlayback, let engine else { return nil }

        let generation = playbackGeneration
        let value = await read(engine)
        guard generation == playbackGeneration, state == .playing, !isUsingExternalPlayback else { return nil }

        return value
    }

    private func seekAndWait(
        _ position: MPVSeekPosition,
        precision: MPVSeekPrecision,
        timeout: Duration
    ) async throws -> MPVSeekResult {
        if isUsingExternalPlayback, let storedExternalPlayback {
            let result = try await storedExternalPlayback.seekAndWait(position, precision: precision, timeout: timeout)
            playbackEvents.publish(.seekCompleted(result))
            return result
        }
        guard let engine else {
            throw MPVPlayerError.clientUnavailable
        }

        let generation = playbackGeneration
        let result: Result<MPVSeekResult, any Error>
        do {
            result = try await .success(engine.performSeek(position, precision: precision, timeout: timeout, pausesAfterEnd: false))
        } catch {
            result = .failure(error)
        }
        await engine.synchronizeUpdates()
        try Task.checkCancellation()
        guard generation == playbackGeneration else {
            throw CancellationError()
        }

        return try result.get()
    }
}

// MARK: - Rendering bridge

extension MPVPlayer {

    enum RenderTargetUpdate {

        /// Attaches a surface, or replaces the one already attached.
        case attach
        /// Completes an update started by `beginRenderColorUpdate`.
        case finishesColorUpdate
        /// Follows display brightness on an attached surface.
        case brightness
    }

    private static var pictureInPictureRequiresNativeOutput: Bool {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }

    private static var platformSupportsPictureInPicture: Bool {
        #if os(macOS) || (os(iOS) && !targetEnvironment(macCatalyst))
        true
        #else
        false
        #endif
    }

    /// Changes for every load, including consecutive loads of the same URL.
    var mediaGeneration: UInt64 {
        playbackGeneration
    }

    var isPlaybackPausedForPictureInPicture: Bool {
        switch state {
        case .idle, .stopped, .ended, .failed: true
        default: isPaused
        }
    }

    var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer {
        if let storedSampleBufferDisplayLayer {
            return storedSampleBufferDisplayLayer
        }

        let displayLayer = AVSampleBufferDisplayLayer()
        displayLayer.videoGravity = .resizeAspect
        storedSampleBufferDisplayLayer = displayLayer

        return displayLayer
    }

    var sampleBufferOSDLayer: AVSampleBufferDisplayLayer {
        if let storedSampleBufferOSDLayer {
            return storedSampleBufferOSDLayer
        }

        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.isOpaque = false
        layer.backgroundColor = nil
        storedSampleBufferOSDLayer = layer
        return layer
    }

    var hasActiveRenderSurface: Bool {
        activeRenderSurfaceToken != nil
    }

    func updateDolbyVisionStatus(_ status: MPVDolbyVisionStatus) {
        guard dolbyVisionStatus != status else { return }

        dolbyVisionStatus = status
        if !requestedVideoFeatures.isEmpty {
            _ = resolveRequestedVideoFeatures()
        }
    }

    func setDisplaySwitch(_ mode: MPVDisplayMatchingCoordinator.ModeSwitch, for token: UUID) {
        // Deferred cleanup from a retiring view must not release the current
        // surface's mode-switch pause. A final detach can still release it.
        guard activeRenderSurfaceToken == token || (activeRenderSurfaceToken == nil && mode == .idle) else { return }
        guard displaySwitch != mode else { return }

        displaySwitch = mode
        engine?.setDisplaySwitchInProgress(mode == .switching)
        if mode == .timedOut, ![.none, .fatal, .error].contains(configuration.logLevel) {
            logHandler?(.init(
                prefix: "mpvui/display",
                level: .warning,
                message: "Display mode switch timed out. Releasing the display pause."
            ))
        }
    }

    func pauseForExternalPlayback() async {
        storedPictureInPicture?.stop()
        storedPictureInPicture?.refreshPlaybackState()
        textSubtitleSnapshots.clear()
        await engine?.pauseAndWait()
    }

    func externalPlaybackOptions() async -> MPVMediaPackagingOptions {
        await engine?.externalPlaybackOptions() ?? MPVMediaPackagingOptions()
    }

    func resumeAfterExternalPlayback(at position: Duration, paused: Bool) {
        cancelAutoplayDisplayPreparation()
        playbackGeneration &+= 1
        self.position = position
        isPaused = paused
        state = paused ? .paused : .loading
        isPlaybackReady = false
        playbackEvents.reset(makePlaybackSnapshot())
        engine?.resumeAfterHandoff(at: position, paused: paused, generation: playbackGeneration)
        storedPictureInPicture?.refreshPlaybackState()
    }

    func updateExternalPlayback(position: Duration, duration: Duration, seekable: Bool, paused: Bool, state: MPVPlaybackState) {
        guard isUsingExternalPlayback else { return }

        let ready = storedExternalPlayback?.isPrepared == true && state != .ended && state.error == nil
        let chapter = externalChapterIndex(at: position)
        let reportedDuration = duration > .zero ? duration : nil
        // The receiver clock ticks even while paused. Reuse the current snapshot for
        // position-only changes, keeping lifecycle, chapter and audio events ordered.
        var snapshot = playbackEvents.snapshot
        if snapshot.state == state, snapshot.isPaused == paused, snapshot.isPlaybackReady == ready,
           snapshot.duration == duration, snapshot.isSeekable == seekable, snapshot.currentChapterIndex == chapter,
           snapshot.mediaInformation.duration == reportedDuration, snapshot.buffer == .empty
        {
            guard snapshot.position != position else { return }

            self.position = position
            snapshot.position = position
            playbackEvents.update(
                snapshot,
                after: .timing(position: position, duration: duration, isSeekable: seekable),
                features: videoFeatureCapabilities
            )
            return
        }

        self.position = position
        self.duration = duration
        if mediaInformation.duration != reportedDuration {
            mediaInformation.duration = reportedDuration
        }
        isSeekable = seekable
        isPaused = paused
        self.state = state
        currentChapterIndex = chapter
        bufferStatus = .empty
        isPlaybackReady = ready
        playbackEvents.update(makePlaybackSnapshot(), features: videoFeatureCapabilities)
    }

    func attachSampleBufferOutput() {
        guard videoOutput == .sampleBuffer, !hasAttachedSampleBufferOutput else { return }

        if sampleBufferRenderTarget == nil {
            updateSampleBufferOutput(displayCapabilities: .unknown, configuredDynamicRange: .automatic)
        }

        if let sampleBufferRenderTarget {
            hasAttachedSampleBufferOutput = true
            engine?.attach(to: sampleBufferRenderTarget)
        }
    }

    func updateSampleBufferOutput(
        displayCapabilities: MPVDisplayCapabilities,
        configuredDynamicRange: MPVPresentationStatus.DynamicRange,
        policyFallbackReason: MPVPresentationStatus.FallbackReason? = nil,
        colorConfiguration: MPVRenderColorConfiguration? = nil,
        drawableSize: CGSize = CGSize(width: 2, height: 2)
    ) {
        guard videoOutput == .sampleBuffer else { return }

        let displayLayer = sampleBufferDisplayLayer
        let osdLayer = sampleBufferOSDLayer

        let target = MPVRenderTarget(
            layerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(displayLayer).toOpaque())),
            layerOwner: displayLayer,
            drawableWidth: max(2, Int(min(16384, drawableSize.width))),
            drawableHeight: max(2, Int(min(16384, drawableSize.height))),
            usesExtendedDynamicRange: configuredDynamicRange == .hdr
                || configuredDynamicRange == .constrainedHDR,
            displaySupportsExtendedDynamicRange: displayCapabilities.hdrSupport == .supported,
            outputHeadroom: displayCapabilities.currentEDRHeadroom ?? 1,
            displayCapabilities: displayCapabilities,
            configuredDynamicRange: configuredDynamicRange,
            policyFallbackReason: policyFallbackReason,
            colorConfiguration: colorConfiguration?.sessionConfiguration,
            osdLayerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(osdLayer).toOpaque())),
            osdLayerOwner: osdLayer
        )

        if let previous = sampleBufferRenderTarget, previous.matches(target) {
            return
        }

        sampleBufferRenderTarget = target

        if hasAttachedSampleBufferOutput {
            engine?.attach(to: target)
        }
    }

    func setNativePictureInPictureComposition(_ enabled: Bool) {
        engine?.setNativePictureInPictureComposition(enabled)
    }

    func seekForPictureInPicture(to time: Duration) async -> Bool {
        guard let engine else { return false }

        let generation = playbackGeneration
        let reached = await engine.seekForPictureInPicture(to: time)
        await engine.synchronizeUpdates()
        return reached && generation == playbackGeneration && !Task.isCancelled
    }

    func renderedScreenshotForTesting() async -> MPVNodeValue? {
        await engine?.renderedScreenshotForTesting()
    }

    func pictureInPictureOverlayDidChange(_ surface: MPVPlatformVideoPlayer) {
        storedPictureInPicture?.overlayDidChange(on: surface)
    }

    func setPictureInPictureOverlay(_ bitmap: MPVVideoOverlayBitmap?) async -> Bool {
        await engine?.setPictureInPictureOverlay(bitmap) ?? false
    }

    func clearPictureInPictureOverlay() {
        engine?.clearPictureInPictureOverlay()
    }

    func textSubtitleInterceptionForTesting() async -> Bool? {
        await engine?.textSubtitleInterceptionForTesting()
    }

    func pictureInPictureSurfaceDidAttach(_ surface: MPVPlatformVideoPlayer) {
        activePlatformSurface = surface

        if surface.isActiveRenderingSurface, renderingPlatformSurface !== surface {
            renderingPlatformSurface = surface
            if autoplayDisplayTask != nil {
                prepareDisplayForAutoplay()
            }
        }

        storedPictureInPicture?.attach(to: surface)
    }

    func pictureInPictureSurfaceDidDetach(_ surface: MPVPlatformVideoPlayer) {
        if activePlatformSurface === surface {
            activePlatformSurface = nil
        }

        if renderingPlatformSurface === surface {
            renderingPlatformSurface = nil
        }

        storedPictureInPicture?.detach(from: surface)
    }

    func retainRenderSurfaceForPictureInPicture(token: UUID) {
        guard activeRenderSurfaceToken == token else { return }

        pictureInPictureSurfaceToken = token
    }

    func releaseRenderSurfaceFromPictureInPicture(token: UUID) {
        guard pictureInPictureSurfaceToken == token else { return }

        pictureInPictureSurfaceToken = nil
    }

    func activateRenderSurface(token: UUID) {
        guard pictureInPictureSurfaceToken == nil || pictureInPictureSurfaceToken == token,
              activeRenderSurfaceToken != token
        else {
            return
        }

        // Ownership can move to a surface whose geometry is not attachable yet.
        // Retire the previous native target synchronously so neither that new
        // surface nor a subsequently restored one can host-write a layer that
        // still backs a live swapchain.
        if videoOutput == .metal {
            engine?.detachCurrentRenderTargetSynchronously()
        }

        activeRenderSurfaceToken = token
    }

    func isRenderSurfaceActive(token: UUID) -> Bool {
        activeRenderSurfaceToken == token
    }

    /// Fences frame presentation while the owner changes its layer color
    /// contract. Always finish through `attachRenderTarget` below.
    func beginRenderColorUpdate(token: UUID, layerAddress: Int64) -> Bool {
        guard activeRenderSurfaceToken == token else { return false }

        return engine?.beginColorUpdate(forLayerAddress: layerAddress) ?? false
    }

    func attachRenderTarget(
        token: UUID,
        layerAddress: Int64,
        layerOwner: AnyObject,
        drawableWidth: Int,
        drawableHeight: Int,
        usesExtendedDynamicRange: Bool,
        displaySupportsExtendedDynamicRange: Bool,
        outputHeadroom: Double,
        displayCapabilities: MPVDisplayCapabilities? = nil,
        configuredDynamicRange: MPVPresentationStatus.DynamicRange? = nil,
        policyFallbackReason: MPVPresentationStatus.FallbackReason? = nil,
        colorConfiguration: MPVRenderColorConfiguration? = nil,
        update: RenderTargetUpdate = .attach
    ) {
        guard activeRenderSurfaceToken == token else { return }

        let target = MPVRenderTarget(
            layerAddress: layerAddress,
            layerOwner: layerOwner,
            drawableWidth: drawableWidth,
            drawableHeight: drawableHeight,
            usesExtendedDynamicRange: usesExtendedDynamicRange,
            displaySupportsExtendedDynamicRange: displaySupportsExtendedDynamicRange,
            outputHeadroom: outputHeadroom,
            displayCapabilities: displayCapabilities,
            configuredDynamicRange: configuredDynamicRange,
            policyFallbackReason: policyFallbackReason,
            colorConfiguration: colorConfiguration?.sessionConfiguration
        )

        switch update {
        case .attach: engine?.attach(to: target)
        case .finishesColorUpdate: engine?.finishColorUpdate(target: target)
        case .brightness: engine?.updateBrightness(target: target)
        }
    }

    func renderOutputSize() async -> MPVRenderOutputSize? {
        await engine?.renderOutputSize()
    }

    func resizeRenderTargetAndWait(
        token: UUID,
        layerAddress: Int64,
        drawableWidth: Int,
        drawableHeight: Int,
        force: Bool = false,
        live: Bool = false
    ) async -> Bool {
        guard activeRenderSurfaceToken == token else { return false }

        return await engine?.resizeRenderTargetAndWait(
            width: drawableWidth,
            height: drawableHeight,
            forLayerAddress: layerAddress,
            force: force,
            live: live
        ) ?? false
    }

    func lifecycleDiagnostics() async -> MPVEngineLifecycleDiagnostics {
        await engine?.lifecycleSnapshot() ?? .init()
    }

    func emitRenderSurfaceDiagnostic(_ message: @autoclosure () -> String) {
        guard logHandler != nil else { return }

        switch configuration.logLevel {
        case .verbose, .debug, .trace:
            logHandler?(
                MPVLogMessage(
                    prefix: "mpvui/render-surface",
                    level: .debug,
                    message: message()
                )
            )

        case .none, .fatal, .error, .warning, .info, .status:
            break
        }
    }

    func detachRenderTarget(token: UUID, layerAddress: Int64?) {
        let wasActive = activeRenderSurfaceToken == token

        if wasActive {
            activeRenderSurfaceToken = nil
        }

        if wasActive, videoOutput == .sampleBuffer, hasAttachedSampleBufferOutput {
            hasAttachedSampleBufferOutput = false

            if let target = sampleBufferRenderTarget {
                engine?.detach(fromLayerAddress: target.layerAddress)
            }
            sampleBufferRenderTarget = nil
        }

        if let layerAddress, videoOutput == .metal {
            // The engine validates the address against its current target.
            // Detaching an inactive surface is still necessary when a newer,
            // zero-sized surface claimed ownership but never attached.
            // Join the renderer before retiring its surface. A queued detach
            // can otherwise outlive its owner and race graphics-library cleanup.
            // Native output never synchronously waits on the main actor.
            engine?.detachSynchronously(fromLayerAddress: layerAddress)
        }
    }

    func detachRenderTargetSynchronously(token: UUID, layerAddress: Int64) {
        guard activeRenderSurfaceToken == token else { return }

        engine?.detachSynchronously(fromLayerAddress: layerAddress)
    }

    private func publishExternalAudio() {
        // Local engine emissions are suppressed during handoff. Preserve each
        // operation even when multiple controls change between receiver samples.
        guard isUsingExternalPlayback else { return }

        var snapshot = playbackEvents.snapshot
        snapshot.apply(.audio(volume: volume, isMuted: isMuted, playbackRate: playbackRate))
        playbackEvents.update(snapshot, features: videoFeatureCapabilities)
    }

    private func refreshVideoFeatureRequests(checkSubtitles: Bool, videoChanged: Bool = false) {
        if checkSubtitles, !requestedVideoFeatures.contains(.inlineSubtitles), mediaInformation.tracks.contains(where: {
            $0.type == .subtitle && $0.isSelected && subtitleUsesNativeComposition(codec: $0.codec)
        }) {
            requestVideoFeatures([.inlineSubtitles])
        } else if videoChanged, !requestedVideoFeatures.isEmpty {
            _ = resolveRequestedVideoFeatures()
        }
    }

    private func cancelAutoplayDisplayPreparation() {
        autoplayDisplayTask?.cancel()
        autoplayDisplayTask = nil
        autoplayDisplayDeadline = nil
    }

    private func prepareDisplayForAutoplay() {
        // Reattaching a surface transfers the remaining budget for the same load.
        let deadline = autoplayDisplayDeadline ?? .now + .seconds(8)
        cancelAutoplayDisplayPreparation()
        let generation = playbackGeneration
        guard let coordinator = renderingPlatformSurface?.displayMatchingForPreparation() else {
            engine?.finishDisplayPreparation(generation: generation)
            return
        }

        autoplayDisplayDeadline = deadline
        autoplayDisplayTask = Task { [weak self] in
            _ = await coordinator.prepare(timeout: .seconds(8), forAutoplay: true, autoplayDeadline: deadline)
            guard !Task.isCancelled, let self, generation == playbackGeneration else { return }

            autoplayDisplayTask = nil
            autoplayDisplayDeadline = nil
            engine?.finishDisplayPreparation(generation: generation)
        }
    }

    private func subtitleUsesNativeComposition(codec: String?) -> Bool {
        !isTextSubtitleInterceptionEnabled || MPVSubtitleCapabilities(codec: codec).requiresNativeComposition
    }

    private func resolveRequestedVideoFeatures() -> MPVVideoFeatureRequestResult {
        let result = videoFeatureCapabilities.requestResult(for: requestedVideoFeatures)
        videoFeatureRequestResult = result
        return result
    }

    private func allowLocalPlaybackOperation(_ name: String) -> Bool {
        guard isUsingExternalPlayback else { return true }

        lastError = .externalPlaybackFailed("\(name) can be changed after returning to local playback.")
        return false
    }
}

// MARK: - Engine updates

extension MPVPlayer {

    /// Apply one generation-tagged engine update on the main actor.
    func apply(_ emission: MPVEngineEmission) {
        guard emission.generation == nil || emission.generation == playbackGeneration else {
            return
        }

        let update = emission.update

        // A log handler can synchronously replace or stop this item.
        if case let .log(log) = update {
            logHandler?(log)
            return
        }

        if case let .audioEqualizer(curve, status) = update {
            if audioEqualizer == curve {
                localEqualizerStatus = status
            }
            return
        }

        // A shader selection belongs to the player and can arrive after the current item or route changes.
        if case let .videoShaders(shaders) = update {
            videoShaders = shaders
            return
        }

        guard !isUsingExternalPlayback else { return }

        // A global error can outlive the load that produced it. Only the error belongs to the new item.
        if emission.generation == nil, emission.snapshot.generation != playbackGeneration {
            var snapshot = playbackEvents.snapshot
            snapshot.apply(update)
            apply(update, snapshot: snapshot)
        } else if let playing = storedExternalPlayback?.pendingRoutePlayback {
            // The local decoder is paused for discovery regardless of the user's transport intent.
            var snapshot = emission.snapshot
            snapshot.isPaused = !playing
            apply(update, snapshot: snapshot)
        } else {
            apply(update, snapshot: emission.snapshot)
        }
    }

    private func apply(_ update: MPVEngineUpdate, snapshot: MPVSessionSnapshot) {
        var refreshPictureInPicture = false
        isPlaybackReady = snapshot.isPlaybackReady

        switch update {
        case .paused:
            refreshPictureInPicture = isPaused != snapshot.isPaused
            isPaused = snapshot.isPaused

        case let .state(newState):
            refreshPictureInPicture = state != newState
            state = newState
            if snapshot.audioEqualizer == audioEqualizer {
                localEqualizerStatus = snapshot.audioEqualizerStatus
            }
            hasPlaybackFrame = snapshot.hasPlaybackFrame
            currentChapterIndex = snapshot.currentChapterIndex

            if let error = newState.error {
                lastError = error
            }

        case let .timing(newPosition, newDuration, seekable):
            position = newPosition
            if duration != newDuration || isSeekable != seekable {
                refreshPictureInPicture = true
                duration = newDuration
                isSeekable = seekable
            }

            let reportedDuration = snapshot.mediaInformation.duration

            if mediaInformation.duration != reportedDuration {
                mediaInformation.duration = reportedDuration
            }

        case let .frameRate(rate):
            if mediaInformation.framesPerSecond != rate {
                mediaInformation.framesPerSecond = rate
            }

        case let .chapter(index):
            currentChapterIndex = index

        case let .videoFrame(available):
            refreshPictureInPicture = hasPlaybackFrame != available
            hasPlaybackFrame = available

        case .prepareDisplayForAutoplay:
            prepareDisplayForAutoplay()

        case .playbackReady, .seekCompleted, .externalTrackLoaded, .audioEqualizer, .videoShaders, .log:
            break

        case let .buffer(status):
            bufferStatus = status

        case let .media(information):
            refreshPictureInPicture = mediaInformation != information
            if refreshPictureInPicture {
                let videoChanged = (mediaInformation.videoCodec == nil) != (information.videoCodec == nil)
                let tracksChanged = mediaInformation.tracks != information.tracks
                mediaInformation = information
                refreshVideoFeatureRequests(checkSubtitles: tracksChanged, videoChanged: videoChanged)
            }
            duration = snapshot.duration

        case let .diagnostics(diagnostics):
            playbackDiagnostics = diagnostics

        case let .color(status):
            renderColorStatus = status

        case let .dolbyVision(status):
            updateDolbyVisionStatus(status)

        case let .audio(newVolume, muted, rate):
            refreshPictureInPicture = playbackRate != rate
            volume = newVolume
            isMuted = muted
            playbackRate = rate

        case let .textSubtitles(snapshot):
            guard isTextSubtitleInterceptionEnabled else {
                return
            }

            textSubtitleSnapshots.publish(snapshot)

        case let .error(error, fatal):
            lastError = error

            if fatal {
                state = snapshot.state
                hasPlaybackFrame = snapshot.hasPlaybackFrame
                currentChapterIndex = snapshot.currentChapterIndex
                refreshPictureInPicture = true
            }
        }

        if refreshPictureInPicture {
            storedPictureInPicture?.refreshPlaybackState()
        }

        playbackEvents.update(snapshot, after: update, features: videoFeatureCapabilities)
        switch update {
        case .playbackReady(true), .media:
            storedExternalPlayback?.prepareSelectedRouteIfReady()
        case let .seekCompleted(result):
            playbackEvents.publish(.seekCompleted(result))
        case let .externalTrackLoaded(result):
            playbackEvents.publish(.externalTrackLoaded(result))
        case let .error(error, fatal):
            playbackEvents.publish(.error(error, fatal: fatal))
        default:
            break
        }
    }

    private func makePlaybackSnapshot() -> MPVSessionSnapshot {
        var snapshot = MPVSessionSnapshot()
        snapshot.generation = playbackGeneration
        snapshot.state = state
        snapshot.position = position
        snapshot.duration = duration
        snapshot.isSeekable = isSeekable
        snapshot.isPaused = isPaused
        snapshot.isPlaybackReady = isPlaybackReady
        snapshot.hasPlaybackFrame = hasPlaybackFrame
        snapshot.currentChapterIndex = currentChapterIndex
        snapshot.volume = volume
        snapshot.isMuted = isMuted
        snapshot.playbackRate = playbackRate
        snapshot.mediaInformation = mediaInformation
        snapshot.buffer = bufferStatus
        snapshot.diagnostics = playbackDiagnostics
        snapshot.audioEqualizer = audioEqualizer
        snapshot.audioEqualizerStatus = audioEqualizerStatus
        snapshot.videoShaders = videoShaders
        snapshot.isDiagnosticsEnabled = isDiagnosticsEnabled
        snapshot.color = renderColorStatus
        snapshot.dolbyVision = dolbyVisionStatus
        snapshot.interceptsTextSubtitles = isTextSubtitleInterceptionEnabled
        snapshot.error = lastError
        return snapshot
    }
}
