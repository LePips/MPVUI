import Foundation
@testable import MPVCore
@testable import MPVUI

/// A seekable, constant-rate audio track exercises actual mpv packet buffering with a deterministic byte demand.
@MainActor
struct HTTPPlaybackFixture {

    static let filename = "audio.raw"
    static let bytesPerSecond = 518_000

    let server: LoopbackMediaServer
    let url: URL
    let player: MPVPlayer

    init(bandwidth: LoopbackMediaServer.Bandwidth, seconds: Int = 30, cache: MPVCacheConfiguration = .init()) async throws {
        let bytes = Data(count: seconds * Self.bytesPerSecond)
        server = try LoopbackMediaServer(
            resources: [Self.filename: bytes],
            entityTag: "\"audio\"",
            redirects: ["start": Self.filename]
        )
        server.setBandwidth(bandwidth)
        url = try await server.start().appendingPathComponent("start")
        player = MPVPlayer(configuration: .init(additionalOptions: [
            "ao": "null",
            "demuxer": "rawaudio",
            "demuxer-rawaudio-channels": "stereo",
            "demuxer-rawaudio-format": "s16le",
            "demuxer-rawaudio-rate": String(Self.bytesPerSecond / 4),
        ], cache: cache))
    }

    func load(_ concurrency: MPVHTTPConcurrency, maximumBytes: Int64 = 4 * 1024 * 1024) async throws {
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: maximumBytes, concurrency: concurrency)
        player.load(source)
    }

    func stop() {
        player.stop()
        server.stop()
    }
}
