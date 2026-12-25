import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVAdaptiveHTTPTests {

    @Test(arguments: [false, true], [false, true])
    func `cache mutations retain their scope across adaptive loads and replay`(raw: Bool, local: Bool) async throws {
        let name = "audio.mka"
        let data = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [name: data], entityTag: "\"audio\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(name)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 1_048_576, concurrency: .adaptive())
        let engine = MPVSession(configuration: .init(additionalOptions: ["ao": "null"])) { _ in }
        defer { engine.close() }
        for item in [source, source, MPVMediaSource(data: data, filename: name), source] {
            let load = try engine.send(.loadSource(item, playAutomatically: false))
            try await eventually("paused source is ready") {
                engine.snapshot.generation == load.generation && engine.snapshot.isPlaybackReady
            }
            let expected = load.generation == 1 || local ? (item == source ? "yes" : "auto") : "no"
            #expect(engine.queue.sync { engine.getString("options/cache") } == expected)
            if load.generation == 1 {
                let property = local ? "file-local-options/cache" : "cache"
                if raw {
                    try engine.send(.executeCommand("set", arguments: [property, "no"]))
                } else {
                    try engine.send(.setProperty(property, to: "no"))
                }
                #expect(engine.queue.sync { engine.getString("options/cache") } == "no")
            }
        }
        try engine.send(.stop)
        try engine.send(.play)
        try await eventually("fresh reader is playing") { engine.snapshot.isPlaybackReady && engine.snapshot.state == .playing }
        #expect(engine.queue.sync { engine.getString("options/cache") } == (local ? "yes" : "no"))
        #expect(engine.snapshot.error == nil)
    }

    @Test(arguments: [MPVCacheConfiguration.Mode.automatic, .enabled, .disabled])
    func `adaptive cache defaults are file local and preserve start times`(mode: MPVCacheConfiguration.Mode) async throws {
        let data = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: ["audio.mka": data], entityTag: "\"audio\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent("audio.mka")
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 1_048_576, concurrency: .adaptive())
        let engine = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            cache: .init(mode: mode, maximumAdaptiveReadAhead: .seconds(30), adaptsHLSBitrate: true)
        )) { _ in }
        defer { engine.shutdownSynchronously() }
        for generation in UInt64(1) ... 2 {
            let current = generation == 1 ? source : MPVMediaSource(data: data, filename: "audio.mka")
            engine.load(current, playAutomatically: false, startTime: .seconds(1), generation: generation)
            try await eventually("paused source opens at the requested position") {
                engine.queue.sync {
                    engine.currentGeneration == generation && engine.hasPlaybackStarted && abs(engine.lastPosition.seconds - 1) < 0.1
                }
            }
            engine.queue.sync {
                let expected = generation == 1 && mode == .automatic ? "yes" : mode.rawValue
                #expect(engine.getString("options/cache") == expected)
                #expect((engine.latestSnapshot.buffer.httpRanges != nil) == (generation == 1))
            }
        }
    }

    @Test
    func `per-request throttling increases throughput without reloading and network changes reset the reader`() async throws {
        let fixture = try await HTTPPlaybackFixture(bandwidth: .perRequest(201_000))
        defer { fixture.stop() }
        let player = fixture.player
        let network = MPVHTTPNetworkPolicy(maximumConcurrentRequests: 4)
        try await fixture.load(.adaptive(network: network))
        var limits = Set<Int>()
        var firstTrial: Duration?
        try await eventually("four requests restore playback", timeout: .seconds(22)) {
            try #require(player.state.error == nil)
            if let status = player.bufferStatus.httpRanges {
                limits.insert(status.requestLimit)
                if firstTrial == nil, status.requestLimit > 1 {
                    firstTrial = player.position
                }
                return status.requestLimit == 4 && status.downloadBytesPerSecond > 518_000 &&
                    player.state == .playing && player.bufferStatus.bufferedDurationAhead > .seconds(1)
            }
            return false
        }
        #expect(limits == [1, 2, 4])
        // The initial cache wait supplied a full rate sample before playback.
        #expect(try #require(firstTrial) < .seconds(1))
        #expect(fixture.server.traffic.peakRequests == 4)
        let position = player.position
        network.update(maximumConcurrentRequests: 1)
        try await eventually("the host cap takes effect without reopening") {
            player.bufferStatus.httpRanges?.requestLimit == 1 && player.position > position && fixture.server.traffic.activeRequests <= 1
        }
        #expect(fixture.server.requestCount("start") == 1)
    }

    @Test
    func `healthy playback absorbs a temporary dip and adapts to sustained degradation`() async throws {
        let fixture = try await HTTPPlaybackFixture(bandwidth: .perRequest(800_000), seconds: 60)
        defer { fixture.stop() }
        let player = fixture.player
        let policy = MPVHTTPNetworkPolicy(maximumConcurrentRequests: 4)
        try await fixture.load(.adaptive(network: policy))
        try await eventually("healthy playback builds headroom", timeout: .seconds(8)) {
            player.position > .seconds(2) && player.bufferStatus.bufferedDurationAhead >= .seconds(2)
        }
        fixture.server.setBandwidth(.perRequest(150_000))
        let before = player.position
        try await eventually("the buffer covers a short dip") { player.position > before + .milliseconds(400) }
        fixture.server.setBandwidth(.perRequest(800_000))
        try await eventually("the original rate restores the buffer") { player.position >= before + .seconds(2) }
        #expect(fixture.server.traffic.peakRequests == 1)
        let stalls = player.playbackDiagnostics.stalls.cache.count
        #expect(stalls == 0)
        fixture.server.setBandwidth(.perRequest(205_000))
        try await eventually("persistent pressure widens the request window", timeout: .seconds(12)) {
            fixture.server.traffic.activeRequests >= 2
        }
        fixture.server.setBandwidth(.perRequest(1_500_000))
        try await eventually("the buffer recovers on the same source", timeout: .seconds(8)) {
            player.state == .playing && player.bufferStatus.bufferedDurationAhead >= .seconds(5)
        }
        #expect(fixture.server.requestCount("start") == 1)
    }

    @Test
    func `seek and replacement retire outstanding ranges`() async throws {
        let fixture = try await HTTPPlaybackFixture(bandwidth: .perRequest(225_000))
        defer { fixture.stop() }
        let player = fixture.player
        try await fixture.load(.adaptive(network: .init(maximumConcurrentRequests: 4)))
        try await eventually("parallel downloads are active", timeout: .seconds(15)) {
            fixture.server.traffic.activeRequests >= 2
        }
        fixture.server.setBandwidth(.perRequest(900_000))
        player.seek(to: .seconds(20))
        try await eventually("the new cursor is playing", timeout: .seconds(8)) {
            player.position >= .seconds(19.9) && player.state == .playing
        }
        #expect(fixture.server.requestCount("start") == 1)
        fixture.server.holdResponse(HTTPPlaybackFixture.filename)
        defer { fixture.server.releaseHeldResponse() }
        try await eventually("an old source transfer is held") { fixture.server.heldResponseCount > 0 }
        player.load(MPVMediaSource(data: Data(count: HTTPPlaybackFixture.bytesPerSecond * 5), filename: "replacement.raw"))
        try await eventually("replacement opens independently and cancels the old reader") {
            fixture.server.heldResponseCount == 0 && fixture.server.traffic.activeRequests == 0 &&
                player.state == .playing && player.position < .seconds(5) && player.bufferStatus.httpRanges == nil
        }
    }

    @Test
    func `a shared cap rolls back an unproductive probe`() async throws {
        let fixture = try await HTTPPlaybackFixture(bandwidth: .shared(245_000))
        defer { fixture.stop() }
        let policy = MPVHTTPNetworkPolicy(maximumConcurrentRequests: 8)
        try await fixture.load(.adaptive(maximum: 8, network: policy))
        try await eventually("the trial has been rolled back", timeout: .seconds(18)) {
            let status = fixture.player.bufferStatus.httpRanges
            return status?.reason == .noImprovement && status?.requestLimit == 1
        }
        #expect(fixture.server.traffic.peakRequests == 2)
    }
}
