import AVFoundation
import CoreMedia
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVPlaybackControlTests {

    @Test(arguments: ["m3u", "pls"])
    func `typed playlist playback advances past an unreadable child and reaches EOF`(suffix: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "keep-open": "no"],
            automaticallyPlays: false,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let player = fixture.player
        let source = try TestPaths.testMedia("codecs-playlist.\(suffix)")
        player.load(source, playAutomatically: false)
        let generation = player.generation

        try await eventually("first \(suffix) entry is decoded") {
            let title = player.mediaInformation.title
            return player.hasVideoFrame && player.isPaused
                && (title == "Opening" || title?.contains("codecs-http-hls-00.ts") == true)
        }
        player.play()
        try await eventually("final \(suffix) entry is decoded") {
            let title = player.mediaInformation.title
            return player.hasVideoFrame && player.state == .playing
                && (title == "Ending" || title?.contains("codecs-http-hls-02.ts") == true)
        }
        try await eventually("playlist reaches EOF after its final entry") { player.state == .ended }

        #expect(player.lastError == nil)
        #expect(player.generation == generation)
        #expect(await player.lifecycleDiagnostics().loadCommands == 1)
    }

    @Test
    func `a playlist with no playable child reports an error and allows replacement`() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("missing.m3u")
        try "#EXTM3U\nmissing.ts\n".write(to: source, atomically: true, encoding: .utf8)

        let fixture = PlaybackFixture()
        defer { fixture.close() }
        fixture.player.load(source)
        try await eventually("unreadable playlist reports a terminal error") {
            if case .failed = fixture.player.state {
                return true
            }
            return false
        }

        try await fixture.loadPaused()
        #expect(fixture.player.lastError == nil)
    }

    @Test
    func `chapter controls navigate authored boundaries in both directions`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)

        #expect(fixture.player.mediaInformation.chapters.map(\.title) == ["Opening", "Middle", "Ending"])
        fixture.player.seekToNextChapter()
        try await eventually("next chapter begins at four seconds") { abs(fixture.player.position.seconds - 4) < 0.2 }
        fixture.player.seekToNextChapter()
        try await eventually("next chapter begins at eight seconds") { abs(fixture.player.position.seconds - 8) < 0.2 }
        fixture.player.seekToPreviousChapter()
        try await eventually("previous chapter returns to four seconds") { abs(fixture.player.position.seconds - 4) < 0.2 }

        #expect(fixture.player.isPaused)
        #expect(fixture.player.lastError == nil)
    }

    @Test
    func `audio delay survives renderer recreation as a native runtime property`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            logLevel: .info,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        player.setAudioDelay(.milliseconds(250))

        // Ask mpv to return the actual property through its normal log channel.
        var delay: Double?

        player.logHandler = { message in
            if let marker = message.message.range(of: "AUDIO_DELAY=") {
                delay = Double(message.message[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        player.executeCommand("expand-properties", arguments: ["print-text", "AUDIO_DELAY=${=audio-delay}"])
        try await eventually("native audio delay is acknowledged") { delay == 0.25 }
        fixture.surface.detach()
        fixture.surface.activateRenderingSurface()
        try await eventually("media resumes after surface recreation") { player.state == .paused && player.isSeekable }
        delay = nil
        player.executeCommand("expand-properties", arguments: ["print-text", "AUDIO_DELAY=${=audio-delay}"])
        try await eventually("audio delay survives recreation") { delay == 0.25 }

        #expect(player.lastError == nil)
    }

    @Test
    func `toggle resumes and pauses playback with the same native clock`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player

        let clock = try #require(player.sampleBufferDisplayLayer.controlTimebase)
        #if os(tvOS)
        let pausedClockRate = 1.0
        #else
        let pausedClockRate = 0.0
        #endif

        player.togglePlayback()
        try await eventually("toggle resumes clock") { player.state == .playing && CMTimebaseGetRate(clock) > 0 }
        player.togglePlayback()
        try await eventually("toggle pauses playback") { player.isPaused && CMTimebaseGetRate(clock) == pausedClockRate }

        #expect(player.lastError == nil)
        #expect(await player.lifecycleDiagnostics().loadCommands == 1)
    }

    @Test
    func `relative seeks move both directions and preserve paused playback`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        player.seek(by: .milliseconds(400))
        try await eventually("forward relative seek") { player.isPaused && abs(player.position.seconds - 1.4) < 0.1 }
        player.seek(by: .milliseconds(-800))
        try await eventually("backward relative seek") { player.isPaused && abs(player.position.seconds - 0.6) < 0.1 }

        #expect(player.lastError == nil)
        #expect(await player.lifecycleDiagnostics().loadCommands == 1)
    }

    @Test
    func `frame stepping advances and reverses decoded frames without starting playback`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        let position = player.position
        player.stepForward()
        try await eventually("next decoded frame") { player.isPaused && player.position > position }

        let advanced = player.position

        player.stepBackward()
        try await eventually("previous decoded frame") { player.isPaused && player.position < advanced }

        #expect(abs(player.position.seconds - position.seconds) < 0.1)
        #expect(player.lastError == nil)
    }

    @Test
    func `playback rate reaches the native output and survives pause resume`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player

        let clock = try #require(player.sampleBufferDisplayLayer.controlTimebase)
        #if os(tvOS)
        let playingClockRate = 1.0
        let pausedClockRate = 1.0
        #else
        let playingClockRate = 1.5
        let pausedClockRate = 0.0
        #endif
        player.setPlaybackRate(1.5)
        player.play()
        try await eventually("native playback starts") {
            player.state == .playing && abs(CMTimebaseGetRate(clock) - playingClockRate) < 0.01
        }
        player.pause()
        try await eventually("rate change remains paused") { player.isPaused && CMTimebaseGetRate(clock) == pausedClockRate }

        #expect(player.playbackRate == 1.5)
        player.play()
        try await eventually("resumed clock retains rate") {
            player.state == .playing && abs(CMTimebaseGetRate(clock) - playingClockRate) < 0.01
        }

        #expect(player.lastError == nil)
    }

    @Test
    func `rate changes keep playing and only a timeline seek reports seeking`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)

        let player = fixture.player
        player.play()
        try await eventually("playback advances") { player.state == .playing && player.position > .seconds(1.2) }

        // Observe every transition, including a seek that starts and finishes between position samples.
        let stream = player.makeEventStream()
        var states: [MPVPlaybackState] = []
        var completed: MPVSeekResult?
        let observation = Task {
            for await event in stream {
                switch event.change {
                case let .stateChanged(state): states.append(state)
                case let .seekCompleted(result): completed = result
                default: break
                }
            }
        }
        defer { observation.cancel() }

        for rate in [2.0, 1.0] {
            let before = player.position
            player.setPlaybackRate(rate)
            try await eventually("playback advances at \(rate)x") {
                player.playbackRate == rate && player.position > before + .milliseconds(300)
            }
        }
        player.pause()
        try await eventually("pause reaches the event stream") { states.last == .paused }
        #expect(states == [.paused])
        #expect(completed == nil)

        states.removeAll()
        let result = try await player.seekAndWait(to: .seconds(7))
        try await eventually("requested seek completes") { completed == result }
        #expect(states.contains(.seeking))
        #expect(player.isPaused)
        #expect(abs(result.position.seconds - 7) < 0.1)
    }

    @Test
    func `speed changes preserve the buffered audio clock`() async throws {
        let session = try NativePlaybackSession(options: ["audio": "auto", "start": "2"])
        defer { session.close() }
        try await session.load(TestPaths.multitrackMedia)
        try await eventually("initial playback is ready") { session.consumePlaybackRestart() }
        try await eventually("initial buffered audio") { session.property("audio-pts")?.doubleValue != nil }
        for rate in [2.0, 0.5, 1.005, 1.0] {
            while session.consumePlaybackRestart() {}
            let before = try #require(session.property("audio-pts")?.doubleValue)
            try session.command(["set", "speed", "\(rate)"])
            try await eventually("speed change refills the paused output") {
                #expect(session.property("seeking")?.boolValue == false)
                return session.consumePlaybackRestart()
            }
            try await eventually("buffered audio retains its paused position") {
                guard let position = session.property("audio-pts")?.doubleValue else { return false }

                return session.property("seeking")?.boolValue == false && abs(position - before) < 0.08
            }
            let after = try #require(session.property("audio-pts")?.doubleValue)
            #expect(abs(after - before) < 0.08, "Paused audio moved from \(before) to \(after) at \(rate)x")
            #expect(session.property("pause")?.boolValue == true)
        }

        while session.consumePlaybackRestart() {}
        try session.command(["seek", "7", "absolute+exact"])
        try session.command(["set", "speed", "1.5"])
        try await eventually("requested seek restarts playback") { session.consumePlaybackRestart() }
        try await eventually("a speed change preserves the requested seek") {
            abs((session.property("time-pos")?.doubleValue ?? 0) - 7) < 0.08
                && session.property("seeking")?.boolValue == false
        }
        #expect(session.property("pause")?.boolValue == true)

        try session.command(["set", "pause", "no"])
        try await eventually("audio advances after resuming") { session.property("audio-pts")?.doubleValue ?? 0 > 7.2 }
        for rate in [0.5, 2.0, 1.0] {
            while session.consumePlaybackRestart() {}
            let before = try #require(session.property("time-pos")?.doubleValue)
            try session.command(["set", "speed", "\(rate)"])
            try await eventually("speed change refills the playing output") {
                #expect(session.property("seeking")?.boolValue == false)
                return session.consumePlaybackRestart()
            }
            try await eventually("changed speed restarts synchronized playback", timeout: .seconds(1)) {
                session.property("time-pos")?.doubleValue ?? 0 > before
                    && session.property("seeking")?.boolValue == false
                    && abs(session.property("avsync")?.doubleValue ?? 10) < 0.08
            }
            #expect(session.property("pause")?.boolValue == false)
        }
    }

    #if !os(tvOS)
    @Test
    func `speed changes reach the presentation clock without estimation`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()
        let clock = try #require(fixture.player.sampleBufferDisplayLayer.controlTimebase)
        fixture.player.setPlaybackRate(1.005)
        fixture.player.play()
        try await eventually("presentation uses the selected speed", timeout: .seconds(1)) {
            abs(CMTimebaseGetRate(clock) - 1.005) < 0.001
        }
        for rate in [2.0, 0.5, 1.25, 1.0] {
            fixture.player.setPlaybackRate(rate)
            try await eventually("presentation follows the changed speed", timeout: .seconds(1)) {
                abs(CMTimebaseGetRate(clock) - rate) < 0.001
            }
        }
        #expect(fixture.player.lastError == nil)
    }
    #endif

    @Test
    func `mute commands toggle the native value in their submitted order`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        player.setMuted(true)

        // Cycling the native value must unmute only if setMuted reached mpv.
        // The optimistic Swift property alone cannot satisfy this assertion.
        player.executeCommand("cycle", arguments: ["mute"])
        try await eventually("native unmute observation") { !player.isMuted }
        player.toggleMute()
        player.executeCommand("cycle", arguments: ["mute"])
        try await eventually("native mute cycle observation") { !player.isMuted }

        #expect(player.lastError == nil)
    }

    @Test(arguments: [MPVPlayerConfiguration.VideoOutput.sampleBuffer, .metal])
    func `stopped media retires its renderer and can be replayed from its beginning`(
        output: MPVPlayerConfiguration.VideoOutput
    ) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            videoOutput: output
        ))
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        let before = await player.lifecycleDiagnostics()
        player.stop()
        try await eventually("stop acknowledged") { player.state == .stopped }

        let stopped = await player.lifecycleDiagnostics()

        #expect(stopped.handlesDestroyed == before.handlesDestroyed + 1)
        #expect(stopped.handlesCreated == before.handlesCreated)
        #expect(player.isPaused && player.position == .zero)

        // Visible-view updates and a detached/re-attached surface must stay
        // cheap until an explicit playback request arrives.
        fixture.surface.activateRenderingSurface()
        fixture.surface.detach()
        fixture.surface.activateRenderingSurface()

        #expect(await player.lifecycleDiagnostics().handlesCreated == stopped.handlesCreated)
        player.togglePlayback()
        try await eventually("stopped media reloaded") { player.state == .playing && player.position.seconds < 0.8 }

        #expect(player.mediaInformation.sourceURL == TestPaths.baselineMedia)
        #expect(player.lastError == nil)
        #expect(await player.lifecycleDiagnostics().loadCommands == 2)
        #expect(await player.lifecycleDiagnostics().handlesCreated == before.handlesCreated + 1)
    }

    @Test
    func `stop replay restores external selections and native runtime properties`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            logLevel: .info,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }

        let files = try TemporaryTestDirectory()
        defer { files.remove() }

        let subtitle = try files.write("replay.srt", contents: "1\n00:00:00,000 --> 00:00:12,000\nReplay subtitle\n")

        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(5))

        let player = fixture.player
        player.loadExternalTrack(subtitle, type: .subtitle, select: true)
        try await eventually("external subtitle selected") { player.subtitleTracks.contains { $0.isExternal && $0.isSelected } }
        player.setVolume(37)
        player.setMuted(true)
        player.setPlaybackRate(1.25)
        player.setAudioDelay(.milliseconds(250))
        player.setSubtitleDelay(.milliseconds(125))
        player.executeCommand("add", arguments: ["sub-delay", "0.25"])
        player.executeCommand("set", arguments: ["secondary-sub-visibility", "no"])
        player.stop()
        try await eventually("runtime-configured item stopped") { player.state == .stopped }
        player.play()

        try await eventually("external subtitle restored on replay") {
            player.state == .playing && player.position.seconds < 2
                && player.subtitleTracks.contains { $0.isExternal && $0.isSelected }
        }

        var observed: [String: String] = [:]

        player.logHandler = { message in
            guard let marker = message.message.range(of: "REPLAY_RUNTIME ") else { return }

            for field in message.message[marker.upperBound...].split(whereSeparator: \.isWhitespace) {
                let parts = field.split(separator: "=", maxSplits: 1)

                if parts.count == 2 {
                    observed[String(parts[0])] = String(parts[1])
                }
            }
        }

        player.executeCommand("expand-properties", arguments: [
            "print-text",
            "REPLAY_RUNTIME volume=${=volume} mute=${mute} speed=${=speed} audio=${=audio-delay} sub=${=sub-delay} " +
                "secondaryVisible=${secondary-sub-visibility}",
        ])

        try await eventually("native replay properties observed") { observed.count == 6 }

        #expect(observed["volume"].flatMap(Double.init) == 37)
        #expect(observed["mute"] == "yes")
        #expect(observed["speed"].flatMap(Double.init) == 1.25)
        #expect(observed["audio"].flatMap(Double.init) == 0.25)
        #expect(observed["sub"].flatMap(Double.init) == 0.375)
        #expect(observed["secondaryVisible"] == "no")
        #expect(player.lastError == nil)
    }

    @Test
    func `failed load can recover using the next valid media item`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }

        let files = try TemporaryTestDirectory()
        defer { files.remove() }

        let player = fixture.player
        player.load(files.url.appendingPathComponent("missing.mp4"))
        try await eventually("missing file failure") { player.state.error != nil }

        guard case let .loadFailed(code, message) = player.state.error else {
            Issue.record("Expected a load failure before the source is loaded, got \(String(describing: player.state.error))")
            return
        }

        #expect(code == MPV_ERROR_LOADING_FAILED.rawValue)
        #expect(!message.isEmpty)
        try await fixture.loadPaused()

        #expect(player.lastError == nil)
        #expect(player.state.error == nil)
        #expect(player.mediaInformation.sourceURL == TestPaths.baselineMedia)
    }
}
