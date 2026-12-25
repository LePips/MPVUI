import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit), .serialized)
@MainActor
struct MPVPlaybackEventTests {

    @Test
    func `presentation barriers drain ordered bursts even after close`() async {
        var positions: [Duration] = []
        var stopped = false
        let engine = MPVSession(configuration: .init()) { emission in
            switch emission.update {
            case .timing:
                positions.append(emission.snapshot.position)
            case .state(.stopped):
                stopped = true
            default:
                break
            }
        }
        let ticks = (1 ... 256).map { Duration.milliseconds($0) }
        func enqueue(_ values: ArraySlice<Duration>) {
            engine.queue.sync {
                for position in values {
                    engine.publish(.timing(position: position, duration: .seconds(1), isSeekable: true))
                }
            }
        }

        enqueue(ticks.prefix(128))
        await engine.synchronizeUpdates()
        #expect(positions == Array(ticks.prefix(128)))
        #expect(!stopped)

        enqueue(ticks.suffix(128))
        engine.close()
        await engine.synchronizeUpdates()
        #expect(positions == ticks)
        #expect(stopped)
    }

    @Test
    func `timeline updates reuse capabilities and keep replay and subsequent media events current`() async {
        let broadcaster = MPVPlaybackEventBroadcaster()
        var snapshot = MPVSessionSnapshot()
        var evaluations = 0
        func features() -> MPVVideoFeatureCapabilities {
            evaluations += 1
            return snapshot.videoFeatureCapabilities
        }
        func apply(_ update: MPVEngineUpdate) {
            snapshot.apply(update)
            broadcaster.update(snapshot, after: update, features: features())
        }

        // A timing update can be the first emission after a load.
        apply(.timing(position: .zero, duration: .seconds(20), isSeekable: true))
        let events = broadcaster.subscribe()
        let timing = broadcaster.subscribeToTiming()
        apply(.timing(position: .seconds(3), duration: .seconds(22), isSeekable: true))
        apply(.buffer(.init(bytesAhead: 4096)))
        apply(.frameRate(24))
        apply(.diagnostics(.init()))
        apply(.videoFrame(true))
        apply(.color(.unknown))
        apply(.textSubtitles(.init(regions: [.init(text: "hello")])))
        #expect(evaluations == 1)
        var replay = broadcaster.subscribe().makeAsyncIterator()
        guard case let .snapshot(value) = await replay.next()?.change else {
            Issue.record("Missing timeline replay")
            return
        }

        #expect(value.position == .seconds(3) && value.buffer.bytesAhead == 4096)
        #expect(value.hasPlaybackFrame && value.subtitles.regions.first?.text == "hello")
        #expect(value.mediaInformation.duration == .seconds(22) && value.mediaInformation.framesPerSecond == 24)
        var ticks = timing.makeAsyncIterator()
        #expect(await ticks.next() == MPVPlaybackTiming(snapshot: snapshot))

        apply(.media(.init(tracks: [.init(id: 1, type: .video)])))
        #expect(evaluations == 2)
        broadcaster.terminate()
        var changes = events.makeAsyncIterator()
        _ = await changes.next()
        guard case .mediaInformationChanged = await changes.next()?.change,
              case .videoFeaturesChanged = await changes.next()?.change
        else {
            Issue.record("Expected the track and capability changes in order")
            return
        }

        #expect(await changes.next() == nil)

        snapshot.generation += 1
        broadcaster.reset(snapshot)
        apply(.frameRate(30))
        #expect(evaluations == 3)
    }

    @Test
    func `timing reports seeks and paused cache changes once each`() async {
        let broadcaster = MPVPlaybackEventBroadcaster()
        var snapshot = MPVSessionSnapshot()
        snapshot.state = .paused
        snapshot.position = .seconds(3)
        broadcaster.reset(snapshot)
        var ticks = broadcaster.subscribeToTiming().makeAsyncIterator()
        #expect(await ticks.next()?.position == .seconds(3))

        snapshot.buffer = .init(bytesAhead: 123)
        broadcaster.update(snapshot, after: .buffer(snapshot.buffer), features: snapshot.videoFeatureCapabilities)
        #expect(await ticks.next()?.buffer.bytesAhead == 123)
        snapshot.position = .seconds(1)
        let tick = MPVEngineUpdate.timing(position: snapshot.position, duration: .zero, isSeekable: false)
        broadcaster.update(snapshot, after: tick, features: snapshot.videoFeatureCapabilities)
        #expect(await ticks.next()?.position == .seconds(1))
        snapshot.duration = .seconds(9)
        broadcaster.update(
            snapshot,
            after: .timing(position: snapshot.position, duration: snapshot.duration, isSeekable: false),
            features: snapshot.videoFeatureCapabilities
        )
        #expect(await ticks.next()?.duration == .seconds(9))
        snapshot.isSeekable = true
        let seekable = MPVEngineUpdate.timing(position: snapshot.position, duration: snapshot.duration, isSeekable: true)
        broadcaster.update(snapshot, after: seekable, features: snapshot.videoFeatureCapabilities)
        #expect(await ticks.next()?.isSeekable == true)
        broadcaster.update(snapshot, after: seekable, features: snapshot.videoFeatureCapabilities)
        broadcaster.terminate()
        #expect(await ticks.next() == nil)
    }

    @Test
    func `slow timing consumers coalesce without losing lifecycle transitions`() async {
        let broadcaster = MPVPlaybackEventBroadcaster()
        let events = broadcaster.subscribe()
        let timing = broadcaster.subscribeToTiming()
        var snapshot = MPVSessionSnapshot()
        snapshot.generation = 4
        snapshot.duration = .seconds(100)
        snapshot.state = .loading
        broadcaster.reset(snapshot)
        snapshot.state = .paused
        snapshot.isPlaybackReady = true
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        for index in 1 ... 1000 {
            snapshot.position = .milliseconds(index)
            broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        }
        snapshot.state = .ended
        snapshot.isPlaybackReady = false
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        snapshot.state = .failed(.seekUnavailable)
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        broadcaster.publish(.error(.seekUnavailable, fatal: true))
        broadcaster.terminate()

        var states: [MPVPlaybackState] = []
        var readiness: [Bool] = []
        var errors = 0
        var count = 0

        for await event in events {
            count += 1
            switch event.change {
            case let .stateChanged(state):
                states.append(state)
            case let .readinessChanged(ready):
                readiness.append(ready)
            case .error:
                errors += 1
            default:
                break
            }
        }

        #expect(states == [.paused, .ended, .failed(.seekUnavailable)])
        #expect(readiness == [true, false])
        #expect(errors == 1 && count < 12)

        var ticks: [MPVPlaybackTiming] = []

        for await tick in timing {
            ticks.append(tick)
        }

        #expect(ticks.count == 1 && ticks[0].position == .seconds(1) && ticks[0].generation == 4)
    }

    @Test
    func `play pause intent is delivered even when buffering masks the transport state`() async {
        let broadcaster = MPVPlaybackEventBroadcaster()
        var snapshot = MPVSessionSnapshot()
        snapshot.state = .buffering
        broadcaster.reset(snapshot)
        let events = broadcaster.subscribe()
        snapshot.isPaused = false
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        snapshot.isPaused = true
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        broadcaster.terminate()
        var pauses: [Bool] = []

        for await event in events {
            if case let .pauseChanged(paused) = event.change {
                pauses.append(paused)
            }
        }

        #expect(pauses == [false, true])
    }

    @Test
    func `subscriptions finish without retaining the player`() async throws {
        var player: MPVPlayer? = MPVPlayer()
        weak var owner: MPVPlayer?
        owner = player
        let events = try #require(player?.makeEventStream())
        let timing = try #require(player?.makeTimingStream())
        player = nil

        #expect(owner == nil)

        var count = 0

        for await _ in events {
            count += 1
        }

        #expect(count == 1)

        count = 0
        for await _ in timing {
            count += 1
        }

        #expect(count == 1)
    }

    @Test
    func `late subscribers get current state without a false feature change on the next tick`() async {
        let broadcaster = MPVPlaybackEventBroadcaster()
        var snapshot = MPVSessionSnapshot()
        snapshot.state = .playing
        snapshot.position = .seconds(1)
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        let events = broadcaster.subscribe()
        let timing = broadcaster.subscribeToTiming()
        snapshot.position = .seconds(2)
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        broadcaster.terminate()

        var iterator = events.makeAsyncIterator()
        guard case let .snapshot(initial) = await iterator.next()?.change else {
            Issue.record("Missing replay")
            return
        }

        #expect(initial.state == .playing && initial.position == .seconds(1))
        #expect(await iterator.next() == nil)
        var ticks = timing.makeAsyncIterator()
        #expect(await ticks.next()?.position == .seconds(2))
    }

    @Test
    func `subscriptions reflect player settings before the next engine update`() async {
        let player = MPVPlayer()
        player.setMuted(true)
        player.setVolume(37)
        player.setPlaybackRate(1.5)
        player.setDiagnosticsEnabled(true)
        player.setTextSubtitleInterceptionEnabled(true)
        var iterator = player.makeEventStream().makeAsyncIterator()
        guard case let .snapshot(snapshot) = await iterator.next()?.change else {
            Issue.record("Missing replay")
            return
        }

        #expect(snapshot.isMuted)
        #expect(snapshot.volume == 37)
        #expect(snapshot.playbackRate == 1.5)
        #expect(snapshot.isDiagnosticsEnabled)
        #expect(snapshot.interceptsTextSubtitles)
    }

    @Test
    func `disabling interception clears the replayed cue immediately`() async {
        let player = MPVPlayer()
        player.setTextSubtitleInterceptionEnabled(true)
        var snapshot = MPVSessionSnapshot()
        snapshot.interceptsTextSubtitles = true
        snapshot.subtitles = .init(regions: [.init(text: "previous cue")])
        player.apply(.init(generation: player.generation, update: .textSubtitles(snapshot.subtitles), snapshot: snapshot))
        player.setTextSubtitleInterceptionEnabled(false)
        var iterator = player.makeEventStream().makeAsyncIterator()
        guard case let .snapshot(replay) = await iterator.next()?.change else {
            Issue.record("Missing replay")
            return
        }

        #expect(!replay.interceptsTextSubtitles)
        #expect(replay.subtitles.isEmpty)
    }

    @Test
    func `stopping from a log handler keeps the stopped generation in both streams`() async {
        let player = MPVPlayer()
        player.logHandler = { [weak player] _ in player?.stop() }
        let log = MPVLogMessage(prefix: "decoder", level: .warning, message: "Output unavailable")
        player.apply(.init(generation: player.generation, update: .log(log), snapshot: .init()))

        var events = player.makeEventStream().makeAsyncIterator()
        var timing = player.makeTimingStream().makeAsyncIterator()
        let replay = await events.next()
        let tick = await timing.next()
        #expect(player.state == .stopped)
        #expect(replay?.generation == player.generation)
        #expect(tick?.generation == player.generation)
        guard case let .snapshot(snapshot) = replay?.change else {
            Issue.record("Missing stopped snapshot")
            return
        }

        #expect(snapshot.state == .stopped)
    }

    @Test(arguments: [true, false])
    func `global errors apply to the current generation without restoring the previous source`(fatal: Bool) async {
        let player = MPVPlayer()
        var previous = MPVSessionSnapshot()
        previous.state = .playing
        previous.isPlaybackReady = true
        previous.position = .seconds(12)
        previous.mediaInformation = .init(title: "Previous item")
        let update = MPVEngineUpdate.error(.clientUnavailable, fatal: fatal)
        previous.apply(update)
        player.stop()
        player.apply(.init(generation: nil, update: update, snapshot: previous))

        var events = player.makeEventStream().makeAsyncIterator()
        let replay = await events.next()
        guard case let .snapshot(snapshot) = replay?.change else {
            Issue.record("Missing playback snapshot")
            return
        }

        #expect(replay?.generation == player.generation)
        #expect(snapshot.state == (fatal ? .failed(.clientUnavailable) : .stopped))
        #expect(snapshot.error == .clientUnavailable)
        #expect(snapshot.position == .zero)
        #expect(snapshot.mediaInformation == .empty)
        #expect(!player.isPlaybackReady)
    }

    @Test
    func `stale emissions cannot change readiness or emit operation results after stop`() async {
        let player = MPVPlayer()
        let generation = player.generation
        player.apply(.init(generation: generation, update: .buffer(.init(waitReasons: .cache)), snapshot: .init()))
        #expect(player.bufferStatus.waitReasons == .cache)
        player.stop()
        #expect(player.bufferStatus == .empty)
        var snapshot = MPVSessionSnapshot()
        snapshot.generation = generation
        snapshot.isPlaybackReady = true
        snapshot.state = .playing
        player.apply(.init(generation: generation, update: .playbackReady(true), snapshot: snapshot))

        #expect(player.generation != generation)
        #expect(!player.isPlaybackReady && player.state == .stopped)

        var iterator = player.makeEventStream().makeAsyncIterator()
        let initial = await iterator.next()

        #expect(initial?.generation == player.generation)

        guard case let .snapshot(value) = initial?.change else {
            Issue.record("Missing initial snapshot")

            return
        }

        #expect(!value.isPlaybackReady)
    }
}
