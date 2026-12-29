import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVAudioQueueTests {

    @Test
    func `native gapless playback with prefetch preserves every decoded stereo frame`() async throws {
        let audio = MPVAudioConfiguration(gaplessPlayback: .enabled, prefetchesNextPlaylistEntry: true, replayGain: .album)
        let album = try await render("audio-flac-gapless.m3u", audio: audio)
        let first = try await render("audio-flac-gapless-01.flac")
        let second = try await render("audio-flac-gapless-02.flac")
        #expect(album.count == 60000 * 2 * MemoryLayout<Float>.stride)
        #expect(album == first + second)
    }

    @Test
    func `mpv renders the expected power at both sides of the crossfade`() async throws {
        func power(at volume: Double) async throws -> Double {
            let bytes = try await render("audio-pcm-float-44100.wav", volume: volume)
            try #require(bytes.count == 44100 * 4 * 2 * MemoryLayout<Float>.stride)
            return bytes.withUnsafeBytes { buffer in
                buffer.bindMemory(to: Float.self).reduce(0.0) { $0 + Double($1) * Double($1) }
            }
        }
        let full = try await power(at: 80)
        let pair = MPVAudioCrossfade.volumes(master: 80, progress: 0.25)
        let outgoing = try await power(at: pair.outgoing)
        let incoming = try await power(at: pair.incoming)
        #expect(full > 0 && outgoing < full && outgoing > incoming && incoming > 0)
        #expect(abs((outgoing + incoming) / full - 1) < 0.0001)
    }

    @Test
    func `adjacent tracks run together at complementary gains and the incoming clock continues`() async throws {
        let queue = makeQueue()
        defer { queue.stop() }
        let first = try TestPaths.testMedia("audio-flac.flac")
        let second = try TestPaths.testMedia("audio-airplay-probe.wav")
        queue.load([first], playAutomatically: false)
        queue.enqueue(second)
        try await eventually("first item is ready and paused") {
            if let error = queue.snapshot.error {
                throw error
            }
            return queue.snapshot.isPlaybackReady && queue.snapshot.isPaused
        }
        #expect(queue.next == nil)
        #expect(queue.nextIndex == 1)
        try await queue.seek(to: queue.snapshot.duration - .seconds(1.6))
        queue.play()
        try await eventually("the next decoder is paused before overlap") {
            queue.isNextItemReady && queue.next?.snapshot.state == .paused && queue.crossfadeProgress == nil
        }
        let firstSession = try #require(queue.current?.session)
        let secondSession = try #require(queue.next?.session)
        #expect(secondSession.snapshot.volume == 0)
        try await eventually("both clocks are advancing around the midpoint") {
            guard let progress = queue.crossfadeProgress else { return false }

            return (0.35 ... 0.7).contains(progress) && secondSession.snapshot.position > .milliseconds(180)
        }

        queue.pause()
        try await eventually("both items pause") {
            firstSession.snapshot.isPaused && secondSession.snapshot.isPaused
        }
        #expect(queue.currentIndex == 0)
        #expect(queue.snapshot.mediaInformation.sourceURL == first)
        #expect(queue.snapshot.volume == 80)
        let progress = try #require(queue.crossfadeProgress)
        let firstLevel = firstSession.snapshot.volume
        let secondLevel = secondSession.snapshot.volume
        #expect(firstLevel > 0 && firstLevel < 80 && secondLevel > 0 && secondLevel < 80)
        #expect(abs(pow(firstLevel / 80, 6) + pow(secondLevel / 80, 6) - 1) < 0.001)

        queue.setVolume(40)
        queue.setPlaybackRate(1.25)
        queue.setMuted(true)
        try await eventually("both outputs reflect volume and mute changes without jumping") {
            firstSession.snapshot.isMuted && secondSession.snapshot.isMuted
                && abs(firstSession.snapshot.volume - firstLevel / 2) < 0.001
                && abs(secondSession.snapshot.volume - secondLevel / 2) < 0.001
        }
        #expect(queue.crossfadeProgress == progress)
        #expect(firstSession.snapshot.playbackRate == 1.25 && secondSession.snapshot.playbackRate == 1.25)
        let pausedAt = secondSession.snapshot.position
        queue.play()

        try await eventually("the prepared session owns the timeline at full volume") {
            queue.currentIndex == 1 && queue.snapshot.state == .playing && secondSession.snapshot.volume == 40
        }
        #expect(queue.snapshot.position >= pausedAt)
        #expect(queue.snapshot.mediaInformation.sourceURL == second)
        #expect(queue.current?.session === secondSession)
        #expect(firstSession.snapshot.isClosed)
        #expect(queue.crossfadeProgress == nil && queue.next == nil)
        #expect(queue.snapshot.isMuted && queue.snapshot.playbackRate == 1.25)
    }

    @Test
    func `seeking during an overlap discards the consumed head and resets the outgoing gain`() async throws {
        let queue = makeQueue()
        defer { queue.stop() }
        let song = try TestPaths.testMedia("audio-airplay-probe.wav")
        queue.load([song, song])
        try await eventually("the queue loads") { queue.snapshot.isPlaybackReady }
        try await queue.seek(to: .seconds(4.8))
        try await eventually("overlap starts") { (queue.crossfadeProgress ?? 0) > 0.2 }
        let discarded = try #require(queue.next?.session)
        queue.pause()
        try await queue.seek(to: .seconds(0.5))
        #expect(discarded.snapshot.isClosed)
        #expect(queue.currentIndex == 0 && queue.isPaused)
        #expect(queue.current?.session.snapshot.volume == 80)
        #expect(queue.crossfadeProgress == nil)
        queue.skipToNext()
        try await eventually("manual skip starts the repeated track from the beginning") {
            queue.currentIndex == 1 && queue.snapshot.isPlaybackReady && queue.snapshot.position < .milliseconds(100)
        }
        #expect(queue.isPaused)
        queue.skipToPrevious()
        #expect(queue.currentIndex == 0)
        queue.stop()
        #expect(queue.snapshot.state == .stopped && queue.next == nil && queue.current == nil)
        queue.play()
        try await eventually("replay reopens the stopped item") { queue.currentIndex == 0 && queue.snapshot.state == .playing }
    }

    @Test
    func `zero overlap plays both sources through a single terminal queue state`() async throws {
        let queue = makeQueue(0)
        defer { queue.stop() }
        let first = try TestPaths.testMedia("audio-flac-gapless-01.flac")
        let second = try TestPaths.testMedia("audio-flac-gapless-02.flac")
        let bytes = try Data(contentsOf: second)
        let source = MPVMediaSource(data: bytes, filename: "track.flac")
        queue.enqueue(first)
        queue.enqueue(source)
        try await eventually("the successor is prepared") { queue.isNextItemReady }
        #expect(queue.next?.snapshot.isPaused == true)
        #expect(queue.crossfadeProgress == nil)
        try await eventually("the queue ends on its second item") {
            queue.currentIndex == 1 && queue.snapshot.state == .ended
        }
        #expect(queue.snapshot.mediaInformation.sourceURL == source.url)
        #expect(queue.snapshot.error == nil && queue.nextIndex == nil)
        queue.play()
        try await eventually("the queue starts again") { queue.currentIndex == 0 && queue.snapshot.state == .playing }
        queue.load([URL]())
        #expect(queue.items.isEmpty && queue.currentIndex == nil && queue.snapshot.state == .idle)
    }

    @Test
    func `a seek to the end selects the next item without resuming a paused queue`() async throws {
        let queue = makeQueue()
        defer { queue.stop() }
        let song = try TestPaths.testMedia("audio-flac.flac")
        queue.load([song, song], playAutomatically: false)
        try await eventually("the paused item loads") { queue.snapshot.isPlaybackReady }
        let result = try await queue.seek(to: queue.snapshot.duration)
        try await eventually("the new item loads at the beginning") {
            queue.currentIndex == 1 && queue.snapshot.isPlaybackReady && queue.snapshot.state == .paused
        }
        #expect(queue.snapshot.generation > result.generation)
        #expect(queue.snapshot.position == .zero && queue.isPaused)
    }

    @Test
    func `replacing an active transition closes both old sessions even for identical URLs`() async throws {
        let queue = makeQueue()
        defer { queue.stop() }
        let song = try TestPaths.testMedia("audio-flac.flac")
        queue.load([song, song])
        try await queue.seek(to: .seconds(3))
        try await eventually("the second source overlaps the first") { (queue.crossfadeProgress ?? 0) > 0.1 }
        let old = try #require(queue.current?.session)
        let successor = try #require(queue.next?.session)
        let equalizer = MPVAudioEqualizer(isEnabled: true, bands: [], preamp: -2)
        queue.setAudioEqualizer(equalizer)
        try await eventually("both decoders use the updated equalizer") {
            old.snapshot.audioEqualizerStatus == .active && successor.snapshot.audioEqualizerStatus == .active
        }
        queue.load([song], playAutomatically: false)
        try await eventually("replacement settles") { queue.snapshot.isPlaybackReady && queue.snapshot.state == .paused }
        #expect(old.snapshot.isClosed && successor.snapshot.isClosed)
        #expect(queue.currentIndex == 0 && queue.nextIndex == nil && queue.crossfadeProgress == nil)
        #expect(queue.current?.session.snapshot.volume == 80 && queue.snapshot.audioEqualizerStatus == .active)
    }

    @Test
    func `blocked preparation leaves the current track audible and is cancelled on stop`() async throws {
        let queue = makeQueue()
        let gate = GatedSubtitleStream()
        defer {
            gate.release()
            queue.stop()
        }
        let song = try TestPaths.testMedia("audio-flac.flac")
        queue.load([.init(url: song), .init(filename: "pending.flac") { gate }])
        try await eventually("the successor is opening") { gate.isWaiting }
        try await queue.seek(to: .seconds(3.3))
        try await eventually("the outgoing track continues past the transition point") {
            queue.snapshot.position > .seconds(3.5)
        }
        #expect(queue.current?.session.snapshot.volume == 80)
        #expect(!queue.isNextItemReady && queue.crossfadeProgress == nil)
        queue.stop()
        #expect(!gate.isWaiting && queue.snapshot.state == .stopped)
    }

    @Test
    func `a failed successor never fades the playing track and replacement clears stale state`() async throws {
        let queue = makeQueue()
        defer { queue.stop() }
        let song = try TestPaths.testMedia("audio-airplay-probe.wav")
        let invalid = MPVMediaSource(data: Data([1, 2, 3]), filename: "bad.flac")
        queue.load([.init(url: song), invalid])
        try await eventually("preload reports its own failure") { queue.nextItemError != nil }
        try await queue.seek(to: .seconds(5.3))
        #expect(queue.snapshot.error == nil)
        #expect(queue.crossfadeProgress == nil)
        #expect(queue.current?.session.snapshot.volume == 80)
        try await eventually("the failure becomes current only after the first item ends") {
            queue.currentIndex == 1 && queue.snapshot.state.error != nil
        }
        queue.load([song], playAutomatically: false)
        try await eventually("the new item is ready") { queue.snapshot.isPlaybackReady }
        #expect(queue.nextItemError == nil && queue.snapshot.error == nil && queue.isPaused)
    }

    private func render(_ name: String, audio: MPVAudioConfiguration = .init(), volume: Double = 100) async throws -> Data {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let raw = files.url.appendingPathComponent("output.f32")
        let player = MPVPlayer(configuration: .init(
            additionalOptions: [
                "ao": "pcm",
                "ao-pcm-file": raw.path,
                "ao-pcm-waveheader": "no",
                "audio-format": "float",
                "audio-channels": "stereo",
            ],
            audio: audio,
            volume: volume
        ))
        try player.load(TestPaths.testMedia(name))
        try await eventually("PCM capture finishes") {
            if let error = player.lastError {
                throw error
            }
            return player.state == .ended
        }
        player.stop()
        try await eventually("the PCM file closes") { await player.lifecycleDiagnostics().handlesDestroyed == 1 }
        return try Data(contentsOf: raw)
    }

    private func makeQueue(_ seconds: Double = 1) -> MPVAudioQueue {
        MPVAudioQueue(
            configuration: .init(additionalOptions: ["ao": "null", "audio-buffer": "0.05"], volume: 80),
            crossfadeDuration: .seconds(seconds)
        )
    }
}
