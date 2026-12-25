import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Synchronization
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVMediaSourcePlaybackTests {

    enum Fault: CaseIterable {

        case open
        case read
        case earlyEOF
        case overrun
        case negativeSize
    }

    private final class Audio: MPVPCMReader {

        let sampleRate = 48000
        let channelCount = 2
        let frameCount: Int64
        let fails: @Sendable () -> Bool

        init(frames: Int64 = 48000 * 60, fails: @escaping @Sendable () -> Bool = { false }) {
            frameCount = frames
            self.fails = fails
        }

        static func sample(at index: Int64) -> Float {
            Float(index % 31 - 15) / 32
        }

        func readFrames(at frame: Int64, into buffer: UnsafeMutableBufferPointer<Float>) throws -> Int {
            if fails() {
                throw ReadFailure()
            }
            for i in buffer.indices {
                buffer[i] = Self.sample(at: frame * 2 + Int64(i))
            }
            return buffer.count / channelCount
        }
    }

    private final class StereoSignal: MPVPCMReader {

        let sampleRate = 48000
        let channelCount = 2
        let frameCount: Int64 = 48000 * 8
        let samples: @Sendable (Double) -> (Float, Float)

        init(_ samples: @escaping @Sendable (Double) -> (Float, Float)) {
            self.samples = samples
        }

        func readFrames(at frame: Int64, into buffer: UnsafeMutableBufferPointer<Float>) -> Int {
            let count = buffer.count / channelCount
            for index in 0 ..< count {
                let (left, right) = samples(Double(frame + Int64(index)) / Double(sampleRate))
                buffer[index * 2] = left
                buffer[index * 2 + 1] = right
            }
            return count
        }
    }

    private struct ReadFailure: LocalizedError {

        var errorDescription: String? {
            "The sample provider is offline."
        }
    }

    private final class Provider: Sendable {

        let fails = Mutex(false)
        func open() -> Audio {
            Audio { [self] in fails.withLock { $0 } }
        }
    }

    private final class InvalidStream: MPVSeekableStream {

        let fault: Fault
        var byteCount: Int64 {
            fault == .negativeSize ? -1 : 8192
        }

        init(_ fault: Fault) {
            self.fault = fault
        }

        func read(at _: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            switch fault {
            case .earlyEOF: return 0
            case .overrun: return buffer.count + 1
            default: throw ReadFailure()
            }
        }
    }

    @Test
    func `generated audio limits read ahead and respects a runtime override on reload`() async throws {
        let engine = MPVSession(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false)) { _ in }
        defer { engine.shutdownSynchronously() }
        let source = MPVMediaSource.pcmFloat32 { Audio() }
        for generation in UInt64(1) ... 2 {
            engine.load(source, playAutomatically: false, startTime: nil, generation: generation)
            try await eventually("the generated audio is ready") {
                engine.queue.sync { engine.currentGeneration == generation && engine.hasPlaybackStarted }
            }
            engine.queue.sync {
                #expect(engine.getDouble("demuxer-readahead-secs") == (generation == 1 ? 0.1 : 2))
                if generation == 1 {
                    engine.setPropertyImmediatelyOrDefer("demuxer-readahead-secs", to: "2")
                }
            }
        }
    }

    @Test
    func `one source opens independently for two players and reopens after stop`() async throws {
        let opens = Mutex(0)
        let source = MPVMediaSource.pcmFloat32 {
            opens.withLock { $0 += 1 }
            return Audio()
        }
        let first = player()
        let second = player()
        defer { first.stop()
            second.stop()
        }
        first.load(source, startTime: .seconds(5))
        // A reported address cannot borrow another session's registration.
        second.load(source.url)
        try await eventually("only the owning session can resolve the playback address") {
            if case .failed = second.state {
                return first.isPlaybackReady
            }
            return false
        }
        #expect(first.mediaInformation.sourceURL == source.url && first.isSeekable)
        #expect(abs(first.position.seconds - 5) < 0.05 && abs(first.duration.seconds - 60) < 0.01)
        second.load(source)
        try await eventually("the same source also plays in a second session") { second.isPlaybackReady }
        let firstOpens = opens.withLock { $0 }
        #expect(firstOpens >= 2)
        let track = MPVExternalTrack(
            source: .init(data: Data("1\n00:00:00,000 --> 00:00:09,000\nSample\n".utf8), filename: "demo.srt"),
            type: .subtitle,
            clientID: "words"
        )
        _ = try await first.loadExternalTrack(track)
        first.stop()
        try await eventually("stop releases native playback") { first.state == .stopped }
        first.play()
        try await eventually("primary and external factories reopen on replay") {
            first.selectedSubtitle()?.clientID == "words" && first.state == .playing
        }
        #expect(opens.withLock { $0 } > firstOpens)
        #expect(second.isPaused && second.position < .seconds(0.1))
        let seek = try await first.seekAndWait(to: .seconds(42))
        #expect(abs(seek.position.seconds - 42) < 0.5)
        do {
            _ = try await first.externalPlayback.makePreparationPlan()
            Issue.record("An AirPlay plan accepted a session-local source")
        } catch let MPVPlayerError.externalPlaybackFailed(message) {
            #expect(message.contains("URL"))
        }
    }

    @Test
    func `libmpv decodes interleaved Float32 frames sample for sample`() async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let raw = files.url.appendingPathComponent("out.f32")
        let player = MPVPlayer(configuration: .init(additionalOptions: [
            "ao": "pcm",
            "ao-pcm-file": raw.path,
            "ao-pcm-waveheader": "no",
            "audio-format": "float",
            "audio-channels": "stereo",
        ]))
        let frames = 48000
        player.load(.pcmFloat32 { Audio(frames: Int64(frames)) }, playAutomatically: true)
        try await eventually("native audio output completes") { player.state == .ended }
        player.stop()
        try await eventually("the output file closes") { player.state == .stopped }
        let expected = (0 ..< frames * 2).map { Audio.sample(at: Int64($0)) }
        let bytes = try Data(contentsOf: raw)
        #expect(bytes == expected.withUnsafeBytes { Data($0) })
    }

    @Test
    func `audio level metering is disabled by default`() async throws {
        let player = player()
        defer { player.stop() }
        player.load(.pcmFloat32 { Audio() }, playAutomatically: true)
        try await eventually("audio advances") { player.position > .milliseconds(100) }
        #expect(await player.audioLevel() == nil)
        #expect(await player.audioBandLevels() == nil)
    }

    @Test
    func `equal RMS tones move the dominant band from bass to treble`() async throws {
        let session = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "audio-buffer": "2"],
            audio: .init(isLevelMeteringEnabled: true),
            volume: 0
        )) { _ in }
        defer { session.close() }

        // Each tone completes whole cycles in 40 ms. Mixing the channels before analysis would cancel them.
        let frequencies = [50.0, 225, 750, 2500, 9000]
        let source = MPVMediaSource.pcmFloat32 {
            StereoSignal { time in
                let frequency = frequencies[Int(time) % frequencies.count]
                let sample = Float(0.5 * sin(2 * .pi * frequency * time))
                return (sample, -sample)
            }
        }
        session.load(source, playAutomatically: true, startTime: nil, generation: 1)
        for (band, frequency) in frequencies.enumerated() {
            try await eventually("\(frequency) Hz dominates band \(band) at the playback clock") {
                guard session.snapshot.position > .seconds(Double(band) + 0.1),
                      let rms = await session.audioLevel(), abs(rms - 0.5 / sqrt(2)) < 0.001,
                      let levels = await session.audioBandLevels(), levels.count == frequencies.count
                else { return false }

                return levels.indices.allSatisfy { index in
                    let ratio = levels[index] / rms
                    return index == band ? (0.85 ... 1.01).contains(ratio) : (0 ... 0.4).contains(ratio)
                }
            }
        }
    }

    @Test(arguments: ["float", "s16p"])
    func `audio level follows the playing PCM across silence pause and seek`(format: String) async throws {
        // The whole one-second pulse fits in the output queue before playback starts.
        let player = MPVPlayer(configuration: .init(
            additionalOptions: ["ao": "null", "audio-buffer": "2", "audio-format": format],
            audio: .init(isLevelMeteringEnabled: true),
            volume: 25
        ))
        defer { player.stop() }
        let rms: Double = sqrt((0.25 * 0.25 + 0.5 * 0.5) / 2)

        func measuresPulse() async -> Bool {
            guard player.position > .milliseconds(100), let level = await player.audioLevel(),
                  let bass = await player.audioBandLevels()?.first else { return false }

            return abs(level - rms) < 0.001 && abs(bass - rms) < 0.001
        }

        player.load(.pcmFloat32 { StereoSignal { $0 < 1 ? (0.25, -0.5) : (0, 0) } })
        try await eventually("both channels contribute to the level before volume adjustment", measuresPulse)
        try await eventually("silence produces a measured zero") {
            guard player.position > .seconds(1.1), let bands = await player.audioBandLevels() else { return false }

            return await player.audioLevel() == 0 && bands.allSatisfy { $0 < 0.0001 }
        }
        player.pause()
        try await eventually("audio pauses") { player.state == .paused }
        #expect(await player.audioLevel() == nil)
        #expect(await player.audioBandLevels() == nil)
        _ = try await player.seekAndWait(to: .zero)
        #expect(await player.audioLevel() == nil)
        #expect(await player.audioBandLevels() == nil)
        player.play()
        try await eventually("the pulse returns after seeking back", measuresPulse)
    }

    @Test
    func `replay retains its provider through an error and replacement releases it`() async throws {
        let player = player()
        defer { player.stop() }
        weak var provider: Provider?
        do {
            let owner = Provider()
            provider = owner
            player.load(.pcmFloat32(open: owner.open))
        }
        try await eventually("the retained provider starts playback") { player.isPlaybackReady }
        provider?.fails.withLock { $0 = true }
        player.seek(to: .seconds(51))
        try await eventually("a primary read-ahead failure reaches the paused player") {
            guard case let .playbackFailed(_, message) = player.lastError else { return false }

            return message == ReadFailure().errorDescription
        }
        provider?.fails.withLock { $0 = false }
        player.play()
        try await eventually("the primary factory reopens after failure") { player.state == .playing }
        player.stop()
        #expect(provider != nil)
        player.load(.pcmFloat32 { Audio() })
        try await eventually("replacing the item releases the previous factory and reader") {
            player.isPlaybackReady && provider == nil
        }
    }

    @Test(arguments: Fault.allCases)
    func `reader and contract failures reach the primary player`(fault: Fault) async throws {
        let player = player()
        defer { player.stop() }
        player.load(MPVMediaSource(filename: "broken.wav") {
            if fault == .open {
                throw ReadFailure()
            }
            return InvalidStream(fault)
        })
        try await eventually("an invalid primary source fails") {
            if case .failed = player.state {
                return true
            }
            return false
        }
        guard case let .loadFailed(_, message) = player.lastError else {
            Issue.record("Missing primary reader diagnostic")
            return
        }

        switch fault {
        case .open, .read: #expect(message == ReadFailure().errorDescription)
        case .earlyEOF, .overrun: #expect(message.contains("buffer at offset 0"))
        case .negativeSize: #expect(message.contains("negative byte count"))
        }
    }

    @Test
    func `a failed audio reader leaves the main item playable and its descriptor reusable`() async throws {
        let player = player()
        defer { player.stop() }
        let fail = Mutex(true)
        let track = MPVExternalTrack(source: .pcmFloat32 { Audio { fail.withLock { $0 } } }, type: .audio, clientID: "mix")
        player.load(.pcmFloat32 { Audio() })
        try await eventually("primary audio loads") { player.isPlaybackReady }
        let original = player.audioTracks.first(where: \.isSelected)?.id
        do {
            _ = try await player.loadExternalTrack(track)
            Issue.record("Broken external audio loaded")
        } catch let MPVPlayerError.externalTrackFailed(descriptor, _, message) {
            #expect(descriptor == track && message == ReadFailure().errorDescription)
        }
        #expect(player.audioTracks.first(where: \.isSelected)?.id == original)
        fail.withLock { $0 = false }
        _ = try await player.loadExternalTrack(track)
        player.clearLastError()
        fail.withLock { $0 = true }
        player.seek(to: .seconds(53))
        try await eventually("a read error after import retires the faulty track") {
            player.lastError?.message.contains("sample provider") == true && !player.audioTracks.contains(where: \.isExternal)
        }
        try await eventually("the previous mix resumes on the same timeline") {
            player.audioTracks.first(where: \.isSelected)?.id == original && player
                .isPlaybackReady && abs(player.position.seconds - 53) < 0.1
        }
        player.play()
        try await eventually("the original audio advances after the failed seek") { player.position.seconds > 53.1 }
        player.pause()
        fail.withLock { $0 = false }
        let retry = try await player.loadExternalTrack(track)
        #expect(retry.tracks.first?.isSelected == true && retry.tracks.first?.clientID == "mix")
    }

    @Test(arguments: [Fault.open, .read], [false, true])
    func `an independent import failure cannot stop the same source playing as the main item`(
        fault: Fault,
        useReportedURL: Bool
    ) async throws {
        let fail = Mutex(false)
        let source = MPVMediaSource.pcmFloat32 {
            guard fail.withLock({ $0 }) else { return Audio() }

            if fault == .open {
                throw ReadFailure()
            }
            return Audio { true }
        }
        let player = player()
        defer { player.stop() }
        player.load(source)
        try await eventually("the original reader is ready") { player.isPlaybackReady && player.isPaused }
        let original = try #require(player.audioTracks.first { $0.isSelected })
        let generation = player.generation
        let track = MPVExternalTrack(source: useReportedURL ? .init(url: source.url) : source, type: .audio, clientID: "second")
        fail.withLock { $0 = true }
        do {
            _ = try await player.loadExternalTrack(track)
            Issue.record("A failed import unexpectedly succeeded")
        } catch let MPVPlayerError.externalTrackFailed(descriptor, _, message) {
            #expect(descriptor == track && message == ReadFailure().errorDescription)
        }
        try await eventually("the main item remains ready after the failed import") {
            player.isPlaybackReady && player.state == .paused
        }
        #expect(player.mediaInformation.sourceURL == source.url && player.generation == generation)
        #expect(player.audioTracks.first(where: \.isSelected)?.id == original.id)
        let seek = try await player.seekAndWait(to: .seconds(15))
        #expect(abs(seek.position.seconds - 15) < 0.1)

        fail.withLock { $0 = false }
        let retry = try await player.loadExternalTrack(track)
        let imported = try #require(retry.tracks.first)
        #expect(imported.isSelected && imported.isExternal && imported.externalURL == source.url)
        #expect(imported.id != original.id && imported.clientID == "second")
    }

    @Test(arguments: [false, true])
    func `retiring failed external audio preserves a forward keyframe seek`(awaitsSeek: Bool) async throws {
        let fixture = PlaybackFixture(player: player())
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mkv"), at: .seconds(2))
        let fail = Mutex(false)
        let track = MPVExternalTrack(source: .pcmFloat32 { Audio { fail.withLock { $0 } } }, type: .audio)
        _ = try await player.loadExternalTrack(track)
        _ = try await player.seekAndWait(to: .seconds(2))
        fail.withLock { $0 = true }

        if awaitsSeek {
            let result = try await player.seekAndWait(by: .seconds(4), precision: .keyframes)
            #expect(abs(result.target.seconds - 6) < 0.2)
            #expect(abs(result.position.seconds - 10) < 0.2)
        } else {
            player.seek(by: .seconds(4), precision: .keyframes)
        }
        try await eventually("the failed external track is removed and the following keyframe restored") {
            player.lastError?.message.contains("sample provider") == true && !player.audioTracks.contains(where: \.isExternal)
                && player.isPaused && abs(player.position.seconds - 10) < 0.2
        }
    }

    @Test
    func `losing the only audio track during playback keeps the video at its playhead`() async throws {
        let fixture = PlaybackFixture(player: player())
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.testMedia("subtitles.mkv"), at: .seconds(3))
        try #require(player.audioTracks.isEmpty)

        let fail = Mutex(false)
        let track = MPVExternalTrack(source: .pcmFloat32 { Audio { fail.withLock { $0 } } }, type: .audio)
        _ = try await player.loadExternalTrack(track)
        player.play()
        try await eventually("the external audio and video are playing together") {
            player.audioTracks.contains(where: \.isSelected) && player.state == .playing && player.position > .seconds(3.2)
        }
        let position = player.position
        let generation = player.generation
        fail.withLock { $0 = true }

        try await eventually("the failed reader is retired and video playback resumes") {
            player.lastError?.message.contains("sample provider") == true && player.audioTracks.isEmpty
                && player.isPlaybackReady && player.hasVideoFrame && player.state == .playing
        }
        #expect(player.generation == generation)
        #expect(player.position >= position - .milliseconds(100))
        let recovered = player.position
        try await eventually("video keeps advancing without an audio track") {
            player.position > recovered + .milliseconds(100)
        }
    }

    @Test
    func `an external factory that fails to reopen on replay releases its track identity`() async throws {
        let player = player()
        defer { player.stop() }
        let fail = Mutex(false)
        let source = MPVMediaSource.pcmFloat32 {
            if fail.withLock({ $0 }) {
                throw ReadFailure()
            }
            return Audio()
        }
        player.load(.pcmFloat32 { Audio() })
        try await eventually("the main track loads") { player.isPlaybackReady }
        let original = player.audioTracks.first(where: \.isSelected)?.id
        _ = try await player.loadExternalTrack(.init(source: source, type: .audio, clientID: "mix"))
        player.stop()
        player.play()
        try await eventually("the instrumental is restored on an audio-only timeline") {
            player.state == .playing && player.audioTracks.first(where: \.isSelected)?.clientID == "mix"
        }
        player.stop()
        fail.withLock { $0 = true }
        player.play()
        try await eventually("replay continues with the original mix after its external track fails") {
            player.lastError?.message.contains("sample provider") == true && player.state == .playing
                && player.audioTracks.first(where: \.isSelected)?.id == original
        }
        let replacement = MPVExternalTrack(source: .pcmFloat32 { Audio() }, type: .audio, clientID: "mix")
        let retry = try await player.loadExternalTrack(replacement)
        #expect(retry.tracks.first?.externalURL == replacement.url)
    }

    @Test(arguments: [Fault.open, .read], [false, true])
    func `subtitle scan failures preserve playback and track selection and allow a retry`(fault: Fault, external: Bool) async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let backing = if external {
            MPVMediaSource(data: Data("1\n00:00:00,000 --> 00:00:09,000\nSample\n".utf8), filename: "captions.srt")
        } else {
            try MPVMediaSource(data: Data(contentsOf: TestPaths.multitrackMedia), filename: "original.mkv")
        }
        let open = try #require(backing.open)
        let fail = Mutex(false)
        let source = MPVMediaSource(filename: backing.url.lastPathComponent) {
            guard fail.withLock({ $0 }) else { return try open() }

            if fault == .open {
                throw ReadFailure()
            }
            return InvalidStream(fault)
        }
        let track: MPVMediaTrack
        if external {
            try await fixture.loadPaused()
            let result = try await player.loadExternalTrack(.init(source: source, type: .subtitle))
            track = try #require(result.tracks.first)
            try #require(player.selectedSubtitle()?.id == track.id)
        } else {
            player.load(source, playAutomatically: false)
            try await eventually("the reader is ready") { player.isPlaybackReady && player.state == .paused }
            track = try #require(player.subtitleTracks.first { $0.title == "Overlapping cues" })
        }
        let selected = player.selectedSubtitle()?.id
        let position = player.position
        fail.withLock { $0 = true }
        do {
            _ = try await player.textSubtitleSnapshots(for: track.id)
            Issue.record("Subtitle query unexpectedly succeeded")
        } catch let MPVPlayerError.commandFailed(_, _, message) {
            #expect(message == ReadFailure().errorDescription)
        }
        fail.withLock { $0 = false }
        #expect(player.isPaused && player.position == position)
        #expect(player.selectedSubtitle()?.id == selected)

        let cues = try await player.textSubtitleSnapshots(for: track.id)
        #expect(cues.last?.snapshot.text == (external ? "Sample" : "last cue"))
        let result = try await player.seekAndWait(to: .seconds(4), timeout: .seconds(2))
        #expect(abs(result.position.seconds - 4) < 0.2)
        #expect(player.state == .paused && player.selectedSubtitle()?.id == selected)
        #expect(player.lastError == nil)
    }

    @Test
    func `canceling a blocked subtitle scan releases its reader and leaves the selected track available`() async throws {
        let fixture = PlaybackFixture()
        let gate = GatedSubtitleStream()
        defer {
            gate.cancel()
            fixture.close()
        }
        let player = fixture.player
        try await fixture.loadPaused()
        let block = Mutex(false)
        let source = MPVMediaSource(filename: "captions.srt") {
            if block.withLock({ $0 }) {
                return gate
            }
            let reader = GatedSubtitleStream()
            reader.release()
            return reader
        }
        let result = try await player.loadExternalTrack(.init(source: source, type: .subtitle))
        let track = try #require(result.tracks.first)
        try #require(player.selectedSubtitle()?.id == track.id)

        block.withLock { $0 = true }
        let query = Task { try await player.textSubtitleSnapshots(for: track.id) }
        try await eventually("the scan waits for subtitle bytes") { gate.isWaiting }
        query.cancel()
        await #expect(throws: CancellationError.self) { try await query.value }
        try await eventually("cancellation interrupts the blocked reader") { !gate.isWaiting }

        block.withLock { $0 = false }
        let cues = try await player.textSubtitleSnapshots(for: track.id)
        #expect(cues.map(\.snapshot.text) == ["Gated caption"])
        #expect(player.selectedSubtitle()?.id == track.id)
        #expect(player.state == .paused && player.lastError == nil)
    }

    @Test
    func `rejecting AirPlay for a local reader keeps playback ready in the same generation`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let source = try MPVMediaSource(data: Data(contentsOf: TestPaths.multitrackMedia), filename: "test.mkv")
        player.load(source, playAutomatically: false)
        try await eventually("reader is ready") { player.isPlaybackReady && player.state == .paused }
        let generation = player.generation
        do {
            try await player.externalPlayback.start()
            Issue.record("AirPlay unexpectedly started")
        } catch let MPVPlayerError.externalPlaybackFailed(message) {
            #expect(message.contains("URL"))
        }
        let after = player.generation
        let ready = player.isPlaybackReady
        #expect(after == generation)
        #expect(ready)
    }

    @Test(arguments: [false, true])
    func `disabled audio stays off when an external mix fails during playback or replay`(onReplay: Bool) async throws {
        let fixture = PlaybackFixture(player: player())
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(2))
        player.disableTrack(.audio)
        try await eventually("embedded audio is disabled") { !player.audioTracks.contains(where: \.isSelected) }
        let fail = Mutex(false)
        let track = MPVExternalTrack(source: .pcmFloat32 { Audio { fail.withLock { $0 } } }, type: .audio)
        let result = try await player.loadExternalTrack(track)
        try #require(result.tracks.contains { $0.isSelected })

        if onReplay {
            player.stop()
            try await eventually("the mix closes before replay") { player.state == .stopped }
            fail.withLock { $0 = true }
            player.play()
        } else {
            _ = try await player.seekAndWait(to: .seconds(2))
            fail.withLock { $0 = true }
            player.seek(to: .seconds(18))
        }
        try await eventually("the failed mix is removed and video continues") {
            guard player.lastError?.message.contains("sample provider") == true,
                  !player.audioTracks.contains(where: \.isExternal), player.isPlaybackReady else { return false }

            return onReplay ? player.state == .playing : player.isPaused && abs(player.position.seconds - 18) < 0.3
        }
        #expect(!player.audioTracks.isEmpty)
        #expect(!player.audioTracks.contains { $0.isSelected })
    }

    @Test(arguments: [false, true], [false, true])
    func `a failed mix restores the selection immediately before its activation`(
        disableBeforeSelection: Bool,
        useCommand: Bool
    ) async throws {
        let fixture = PlaybackFixture(player: player())
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(2))
        let original = try #require(player.audioTracks.first { $0.isSelected })
        if !disableBeforeSelection {
            player.disableTrack(.audio)
            try await eventually("audio is off at import") { !player.audioTracks.contains(where: \.isSelected) }
        }
        let fail = Mutex(false)
        let track = MPVExternalTrack(source: .pcmFloat32 { Audio { fail.withLock { $0 } } }, type: .audio, selection: .unselected)
        let result = try await player.loadExternalTrack(track)
        let mix = try #require(result.tracks.first)
        try #require(!mix.isSelected)

        if disableBeforeSelection {
            player.disableTrack(.audio)
        } else {
            player.selectTrack(original.id)
        }
        let expected = disableBeforeSelection ? nil : original.id
        try await eventually("the selection changed after import") { player.audioTracks.first(where: \.isSelected)?.id == expected }
        if useCommand {
            player.executeCommand("set", arguments: [disableBeforeSelection ? "audio" : "aid", String(mix.mpvID)])
        } else {
            player.selectTrack(mix.id)
        }
        try await eventually("the external mix is selected") { player.audioTracks.first(where: \.isSelected)?.id == mix.id }
        _ = try await player.seekAndWait(to: .seconds(2))
        fail.withLock { $0 = true }
        player.seek(to: .seconds(18))
        try await eventually("the failed mix is removed and playback resumes on the same timeline") {
            player.lastError?.message.contains("sample provider") == true && !player.audioTracks.contains(where: \.isExternal)
                && player.isPlaybackReady && player.isPaused && abs(player.position.seconds - 18) < 0.3
        }
        #expect(player.audioTracks.first(where: \.isSelected)?.id == expected)
    }

    @Test(arguments: [false, true])
    func `a failed or canceled audio import removes every track from the multiplexed resource`(cancel: Bool) async throws {
        let session = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "vid": "no"],
            automaticallyPlays: false
        )) { _ in }
        defer { session.close() }
        try session.load(TestPaths.testMedia("audio-pcm-stereo.mka"), playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("the main audio is paused") { session.snapshot.isPlaybackReady && session.snapshot.isPaused }
        let original = session.snapshot.mediaInformation.tracks.map(\.id)
        let source = try MPVMediaSource(data: Data(contentsOf: TestPaths.multitrackMedia), filename: "extra.mkv")
        let descriptor = MPVExternalTrack(source: source, type: .audio, selection: .unselected)
        if cancel {
            // Let mpv finish discovery, but make cancellation visible before its reply reaches the session.
            try session.queue.sync {
                session.enqueueExternalTrack(.init(descriptor: descriptor))
                let request = try #require(session.activeExternalTrackRequest)
                request.cancellation.cancel()
            }
        } else {
            let result = try await session.loadExternalTrack(descriptor)
            try #require(!result.tracks.isEmpty && result.tracks.allSatisfy { $0.type == .audio && !$0.isSelected })
            let discovered = session.snapshot.mediaInformation.tracks.filter { $0.externalURL == source.url }
            try #require(Set(discovered.map(\.type)) == [.audio, .video, .subtitle])
            // Inject a read failure after discovery without relying on the demuxer's read-ahead timing.
            let entry = try #require(session.streams.entry(for: source.url))
            entry.fail("Read failed")
        }
        try await eventually("the external reader is retired") { session.streams.entry(for: source.url) == nil }
        let remaining = session.queue.sync {
            MPVSession.parseTracks(session.getNode("track-list")).map(\.id)
        }
        #expect(remaining == original)
    }

    @Test(arguments: [MPVTrackType.audio, .video], [false, true])
    func `a failed subtitle reader restores the disabled stream replaced by a sibling track`(
        type: MPVTrackType,
        onReplay: Bool
    ) async throws {
        let session = MPVSession(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false)) { _ in }
        defer { session.close() }
        let layer = AVSampleBufferDisplayLayer()
        session.attach(to: .init(
            layerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque())),
            layerOwner: layer,
            drawableWidth: 64,
            drawableHeight: 36,
            usesExtendedDynamicRange: false,
            displaySupportsExtendedDynamicRange: false,
            outputHeadroom: 1
        ))
        session.load(TestPaths.multitrackMedia, playAutomatically: false, startTime: .seconds(1), generation: 1)
        try await eventually("the main item is ready") { session.snapshot.isPlaybackReady }
        let source = try MPVMediaSource(data: Data(contentsOf: TestPaths.multitrackMedia), filename: "other.mkv")
        let result = try await session.loadExternalTrack(.init(source: source, type: .subtitle, selection: .unselected))
        try #require(!result.tracks.isEmpty && result.tracks.allSatisfy { $0.type == .subtitle })
        let sibling = try #require(session.snapshot.mediaInformation.tracks.first { $0.type == type && $0.externalURL == source.url })
        session.disableTrack(type)
        try await eventually("the embedded track is disabled") {
            !session.snapshot.mediaInformation.tracks.contains { $0.type == type && $0.isSelected }
        }
        session.selectTrack(sibling.id)
        try await eventually("the sibling track is selected") {
            session.snapshot.mediaInformation.tracks.contains { $0.id == sibling.id && $0.isSelected }
        }
        if onReplay {
            let second = try await session.loadExternalTrack(
                .init(source: source, type: type, clientID: "sibling", selection: .unselected)
            )
            #expect(second.tracks.allSatisfy { $0.type == type && $0.clientID == "sibling" })
            #expect(second.tracks.contains { $0.id == sibling.id && $0.isSelected })
            session.stop()
            try await eventually("the shared reader closes") { session.streams.entry(for: source.url) == nil }
            session.play()
            try await eventually("replay restores the sibling selection and its separate identity") {
                let snapshot = session.snapshot
                return snapshot.isPlaybackReady && snapshot.mediaInformation.tracks.contains {
                    $0.clientID == "sibling" && $0.isSelected
                }
            }
        }
        let entry = try #require(session.streams.entry(for: source.url))
        entry.fail("Read failed")
        try await eventually("only the embedded tracks remain after recovery") {
            let snapshot = session.snapshot
            return session.streams.entry(for: source.url) == nil && snapshot.isPlaybackReady
                && !snapshot.mediaInformation.tracks.contains(where: \.isExternal)
        }
        let remaining = session.snapshot.mediaInformation.tracks.filter { $0.type == type }
        #expect(!remaining.isEmpty && !remaining.contains(where: \.isSelected))
    }

    @Test(arguments: ["select", "disable", "cancel"])
    func `an audio failure retries a pending subtitle import without losing newer intent`(action: String) async throws {
        let session = MPVSession(configuration: .init(additionalOptions: ["ao": "null", "vid": "no"], automaticallyPlays: false)) { _ in }
        let gate = GatedSubtitleStream()
        let retry = GatedSubtitleStream()
        defer {
            gate.cancel()
            retry.cancel()
            session.close()
        }
        let url = try TestPaths.testMedia("audio-pcm-stereo.mka")
        session.load(url, playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("the main audio is ready") { session.snapshot.isPlaybackReady }
        let audio = try MPVMediaSource(data: Data(contentsOf: url), filename: "mix.mka")
        let mix = try await session.loadExternalTrack(.init(source: audio, type: .audio))
        try #require(mix.tracks.first?.isSelected == true)
        let entry = try #require(session.streams.entry(for: audio.url))
        let firstOpen = Mutex(true)
        let subtitle = MPVMediaSource(filename: "gated.srt") {
            firstOpen.withLock { first in
                defer { first = false }
                return first ? gate : retry
            }
        }
        let request = Task { try await session.loadExternalTrack(.init(source: subtitle, type: .subtitle)) }
        try await eventually("the first subtitle reader is blocked") { gate.isWaiting }
        if action == "disable" {
            session.selectSubtitle(nil)
        }
        entry.fail("Mix failed")
        try await eventually("the reload interrupts the old reader and opens a new one") { !gate.isWaiting && retry.isWaiting }
        if action == "cancel" {
            request.cancel()
            await #expect(throws: CancellationError.self) { try await request.value }
            try await eventually("the canceled retry releases its reader") { !retry.isWaiting }
            return
        }
        retry.release()
        let result = try await request.value
        let track = try #require(result.tracks.first)
        #expect(result.generation == 1 && track.type == .subtitle && track.externalURL == subtitle.url)
        #expect(track.isSelected == (action == "select"))
    }

    private func player() -> MPVPlayer {
        MPVPlayer(configuration: .init(additionalOptions: ["ao": "null", "cache": "no"], automaticallyPlays: false))
    }
}
