import Foundation
import Observation

/// Audio-only playback with one prepared successor and optional equal-power crossfades.
/// Supply one URL or app-provided source per track. The outgoing item owns the
/// timeline until it ends. The incoming item then continues from its current position.
/// Both sessions decode to PCM. Looping repeats the entire queue.
///
/// Unknown durations, a zero crossfade, or a successor that is still loading at
/// the end of the track result in a direct handoff. For gapless album playback,
/// load a native playlist in one session with ``MPVAudioConfiguration/gaplessPlayback``.
@MainActor
@Observable
public final class MPVAudioQueue {

    /// A session belongs to one queue position, even when several items use the same URL.
    @MainActor
    final class Item {

        let index: Int
        let session: MPVSession
        var snapshot: MPVSessionSnapshot
        private var playing: Bool
        private var volume: Double?

        init(index: Int, session: MPVSession, snapshot: MPVSessionSnapshot) {
            self.index = index
            self.session = session
            self.snapshot = snapshot
            playing = !snapshot.isPaused
        }

        func setPlaying(_ value: Bool) {
            guard playing != value else { return }

            playing = value
            if value {
                session.play()
            } else {
                session.pause()
            }
        }

        func setVolume(_ value: Double) {
            guard volume != value else { return }

            volume = value
            session.setVolume(value)
        }
    }

    /// Sources in playback order, including any previously played items.
    public private(set) var items: [MPVMediaSource] = []
    /// Position in ``items``, retained on stop for replay.
    public private(set) var currentIndex: Int?
    /// The requested overlap in media time. A short item contributes at most half its duration.
    public let crossfadeDuration: Duration
    /// Fraction of the active transition, or nil when only one item is playing.
    public private(set) var crossfadeProgress: Double?
    /// Whether the next item has decoded and is ready to play.
    public private(set) var isNextItemReady = false
    /// A failure preparing the successor. The current item continues at full volume.
    public private(set) var nextItemError: MPVPlayerError?
    /// The queue's pause intent, including while a source is opening or buffering.
    public private(set) var isPaused = true
    /// Master volume in mpv's 0...100 range, independent of the crossfade.
    public private(set) var volume: Double
    /// Whether both outputs are muted.
    public private(set) var isMuted = false
    /// Playback rate applied to both sessions.
    public private(set) var playbackRate: Double
    /// Equalizer settings shared by current and future items.
    public private(set) var audioEqualizer: MPVAudioEqualizer

    @ObservationIgnored
    private(set) var current: Item?
    @ObservationIgnored
    private(set) var next: Item?
    @ObservationIgnored
    private var generation: UInt64 = 0
    @ObservationIgnored
    private var fade: MPVAudioCrossfade?
    @ObservationIgnored
    private var seekID: UUID?

    private var playback = MPVSessionSnapshot()
    private let settings: MPVSessionConfiguration
    private let platform: MPVPlatformServices
    private let repeatsQueue: Bool

    /// Playback state and metadata for the current item, with the queue's master controls.
    public var snapshot: MPVSessionSnapshot {
        var value = playback
        value.volume = volume
        value.isPaused = isPaused
        value.isMuted = isMuted
        value.playbackRate = playbackRate
        value.audioEqualizer = audioEqualizer
        return value
    }

    /// The item that will play on natural completion, including a loop back to the beginning.
    public var nextIndex: Int? {
        guard let currentIndex else { return nil }

        if currentIndex + 1 < items.count {
            return currentIndex + 1
        }
        return repeatsQueue ? 0 : nil
    }

    package init(settings: MPVSessionConfiguration, platform: MPVPlatformServices, crossfadeDuration: Duration) {
        self.crossfadeDuration = crossfadeDuration.clampPositiveOrZero
        self.platform = platform
        repeatsQueue = settings.isLoopingEnabled
        volume = settings.volume
        playbackRate = settings.playbackRate
        audioEqualizer = settings.audio.equalizer

        // Each session has its own output. Force decoded PCM and wait for its
        // buffered tail before EOF. Looping belongs to the queue, not each file.
        var options = settings.additionalOptions
        options["vid"] = "no"
        options["audio-spdif"] = ""
        options["gapless-audio"] = "no"
        options["loop-file"] = "no"
        options["keep-open"] = "no"
        self.settings = MPVSessionConfiguration(
            additionalOptions: options,
            audio: settings.audio,
            automaticallyPlays: settings.automaticallyPlays,
            cache: settings.cache,
            initialBufferDuration: settings.initialBufferDuration,
            logLevel: settings.logLevel,
            networkCacheDuration: settings.networkCacheDuration,
            playbackRate: settings.playbackRate,
            rebufferDuration: settings.rebufferDuration,
            startTime: settings.startTime,
            videoOutput: settings.videoOutput,
            volume: settings.volume
        )
    }

    /// Replaces the entire queue. The first source uses the configured start time unless prepared separately.
    public func load(_ sources: [MPVMediaSource], playAutomatically: Bool? = nil) {
        items = sources
        guard !sources.isEmpty else {
            retireItems()
            currentIndex = nil
            isPaused = true
            playback = MPVSessionSnapshot()
            return
        }

        isPaused = !(playAutomatically ?? settings.automaticallyPlays)
        select(0, usePrepared: false)
    }

    /// Replaces the queue with the supplied audio URLs in order.
    public func load(_ urls: [URL], playAutomatically: Bool? = nil) {
        load(urls.map(MPVMediaSource.init(url:)), playAutomatically: playAutomatically)
    }

    /// Appends a source, starting the queue if it was empty.
    public func enqueue(_ source: MPVMediaSource) {
        guard !items.isEmpty else {
            load([source])
            return
        }

        items.append(source)
        if let next, next.index != nextIndex {
            retireNext()
        }
        updateTransition()
    }

    /// Appends a local file or network URL.
    public func enqueue(_ url: URL) {
        enqueue(.init(url: url))
    }

    /// Resumes playback, or reopens a stopped item. A completed queue starts over.
    public func play() {
        guard let currentIndex else { return }

        isPaused = false
        if current == nil || playback.state.isTerminal {
            select(playback.state == .ended ? nextIndex ?? 0 : currentIndex)
        } else {
            current?.setPlaying(true)
            updateTransition()
        }
    }

    /// Pauses the current item and any overlap at their existing positions.
    public func pause() {
        isPaused = true
        current?.setPlaying(false)
        next?.setPlaying(false)
    }

    /// Stops both sessions and keeps the current index for replay.
    public func stop() {
        retireItems()
        isPaused = true
        playback.apply(.state(.stopped))
    }

    /// Advances immediately, preserving pause intent and any audio already played during the overlap.
    public func skipToNext() {
        if let nextIndex {
            select(nextIndex)
        }
    }

    /// Opens the preceding source. At the beginning this restarts the first item.
    public func skipToPrevious() {
        if let currentIndex {
            select(max(0, currentIndex - 1), usePrepared: false)
        }
    }

    /// Cancels an overlap and seeks within the outgoing item. Returns after playback has settled.
    @discardableResult
    public func seek(to position: Duration) async throws -> MPVSeekResult {
        guard let current else { throw MPVPlayerError.seekUnavailable }

        let id = UUID()
        seekID = id
        if crossfadeProgress != nil {
            retireNext()
        }
        defer {
            if seekID == id {
                seekID = nil
                updateCurrent()
            }
        }
        let result = try await current.session.seekAndWait(to: position)
        await current.session.synchronizeUpdates()
        guard seekID == id else { throw CancellationError() }

        return result
    }

    /// Sets the master volume without altering transition progress.
    public func setVolume(_ value: Double) {
        guard !value.isNaN else { return }

        volume = MPVSessionConfiguration.normalizedVolume(value)
        applyVolumes()
    }

    /// Mutes or unmutes all audio, including the prepared successor.
    public func setMuted(_ value: Bool) {
        isMuted = value
        current?.session.setMuted(value)
        next?.session.setMuted(value)
    }

    /// Changes speed for both items without changing the duration in media time.
    public func setPlaybackRate(_ value: Double) {
        guard value.isFinite, value > 0 else { return }

        playbackRate = MPVSessionConfiguration.normalizedPlaybackRate(value)
        current?.session.setPlaybackRate(playbackRate)
        next?.session.setPlaybackRate(playbackRate)
    }

    /// Applies the same equalizer to both sides of a transition and subsequent loads.
    public func setAudioEqualizer(_ value: MPVAudioEqualizer) {
        audioEqualizer = value
        current?.session.setAudioEqualizer(value)
        next?.session.setAudioEqualizer(value)
    }

    private func open(_ index: Int, prepared: Bool) -> Item {
        generation &+= 1
        let source = items[index]
        let start = source.startTime ?? (index == 0 ? settings.startTime : nil) ?? .zero
        let play = !prepared && !isPaused
        let session = MPVSession(settings: settings, platform: platform) { [weak self] emission in
            self?.receive(emission.snapshot)
        }
        let item = Item(index: index, session: session, snapshot: .loading(
            source: source.url,
            configuration: settings,
            generation: generation,
            automaticallyPlays: play,
            startTime: start
        ))
        item.setVolume(prepared ? 0 : volume)
        session.setMuted(isMuted)
        session.setPlaybackRate(playbackRate)
        session.setAudioEqualizer(audioEqualizer)
        session.load(source, playAutomatically: play, startTime: start, generation: generation)
        return item
    }

    private func select(_ index: Int, usePrepared: Bool = true) {
        let prepared = usePrepared && next?.index == index ? next : nil
        if prepared != nil {
            next = nil
        }
        retireItems()
        currentIndex = index
        let item = prepared ?? open(index, prepared: false)
        current = item
        item.setVolume(volume)
        if !item.snapshot.state.isTerminal {
            item.setPlaying(!isPaused)
        }
        updateCurrent()
    }

    private func retireNext() {
        next?.session.close()
        next = nil
        isNextItemReady = false
        nextItemError = nil
        fade = nil
        crossfadeProgress = nil
        current?.setVolume(volume)
    }

    private func retireItems() {
        seekID = nil
        current?.session.close()
        current = nil
        retireNext()
    }

    private func receive(_ value: MPVSessionSnapshot) {
        // A retired session can have updates queued on the main actor. The
        // generation also distinguishes repeated occurrences of the same URL.
        if let current, current.snapshot.generation == value.generation {
            current.snapshot = value
            updateCurrent()
        } else if let next, next.snapshot.generation == value.generation {
            next.snapshot = value
            if isNextItemReady != value.isPlaybackReady {
                isNextItemReady = value.isPlaybackReady
            }
            if nextItemError != value.state.error {
                nextItemError = value.state.error
            }
            updateTransition()
        }
    }

    private func updateCurrent() {
        guard let current else { return }

        if current.snapshot.state.isTerminal {
            guard seekID == nil else { return }

            if current.snapshot.state == .ended, let nextIndex {
                select(nextIndex)
                return
            }
            isPaused = true
            retireNext()
        }
        playback = current.snapshot
        updateTransition()
    }

    private func updateTransition() {
        if let next, next.snapshot.state.isTerminal {
            if crossfadeProgress != nil {
                fade = nil
                crossfadeProgress = nil
                applyVolumes()
            }
            return
        }
        guard let current, let nextIndex, seekID == nil, !isPaused else { return }

        let outgoing = current.snapshot
        guard outgoing.state == .playing else {
            next?.setPlaying(false)
            return
        }
        guard let next else {
            // Avoid holding a network connection and a decoder for the whole track.
            let lead = max(5, settings.initialBufferDuration.seconds) * playbackRate
            let remaining = outgoing.duration - outgoing.position
            guard outgoing.duration > .zero, remaining.seconds <= crossfadeDuration.seconds + lead else { return }

            self.next = open(nextIndex, prepared: true)
            return
        }

        let incoming = next.snapshot
        if crossfadeProgress == nil {
            guard incoming.isPlaybackReady, incoming.state == .paused,
                  MPVAudioCrossfade.canStart(requested: crossfadeDuration, outgoing: outgoing, incoming: incoming)
            else { return }

            crossfadeProgress = 0
        }
        next.setPlaying(true)
        // Let a stalled output start its clock without repeatedly pausing it.
        // Until it advances, keep the current item at full volume.
        if incoming.state == .buffering {
            fade = nil
            if crossfadeProgress != 0 {
                crossfadeProgress = 0
                applyVolumes()
            }
            return
        }
        guard incoming.state == .playing else { return }

        if fade == nil {
            fade = MPVAudioCrossfade(outgoing: outgoing)
        }
        guard let fade else { return }

        let progress = fade.progress(at: outgoing.position)
        guard crossfadeProgress != progress else { return }

        crossfadeProgress = progress
        applyVolumes()
    }

    private func applyVolumes() {
        let gains = MPVAudioCrossfade.volumes(master: volume, progress: crossfadeProgress ?? 0)
        current?.setVolume(gains.outgoing)
        next?.setVolume(gains.incoming)
    }
}

package struct MPVAudioCrossfade {

    package let length: Duration
    private let start: Duration

    package init?(outgoing: MPVSessionSnapshot) {
        guard outgoing.duration > outgoing.position else { return nil }

        // A late preload starts at unity on the outgoing item and shortens the ramp.
        start = outgoing.position
        length = outgoing.duration - outgoing.position
    }

    package static func canStart(requested: Duration, outgoing: MPVSessionSnapshot, incoming: MPVSessionSnapshot) -> Bool {
        let remaining = outgoing.duration - outgoing.position
        let limit = min(requested, outgoing.duration / 2, (incoming.duration - incoming.position) / 2)
        return remaining > .zero && remaining <= limit
    }

    package static func volumes(master: Double, progress: Double) -> (outgoing: Double, incoming: Double) {
        guard progress > 0 else { return (master, 0) }
        guard progress < 1 else { return (0, master) }

        // mpv cubes its volume control before applying gain. Undo that curve
        // so the two linear amplitudes follow an equal-power sine/cosine pair.
        let angle = progress * .pi / 2
        return (master * cbrt(cos(angle)), master * cbrt(sin(angle)))
    }

    package func progress(at position: Duration) -> Double {
        clamped((position - start) / length, to: 0 ... 1)
    }
}
