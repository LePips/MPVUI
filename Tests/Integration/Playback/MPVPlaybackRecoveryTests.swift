import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVPlaybackRecoveryTests {

    @Test
    func `clearing a recoverable error updates new subscribers and survives resume`() async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
        defer { player.stop() }
        try player.load(TestPaths.testMedia("audio-pcm-stereo.mka"))
        try await eventually("paused and ready") { player.isPlaybackReady && player.state == .paused }
        player.setProperty("vo", to: "null")
        try await eventually("reserved property rejected") { player.lastError == .reservedProperty(name: "vo") }
        player.clearLastError()
        var events = player.makeEventStream().makeAsyncIterator()
        guard case let .snapshot(snapshot) = await events.next()?.change else {
            Issue.record("Missing initial snapshot")
            return
        }

        #expect(snapshot.error == nil)
        player.play()
        try await eventually("playback resumes") { player.state == .playing }
        #expect(player.lastError == nil)
        player.setProperty("wid", to: "1")
        try await eventually("new errors remain visible") { player.lastError == .reservedProperty(name: "wid") }
    }

    @Test
    func `a rejected stop still retires the client and permits clean replay`() async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try await start(engine)
        engine.queue.sync {
            engine.native.command = { _, _ in MPV_ERROR_COMMAND.rawValue }
        }
        engine.stop(generation: 2)
        engine.queue.sync {
            engine.native.command = mpv_command
            #expect(engine.handle == nil)
            #expect(!engine.playbackRequestIsActive)
            #expect(engine.latestSnapshot.state == .stopped)
            #expect(engine.latestSnapshot.error != nil)
            #expect(engine.latestSnapshot.position == .zero)
        }
        engine.play()
        try await eventually("replay advances on a new client") {
            engine.snapshot.isPlaybackReady && engine.snapshot.position > .milliseconds(100)
        }
        #expect(engine.queue.sync { engine.lifecycleDiagnostics.handlesCreated == 2 })
    }

    @Test(arguments: ["pause", "play", "hold", "release"])
    func `rejected clock writes never leave a running client with contradictory intent`(_ action: String) async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try await start(engine, paused: action == "play")
        if action == "release" {
            engine.setDisplaySwitchInProgress(true)
            #expect(engine.queue.sync { engine.getFlag("pause") == true })
        }

        engine.queue.sync {
            engine.native.setProperty = { handle, key, value in
                if let key, String(cString: key) == "pause" {
                    return MPV_ERROR_PROPERTY_ERROR.rawValue
                }
                return mpv_set_property_string(handle, key, value)
            }
        }

        switch action {
        case "pause": engine.pause()
        case "play": engine.play()
        default: engine.setDisplaySwitchInProgress(action == "hold")
        }

        engine.queue.sync {
            engine.native.setProperty = mpv_set_property_string
            #expect(engine.latestSnapshot.state.error != nil)
            #expect(!engine.latestSnapshot.isPlaybackReady)
            #expect(engine.handle == nil)
        }
    }

    @Test
    func `a rejected preload continuation terminates loading and frees the client`() async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        engine.queue.sync {
            engine.native.continueHook = { _, _ in MPV_ERROR_INVALID_PARAMETER.rawValue }
        }
        try engine.load(TestPaths.testMedia("audio-pcm-stereo.mka"), playAutomatically: true, startTime: nil, generation: 1)
        try await eventually("preload error published") { engine.snapshot.error != nil }
        engine.queue.sync {
            #expect(engine.latestSnapshot.state.error != nil)
            #expect(engine.handle == nil)
            #expect(engine.pendingPreloadHookID == nil)
        }
    }

    @Test
    func `missing time observation cannot masquerade as healthy playback`() async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        engine.queue.sync {
            engine.native.observe = { handle, id, key, format in
                if let key, String(cString: key) == "time-pos" {
                    return MPV_ERROR_PROPERTY_FORMAT.rawValue
                }
                return mpv_observe_property(handle, id, key, format)
            }
        }
        try engine.load(TestPaths.testMedia("audio-pcm-stereo.mka"), playAutomatically: true, startTime: nil, generation: 1)
        try await eventually("observation error published") { engine.snapshot.error != nil }
        #expect(engine.snapshot.state.error != nil)
        #expect(engine.queue.sync { engine.handle == nil })
    }

    @Test
    func `a dropped first restart fails explicitly on overflow and a fresh item plays`() async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try engine.queue.sync {
            engine.createHandle()
            let handle = try #require(engine.handle)
            try #require(mpv_request_event(handle, MPV_EVENT_PLAYBACK_RESTART, 0) >= 0)
        }
        let media = try TestPaths.testMedia("audio-pcm-stereo.mka")
        engine.load(media, playAutomatically: true, startTime: nil, generation: 1)
        try await eventually("clock advances without a restart event") {
            engine.snapshot.position > .milliseconds(150) && engine.snapshot.state == .ready
        }
        #expect(!engine.snapshot.isPlaybackReady)

        engine.queue.sync {
            var event = mpv_event()
            event.event_id = MPV_EVENT_QUEUE_OVERFLOW
            engine.handleEvent(event)
        }
        #expect(engine.snapshot.state == .failed(.eventQueueOverflow))
        engine.load(media, playAutomatically: true, startTime: nil, generation: 2)
        try await eventually("fresh restart is observed") {
            engine.snapshot.generation == 2 && engine.snapshot.isPlaybackReady && engine.snapshot.position > .milliseconds(150)
        }
    }

    @Test
    func `overflow after startup restores the actual pause and seek flags`() async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try await start(engine)
        try engine.queue.sync {
            // Model the gap between the last delivered events and the client
            // at recovery. No new property event is required to repair it.
            try #require(engine.setPropertyImmediately("pause", to: "yes") >= 0)
            engine.isSeeking = true
            var event = mpv_event()
            event.event_id = MPV_EVENT_QUEUE_OVERFLOW
            engine.handleEvent(event)
            #expect(engine.latestSnapshot.state == .paused)
            #expect(engine.latestSnapshot.isPaused)
            #expect(engine.latestSnapshot.isPlaybackReady)
            #expect(engine.latestSnapshot.error == .eventQueueOverflow)
        }
    }

    @Test(arguments: ["replace", "stop", "close"])
    func `retiring playback releases both the blocked and queued subtitle imports`(_ action: String) async throws {
        let engine = session()
        let gate = GatedSubtitleStream()
        defer {
            gate.cancel()
            engine.shutdownSynchronously()
        }
        try await start(engine, paused: true)
        let blocked = MPVMediaSource(filename: "blocked.srt") { gate }
        let queued = MPVMediaSource(data: Data("1\n00:00:00,000 --> 00:00:01,000\nText\n".utf8), filename: "queued.srt")
        let first = Task { try await engine.loadExternalTrack(.init(source: blocked, type: .subtitle)) }
        try await eventually("native import is blocked") { gate.isWaiting }
        let second = Task { try await engine.loadExternalTrack(.init(source: queued, type: .subtitle)) }
        try await eventually("second import is queued") { engine.queue.sync { engine.externalTrackRequests.count == 1 } }

        let start = ContinuousClock.now
        switch action {
        case "replace":
            try engine.load(TestPaths.testMedia("audio-pcm-stereo.mka"), playAutomatically: true, startTime: nil, generation: 2)
        case "stop": engine.stop(generation: 2)
        default: engine.close()
        }
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
        try await eventually("native reader released", timeout: .seconds(2)) { !gate.isWaiting }
        #expect(start.duration(to: .now) < .seconds(3))

        if action == "replace" {
            try await eventually("new load has no old subtitles and advances") {
                let snapshot = engine.snapshot
                return snapshot.generation == 2 && snapshot.position > .milliseconds(100) &&
                    !snapshot.mediaInformation.tracks.contains { $0.type == .subtitle }
            }
        }
    }

    @Test(arguments: [false, true])
    func `overflow during startup cannot strand an item waiting on a lost restart`(fileLoaded: Bool) {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        engine.queue.sync {
            engine.playbackRequestIsActive = true
            engine.isLoading = !fileLoaded
            engine.isFileLoaded = fileLoaded
            engine.isIdle = false
            engine.isPaused = false
            engine.requestedLoadUptime = 1
            var event = mpv_event()
            event.event_id = MPV_EVENT_QUEUE_OVERFLOW
            engine.handleEvent(event)
            #expect(engine.latestSnapshot.state == .failed(.eventQueueOverflow))
            #expect(!engine.playbackRequestIsActive)
        }
    }

    private func session() -> MPVSession {
        MPVSession(configuration: .init(additionalOptions: ["ao": "null"])) { _ in }
    }

    private func start(_ session: MPVSession, paused: Bool = false) async throws {
        let media = try TestPaths.testMedia("audio-pcm-stereo.mka")
        session.load(media, playAutomatically: !paused, startTime: nil, generation: 1)
        try await eventually("audio ready") {
            session.snapshot.isPlaybackReady && (paused || session.snapshot.position > .milliseconds(100))
        }
    }
}
