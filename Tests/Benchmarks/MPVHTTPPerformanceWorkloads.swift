#if os(macOS)
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

/// Compare complete plays so a stalled policy cannot save traffic by playing less media.
@MainActor
enum MPVHTTPPerformanceWorkloads {

    private static let seconds = 12

    static func measure(repetitions: Int) async throws -> [[String: Any]] {
        let policies: [(String, MPVHTTPConcurrency, Int64)] = [
            ("sequential", .sequential, 4_194_304),
            ("fixed4", .fixed(4), 4_194_304),
            ("adaptive", .adaptive(network: .init(maximumConcurrentRequests: 4)), 4_194_304),
            ("sequential_256k", .sequential, 262_144),
            ("fixed4_256k", .fixed(4), 262_144),
        ]
        let links: [(String, LoopbackMediaServer.Bandwidth)] = [
            ("fast", .perRequest(3_000_000)),
            ("limited", .perRequest(201_000)),
            ("shared", .shared(245_000)),
        ]
        let metrics = [
            ("startupSeconds", "seconds", "lower"),
            ("playbackSeconds", "seconds", "lower"),
            ("rebufferCount", "count", "lower"),
            ("rebufferSeconds", "seconds", "lower"),
            ("effectiveBytesPerSecond", "bytes/s", "higher"),
            ("secondHalfBytesPerSecond", "bytes/s", "higher"),
            ("requests", "count", "lower"),
            ("peakRequests", "count", "neutral"),
            ("residentPeakBytes", "bytes", "lower"),
            ("downloadedBytes", "bytes", "lower"),
        ]
        var workloads: [[String: Any]] = []
        for (link, bandwidth) in links {
            let selected = Array(policies.prefix(link == "limited" ? 5 : 3))
            var samples: [String: [[String: Double]]] = [:]
            for repetition in 0 ..< repetitions {
                for (id, policy, bytes) in repetition.isMultiple(of: 2) ? selected : Array(selected.reversed()) {
                    try await samples[id, default: []].append(sample(bandwidth, policy: policy, cacheBytes: bytes))
                }
            }
            for (id, _, bytes) in selected {
                var results: [String: Any] = [:]
                for (name, unit, direction) in metrics {
                    results[name] = ["unit": unit, "direction": direction, "samples": samples[id, default: []].compactMap { $0[name] }]
                }
                workloads.append([
                    "id": "http_\(link)_\(id)",
                    "parameters": [
                        "bandwidth": String(describing: bandwidth),
                        "diskBytes": bytes,
                        "mediaSeconds": seconds,
                        "pcmBytesPerSecond": HTTPPlaybackFixture.bytesPerSecond,
                        "scope": "Loopback HTTP/1.1, null audio output. Process RSS includes the server. Body bytes exclude headers and probe.",
                    ],
                    "metrics": results,
                ])
            }
        }
        return workloads
    }

    private static func sample(
        _ bandwidth: LoopbackMediaServer.Bandwidth,
        policy: MPVHTTPConcurrency,
        cacheBytes: Int64
    ) async throws -> [String: Double] {
        let fixture = try await HTTPPlaybackFixture(bandwidth: bandwidth, seconds: seconds, cache: .init(mode: .enabled))
        defer { fixture.stop() }
        let player = fixture.player
        let start = ContinuousClock.now
        try await fixture.load(policy, maximumBytes: cacheBytes)
        var startup: Double?
        var midpoint: (elapsed: Double, bytes: Int)?
        var downloaded: Double?
        var peak = 0.0
        var stalls = MPVPlaybackStalls()
        let mediaSize = seconds * HTTPPlaybackFixture.bytesPerSecond
        try await eventually("HTTP playback reaches EOF", timeout: .seconds(60), pollInterval: .milliseconds(20)) {
            try #require(player.state.error == nil)
            let elapsed = start.duration(to: .now).seconds
            if startup == nil, player.state == .playing {
                startup = elapsed
            }
            let bytes = fixture.server.traffic.bodyBytes
            if midpoint == nil, bytes >= mediaSize / 2 {
                midpoint = (elapsed, bytes)
            }
            if downloaded == nil, bytes >= mediaSize {
                downloaded = elapsed
            }
            peak = max(peak, residentMemoryBytes() ?? 0)
            if player.playbackDiagnostics.stalls.cache.count >= stalls.cache.count {
                stalls = player.playbackDiagnostics.stalls
            }
            return player.state == .ended
        }
        let traffic = fixture.server.traffic
        let finish = try #require(downloaded)
        let half = try #require(midpoint)
        try #require(finish > half.elapsed)
        try #require(traffic.bodyBytes == mediaSize)
        try #require(peak > 0)
        return try [
            "startupSeconds": #require(startup),
            "playbackSeconds": start.duration(to: .now).seconds,
            "rebufferCount": Double(stalls.cache.count),
            "rebufferSeconds": stalls.cache.duration.seconds,
            "effectiveBytesPerSecond": Double(mediaSize) / finish,
            "secondHalfBytesPerSecond": Double(mediaSize - half.bytes) / (finish - half.elapsed),
            "requests": Double(fixture.server.requestCount("start") + fixture.server.requestCount(HTTPPlaybackFixture.filename)),
            "peakRequests": Double(traffic.peakRequests),
            "residentPeakBytes": peak,
            "downloadedBytes": Double(traffic.bodyBytes),
        ]
    }
}
#endif
