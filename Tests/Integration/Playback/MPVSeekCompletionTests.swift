import AVFoundation
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVSeekCompletionTests {

    @Test
    func `audio readiness and operation events distinguish repeated loads of the same URL`() async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
        let stream = player.makeEventStream()
        var received: [MPVPlaybackEvent] = []
        let observation = Task {
            for await event in stream {
                received.append(event)
            }
        }
        defer {
            observation.cancel()
            player.stop()
        }

        let source = try TestPaths.testMedia("audio-pcm-stereo.mka")
        var generations: [UInt64] = []

        for _ in 0 ..< 2 {
            player.load(source, playAutomatically: false)
            generations.append(player.generation)

            #expect(!player.isPlaybackReady)

            try await eventually("audio-only playback becomes ready") {
                player.isPlaybackReady
            }

            #expect(!player.hasVideoFrame && player.isPaused)

            let result = try await player.seekAndWait(to: .seconds(1))

            #expect(result.generation == player.generation)

            try await eventually("seek completion reaches the ordered stream") {
                received.contains { event in
                    if case .seekCompleted = event.change {
                        return event.generation == result.generation
                    }
                    return false
                }
            }
        }
        let ready = received.filter {
            if case .readinessChanged(true) = $0.change {
                true
            } else {
                false
            }
        }

        #expect(ready.map(\.generation) == generations)
        #expect(generations[0] != generations[1])
    }

    @Test(arguments: [false, true])
    func `awaited seeks resolve on restart and preserve playback intent including EOF`(playing: Bool) async throws {
        let fixture = PlaybackFixture()
        defer {
            fixture.close()
        }

        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let player = fixture.player
        if playing {
            player.play()
        }
        let result = try await player.seekAndWait(to: .seconds(4))

        #expect(result.generation == player.mediaGeneration)
        #expect(result.target == .seconds(4))
        #expect(abs(result.position.seconds - 4) < 0.2)
        #expect(abs(player.position.seconds - result.position.seconds) < 0.2)
        #expect(player.isPlaybackReady)

        try await eventually("seek preserves playback intent") {
            player.isPaused != playing
        }

        let end = try await player.seekAndWait(to: player.duration + .seconds(20))

        #expect(end.target == player.duration)
        #expect(abs((end.position - player.duration).seconds) < 0.2)

        try await eventually("endpoint becomes ended") {
            player.state == .ended
        }

        let repeatedEnd = try await player.seekAndWait(to: player.duration + .seconds(1), precision: .keyframes)
        #expect(repeatedEnd.target == player.duration && repeatedEnd.position == player.duration)
        #expect(player.state == .ended)

        let resumed = try await player.seekAndWait(to: .seconds(2))

        #expect(abs(resumed.position.seconds - 2) < 0.2)

        try await eventually("backward seek restores playback intent") {
            player.isPaused != playing
        }

        #expect(player.lastError == nil)
    }

    @Test
    func `identical pending seeks reuse one native restart but settled seeks stay explicit`() async throws {
        let engine = MPVSession(configuration: .init(additionalOptions: ["ao": "null", "vid": "no"], automaticallyPlays: false)) { _ in }
        defer { engine.close() }
        engine.load(TestPaths.multitrackMedia, playAutomatically: false, startTime: nil, generation: 3)
        try await eventually("paused audio is ready") { engine.snapshot.isPlaybackReady }

        let target = Duration.seconds(2)
        let baseline = try engine.queue.sync {
            let count = engine.lifecycleDiagnostics.seekCommands
            // Every request reaches the session before it drains the native restart.
            for _ in 0 ..< 16 {
                try #require(engine.requestSeek(.absolute(target), precision: .exact))
            }
            #expect(engine.seeks.queued == nil)
            return count
        }
        try await eventually("the original native command settles") {
            engine.queue.sync {
                engine.seeks.inFlight == nil && engine.seeks.queued == nil && abs(engine.lastPosition.seconds - 2) < 0.1
            }
        }
        try engine.queue.sync {
            #expect(engine.lifecycleDiagnostics.seekCommands == baseline + 1)
            try #require(engine.requestSeek(.absolute(target), precision: .exact))
            #expect(engine.lifecycleDiagnostics.seekCommands == baseline + 2)
        }
    }

    @Test
    func `keyframe seeks report the decoded destination across a long GOP`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mkv"), at: .seconds(2))
        let player = fixture.player
        // The fixture contains keyframes at zero and ten seconds.
        let forward = try await player.seekAndWait(by: .seconds(4), precision: .keyframes)
        #expect(forward.target == .seconds(6))
        #expect(abs(forward.position.seconds - 10) < 0.2)

        let backward = try await player.seekAndWait(by: .seconds(-4), precision: .keyframes)
        #expect(abs(backward.target.seconds - 6) < 0.2)
        #expect(abs(backward.position.seconds) < 0.2)

        _ = try await player.seekAndWait(to: .seconds(2))
        player.seek(by: .seconds(4), precision: .keyframes)
        try await eventually("unawaited forward seek reaches the same keyframe") {
            abs(player.position.seconds - forward.position.seconds) < 0.2
        }

        let exact = try await player.seekAndWait(to: .seconds(6))
        #expect(abs(exact.position.seconds - 6) < 0.2)
        let relativeSeek: (Duration, Duration) async throws -> MPVSeekResult = player.seekAndWait(by:timeout:)
        let relative = try await relativeSeek(.seconds(1), .seconds(8))
        #expect(abs(relative.target.seconds - 7) < 0.2)
        #expect(abs(relative.position.seconds - 7) < 0.2)
        #expect(player.isPaused && player.lastError == nil)

        _ = try await player.seekAndWait(to: .seconds(10))
        let last = try await player.seekAndWait(by: .seconds(1), precision: .keyframes)
        #expect(abs(last.target.seconds - 11) < 0.2)
        #expect(last.position >= .seconds(10) && last.position <= player.duration)
    }

    @Test(arguments: [false, true])
    func `rapid loaded seeks use the latest precision and relative direction`(forward: Bool) async throws {
        let engine = MPVSession(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false)) { _ in }
        defer { engine.shutdownSynchronously() }
        let layer = AVSampleBufferDisplayLayer()
        engine.attach(to: .init(
            layerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque())),
            layerOwner: layer,
            drawableWidth: 64,
            drawableHeight: 36,
            usesExtendedDynamicRange: false,
            displaySupportsExtendedDynamicRange: false,
            outputHeadroom: 1
        ))
        try engine.load(TestPaths.testMedia("video-h264-long-gop.mkv"), playAutomatically: false, startTime: .seconds(1), generation: 1)
        try await eventually("loaded seek source is paused and ready") {
            engine.queue.sync { engine.isFileLoaded && engine.hasPlaybackStarted }
        }

        // Both requests enter the queue before mpv can deliver either restart.
        engine.queue.suspend()
        engine.seek(to: .seconds(forward ? 2 : 10))
        engine.seek(by: .seconds(forward ? 4 : -4), precision: .keyframes)
        engine.queue.resume()

        try await eventually("the last command lands at the directional keyframe") {
            engine.queue.sync {
                engine.seeks.inFlight == nil && engine.seeks.queued == nil && abs(engine.lastPosition.seconds - (forward ? 10 : 0)) < 0.2
            }
        }
    }

    @Test(arguments: [false, true])
    func `deferred relative seek retains its direction and original timeline target`(supersedesSeek: Bool) async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
        let start = Duration.seconds(supersedesSeek ? 11 : 2)
        try player.load(TestPaths.testMedia("video-h264-long-gop.mkv"), playAutomatically: false, startTime: start)
        let previous: Task<MPVSeekResult, any Error>? = supersedesSeek ? Task {
            try await player.seekAndWait(to: .seconds(2))
        } : nil
        if previous != nil {
            await Task.yield()
            _ = await player.lifecycleDiagnostics()
        }
        let request = Task {
            try await player.seekAndWait(by: .seconds(4), precision: .keyframes)
        }
        await Task.yield()
        _ = await player.lifecycleDiagnostics()
        let fixture = PlaybackFixture(player: player)
        defer { fixture.close() }

        let result = try await request.value
        if let previous {
            await #expect(throws: CancellationError.self) { try await previous.value }
        }
        #expect(result.target == .seconds(6))
        #expect(abs(result.position.seconds - 10) < 0.2)
    }

    @Test(arguments: [MPVSeekPrecision.exact, .keyframes])
    func `deferred seek completes when its surface attaches`(precision: MPVSeekPrecision) async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))

        let target = Duration.seconds(11.5)
        try player.load(TestPaths.testMedia("video-h264-long-gop.mkv"), playAutomatically: false)
        let request = Task {
            try await player.seekAndWait(to: target, precision: precision)
        }
        // Fence native submission before the renderer becomes available.
        await Task.yield()
        _ = await player.lifecycleDiagnostics()
        let fixture = PlaybackFixture(player: player)
        defer {
            fixture.close()
        }

        let result = try await request.value

        let expectedPosition = precision == .exact ? target.seconds : 10
        #expect(abs(result.position.seconds - expectedPosition) < 0.2)
        #expect(result.target == target)
    }

    @Test(arguments: ["superseded", "cancel", "stop", "replace", "timeout", "overflow"])
    func `pending seeks terminate for lifecycle changes and deadlines`(action: String) async throws {
        let session = MPVSession(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false)) { _ in }
        defer {
            session.close()
        }

        session.load(TestPaths.multitrackMedia, playAutomatically: false, startTime: nil, generation: 1)
        let task = Task {
            try await session.seekAndWait(to: .seconds(6), timeout: action == "timeout" ? .milliseconds(100) : .seconds(8))
        }
        try await eventually("seek is awaiting source readiness") {
            session.queue.sync { session.seeks.waiter != nil }
        }

        var replacement: Task<MPVSeekResult, any Error>?
        switch action {
        case "superseded":
            replacement = Task {
                try await session.seekAndWait(to: .seconds(3))
            }

        case "overflow":
            session.queue.sync {
                var event = mpv_event()
                event.event_id = MPV_EVENT_QUEUE_OVERFLOW
                session.handleEvent(event)
            }

        case "cancel":
            task.cancel()

        case "stop":
            session.stop()

        case "replace":
            session.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 2)

        default:
            break
        }
        do {
            _ = try await task.value

            Issue.record("Pending seek unexpectedly succeeded")
        } catch is CancellationError {
            #expect(action != "timeout" && action != "overflow")
        } catch {
            #expect(
                (action == "timeout" && (error as? MPVPlayerError) == .seekTimedOut)
                    || (action == "overflow" && (error as? MPVPlayerError) == .eventQueueOverflow)
            )
        }
        if let replacement {
            #expect(session.queue.sync { session.seeks.waiter?.destination.position == .seconds(3) })

            replacement.cancel()
            _ = try? await replacement.value
        }

        #expect(session.queue.sync { session.seeks.pendingDestination() == nil })
        if ["cancel", "timeout", "superseded"].contains(action) {
            session.disableTrack(.video)
            try await eventually("audio starts at the original position after the unsent seek is withdrawn") {
                let snapshot = session.snapshot
                return snapshot.isPlaybackReady && snapshot.isPaused && snapshot.position < .milliseconds(200)
            }
            #expect(session.queue.sync { session.lifecycleDiagnostics.seekCommands == 0 })
        }
    }

    @Test(arguments: ["property", "set", "cycle-values"])
    func `accepted timeline properties supersede queued typed seeks without persisting a new start position`(write: String) async throws {
        let session = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "vid": "no"],
            automaticallyPlays: false
        )) { _ in }
        defer { session.close() }
        session.load(TestPaths.multitrackMedia, playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("headless audio is ready") { session.snapshot.isPlaybackReady }

        // Keep the first restart queued until all three operations have been accepted.
        do {
            session.eventDrainSource.suspend()
            defer { session.eventDrainSource.resume() }
            session.seek(to: .seconds(2))
            session.seek(to: .seconds(4))
            try #require(session.queue.sync { session.seeks.queued?.position == .seconds(4) })
            switch write {
            case "set":
                session.performCommand("set", arguments: ["playback-time", "8"])
            case "cycle-values":
                session.performCommand("cycle-values", arguments: ["!reverse", "time-pos", "8"])
            default:
                session.performPropertySet("time-pos", value: "8")
            }
            session.queue.sync {
                #expect(session.seeks.pendingDestination() == nil)
                #expect(session.desiredProperties["time-pos"] == nil)
                #expect(!session.commandMutatedOptions.contains("playback-time"))
                #expect(!session.commandMutatedOptions.contains("!reverse"))
            }
        }
        try await eventually("the most recent timeline write wins") {
            session.queue.sync { !session.isSeeking && abs(session.lastPosition.seconds - 8) < 0.1 }
        }
        #expect(session.snapshot.error == nil)
    }

    @Test(arguments: [false, true])
    func `a cached pipe accepts seeks inside the retained range and rejects targets outside it`(duringLoad: Bool) async throws {
        let session = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "cache": "yes", "demuxer-seekable-cache": "yes"],
            automaticallyPlays: false
        )) { _ in }
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let writer = pipe.fileHandleForWriting
        defer {
            try? writer.close()
            session.close()
            try? reader.close()
        }

        let media = try Data(contentsOf: TestPaths.testMedia("codecs-aac-lc.aac"))
        let url = try #require(URL(string: "ffmpeg://pipe:\(reader.fileDescriptor)"))
        let target = Duration.milliseconds(300)
        session.load(url, playAutomatically: false, startTime: nil, generation: 1)
        if duringLoad {
            session.seek(to: target)
            try #require(session.queue.sync { session.seeks.queued?.position == target })
        }
        try writer.write(contentsOf: media)
        try writer.close()
        try await eventually("the unseekable pipe reports a cached range") {
            let snapshot = session.snapshot
            return snapshot.isPlaybackReady && snapshot.buffer.seekableRanges.contains { $0.contains(target) }
        }
        #expect(!session.snapshot.isSeekable)
        if !duringLoad {
            try session.queue.sync {
                let before = session.lifecycleDiagnostics.engineActivity.propertyReads
                try #require(session.requestSeek(.absolute(target), precision: .exact))
                #expect(session.lifecycleDiagnostics.engineActivity.propertyReads - before == 1)
            }
        }
        try await eventually("the paused pipe moves within the cached range") {
            abs(session.snapshot.position.seconds - target.seconds) < 0.05
        }
        await #expect(throws: MPVPlayerError.seekUnavailable) { try await session.seekAndWait(to: .seconds(40)) }
        let result = try await session.seekAndWait(to: .milliseconds(600))
        #expect(abs(result.position.seconds - 0.6) < 0.05)
        #expect(session.queue.sync { session.lifecycleDiagnostics.seekCommands == 2 && session.seeks.pendingDestination() == nil })
    }

    @Test(arguments: [false, true], [MPVSeekPrecision.exact, .keyframes])
    func `unseekable media rejects seeks during discovery and after playback is ready`(
        awaitsResult: Bool,
        precision: MPVSeekPrecision
    ) async throws {
        let session = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "cache": "no"],
            automaticallyPlays: false
        )) { _ in }
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let writer = pipe.fileHandleForWriting
        defer {
            try? writer.close()
            session.close()
            try? reader.close()
        }

        let media = try Data(contentsOf: TestPaths.testMedia("codecs-aac-lc.aac"))
        let url = try #require(URL(string: "ffmpeg://pipe:\(reader.fileDescriptor)"))
        session.load(url, playAutomatically: false, startTime: nil, generation: 1)
        let pending: Task<MPVSeekResult, any Error>?
        if awaitsResult {
            pending = Task { try await session.seekAndWait(to: .milliseconds(300), precision: precision) }
        } else {
            pending = nil
            session.seek(to: .milliseconds(300), precision: precision)
        }
        defer { pending?.cancel() }
        try await eventually("the seek is queued before the pipe supplies its media") {
            session.queue.sync { session.seeks.queued?.position == .milliseconds(300) }
        }
        await #expect(throws: MPVPlayerError.seekTimedOut) {
            try await session.seekAndWait(to: .milliseconds(700), timeout: .zero)
        }
        try writer.write(contentsOf: media)
        try writer.close()

        if let pending {
            await #expect(throws: MPVPlayerError.seekUnavailable) { try await pending.value }
        }
        try await eventually("the unseekable audio is ready") { session.snapshot.isPlaybackReady }
        #expect(!session.snapshot.isSeekable && session.snapshot.isPaused)
        await #expect(throws: MPVPlayerError.seekUnavailable) { try await session.seekAndWait(to: .milliseconds(300)) }
        session.seek(to: .seconds(40), precision: precision)
        session.seek(by: .milliseconds(100), precision: precision)
        #expect(session.queue.sync { session.seeks.pendingDestination() == nil && session.lifecycleDiagnostics.seekCommands == 0 })
    }

    @Test
    func `awaited seeking without a source fails explicitly`() async {
        let player = MPVPlayer()

        await #expect(throws: MPVPlayerError.seekUnavailable) {
            try await player.seekAndWait(to: .seconds(1))
        }
    }
}
