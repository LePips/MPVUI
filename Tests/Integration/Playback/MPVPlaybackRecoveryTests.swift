import AVFoundation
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

    @Test(arguments: [false, true])
    func `a rejected preload terminates loading and frees the client`(rejectSelection: Bool) async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        engine.queue.sync {
            if rejectSelection {
                engine.native.setProperty = { handle, key, value in
                    if let key, String(cString: key) == "vid" {
                        return MPV_ERROR_PROPERTY_ERROR.rawValue
                    }
                    return mpv_set_property_string(handle, key, value)
                }
                engine.native.command = { _, _ in MPV_ERROR_COMMAND.rawValue }
            } else {
                engine.native.continueHook = { _, _ in MPV_ERROR_INVALID_PARAMETER.rawValue }
            }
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
    func `failed observation rejects pending work and permits explicit replay`() async throws {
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
        let media = try TestPaths.testMedia("audio-pcm-stereo.mka")
        engine.load(media, playAutomatically: true, startTime: .seconds(1), generation: 1)
        try await eventually("observation error published") { engine.snapshot.error != nil }
        #expect(engine.snapshot.state.error != nil)
        try engine.queue.sync {
            engine.native.observe = mpv_observe_property
            #expect(engine.handle == nil && !engine.isLoading)
            try #require(!engine.playbackRequestIsActive)
            engine.createHandle()
            try #require(engine.handle == nil && engine.lifecycleDiagnostics.loadCommands == 0)
            #expect(engine.fatalPlaybackError != nil)
        }
        await #expect(throws: MPVPlayerError.clientUnavailable) {
            try await engine.loadExternalTrack(.init(url: media, type: .audio))
        }
        await #expect(throws: MPVPlayerError.seekUnavailable) {
            try await engine.seekAndWait(to: .seconds(2), timeout: .seconds(1))
        }

        engine.play()
        try await eventually("the failed source can play at its requested start") {
            engine.snapshot.isPlaybackReady && engine.snapshot.position > .seconds(1)
        }
    }

    @Test
    func `failed video attachment retires the held preload until the surface reactivates`() async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try engine.load(TestPaths.testMedia("video-hevc-8bit.mkv"), playAutomatically: false, startTime: .milliseconds(500), generation: 1)
        try await eventually("video waits for a surface") { engine.queue.sync { engine.pendingPreloadHookID != nil } }
        let seek = Task { try await engine.seekAndWait(to: .seconds(2)) }
        defer { seek.cancel() }
        try await eventually("seek waits for video readiness") { engine.queue.sync { engine.seeks.waiter != nil } }
        let target = try failVideoAttachment(engine)
        let failure = try #require(engine.snapshot.state.error)
        await #expect(throws: failure) { try await seek.value }
        engine.queue.sync {
            #expect(engine.handle == nil && engine.pendingPreloadHookID == nil)
            #expect(!engine.playbackRequestIsActive && !engine.isLoading)
        }
        engine.attach(to: target)
        #expect(engine.queue.sync { engine.handle == nil })
        engine.detachSynchronously(fromLayerAddress: target.layerAddress)
        #expect(engine.queue.sync { engine.handle == nil })
        engine.attach(to: target)
        try await eventually("reactivation retries the paused load at its original destination") {
            let snapshot = engine.snapshot
            return snapshot.isPlaybackReady && snapshot.state == .paused && abs(snapshot.position.seconds - 0.5) < 0.1
        }
    }

    @Test
    func `surface recovery respects a native pause during audio playback`() async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try await start(engine)
        try engine.send(.executeCommand("set", arguments: ["pause", "yes"]))
        try await eventually("native pause takes effect") { engine.snapshot.state == .paused }
        let target = try failVideoAttachment(engine)
        engine.detachSynchronously(fromLayerAddress: target.layerAddress)
        engine.attach(to: target)
        try await eventually("audio is ready after reattachment") { engine.snapshot.isPlaybackReady }
        #expect(engine.queue.sync { engine.getFlag("pause") == true })
        #expect(engine.snapshot.state == .paused)
    }

    @Test(arguments: [false, true])
    func `native pause changes survive a display switch and a seek away from EOF`(paused: Bool) async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try await start(engine, paused: !paused)
        try engine.send(.executeCommand("set", arguments: ["pause", paused ? "yes" : "no"]))
        try await eventually("native playback intent takes effect") {
            engine.snapshot.state == (paused ? .paused : .playing)
        }

        engine.setDisplaySwitchInProgress(true)
        #expect(engine.queue.sync { engine.getFlag("pause") == true && engine.isPaused == paused })
        engine.setDisplaySwitchInProgress(false)
        #expect(engine.queue.sync { engine.getFlag("pause") == paused })

        _ = try await engine.seekAndWait(to: engine.snapshot.duration)
        try await eventually("audio reaches EOF") { engine.snapshot.state == .ended }
        _ = try await engine.seekAndWait(to: .seconds(1))
        #expect(engine.queue.sync { engine.getFlag("pause") == paused })
        #expect(engine.snapshot.isPaused == paused)
        try await eventually("the reopened item finishes buffering with the requested intent") {
            engine.snapshot.state == (paused ? .paused : .playing)
        }
    }

    @Test(arguments: ["set", "cycle"])
    func `a native unpause during a display switch waits for release`(command: String) async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try await start(engine, paused: true)
        engine.setDisplaySwitchInProgress(true)
        try engine.send(.executeCommand(command, arguments: command == "set" ? ["pause", "no"] : ["pause"]))
        #expect(engine.queue.sync { engine.getFlag("pause") == true && !engine.isPaused })
        engine.setDisplaySwitchInProgress(false)
        #expect(engine.queue.sync { engine.getFlag("pause") == false })
    }

    @Test(arguments: ["play", "seek", "pause"])
    func `native keep-open pause at EOF still allows replay and backward seeks`(action: String) async throws {
        let engine = MPVSession(configuration: .init(additionalOptions: ["ao": "null", "keep-open": "yes"])) { _ in }
        defer { engine.shutdownSynchronously() }
        try await start(engine)
        _ = try await engine.seekAndWait(to: engine.snapshot.duration - .milliseconds(250))
        try await eventually("mpv holds the file at EOF") {
            engine.snapshot.state == .ended && engine.queue.sync { engine.getFlag("pause") == true }
        }
        #expect(!engine.snapshot.isPlaybackReady)
        if action == "play" {
            engine.play()
        } else {
            if action == "pause" {
                try engine.send(.executeCommand("set", arguments: ["pause", "yes"]))
            }
            _ = try await engine.seekAndWait(to: .seconds(1))
            if action == "pause" {
                #expect(engine.queue.sync { engine.getFlag("pause") == true })
                #expect(engine.snapshot.isPaused)
                try await eventually("previously ended item finishes buffering while paused") {
                    engine.snapshot.state == .paused
                }
                return
            }
        }
        try await eventually("audio resumes from the requested position", timeout: .seconds(2)) {
            let snapshot = engine.snapshot
            return snapshot.isPlaybackReady && snapshot.state == .playing &&
                snapshot.position > .milliseconds(action == "play" ? 100 : 1100) && snapshot.position < snapshot.duration
        }
    }

    @Test
    func `a rejected replacement cannot leave its predecessor playing`() async throws {
        let engine = session()
        defer { engine.shutdownSynchronously() }
        try await start(engine, paused: true)
        let replacement = try TestPaths.testMedia("audio-pcm-stereo.mka")
        let load = try engine.send(.load(replacement, playAutomatically: true), sourceArgument: "bad\0path")
        engine.queue.sync {
            #expect(engine.latestSnapshot.generation == load.generation)
            #expect(engine.latestSnapshot.state.error != nil)
            #expect(engine.handle == nil && !engine.playbackRequestIsActive)
            #expect(engine.lifecycleDiagnostics.handlesDestroyed == 1)
        }
        let retry = try engine.send(.load(replacement))
        try await eventually("a valid replacement advances on a fresh client") {
            let snapshot = engine.snapshot
            return snapshot.generation == retry.generation && snapshot.isPlaybackReady && snapshot.position > .milliseconds(100)
        }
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

    private func failVideoAttachment(_ engine: MPVSession) throws -> MPVRenderTarget {
        engine.queue.sync {
            engine.native.setProperty = { handle, key, value in
                if let key, String(cString: key) == "wid" {
                    return MPV_ERROR_PROPERTY_ERROR.rawValue
                }
                return mpv_set_property_string(handle, key, value)
            }
        }
        let layer = AVSampleBufferDisplayLayer()
        let target = MPVRenderTarget(
            layerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque())),
            layerOwner: layer,
            drawableWidth: 64,
            drawableHeight: 36,
            usesExtendedDynamicRange: false,
            displaySupportsExtendedDynamicRange: false,
            outputHeadroom: 1
        )
        engine.attach(to: target)
        engine.queue.sync { engine.native.setProperty = mpv_set_property_string }
        try #require(engine.snapshot.state.error != nil)
        return target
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
