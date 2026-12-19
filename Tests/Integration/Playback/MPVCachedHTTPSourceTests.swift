import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
struct MPVCachedHTTPSourceTests {

    private static let file = "sample.mka"
    private static let block = 1024 * 1024
    private static let smallBlock = 65536

    @Test(arguments: [0, 1, 2, 4, 8, Int.max])
    func `bounded window starts at demand and reassembles each block once`(limit: Int) async throws {
        let block = Self.smallBlock
        let bytes = media(11)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(block), maximumConcurrentRequests: limit)
        let reader = try openReader(source)
        defer { reader.cancel() }
        server.holdResponse(Self.file)
        defer { server.releaseHeldResponse() }
        let pending = Task.detached { try readAll(reader) }
        let expected = min(8, max(1, limit))
        try await eventually("all slots are active while the first read is blocked") { server.heldResponseCount == expected }
        #expect(server.requestCount(Self.file) == expected + 1)
        server.releaseHeldResponse()
        let result = try await pending.value
        #expect(result == bytes)
        let ranges = server.headerValues("Range", for: Self.file)
        #expect(ranges.count == 13)
        #expect(Set(ranges).count == 13)
        #expect(ranges.contains("bytes=\(11 * block)-\(bytes.count - 1)"))
        #expect(server.headerValues("If-Match", for: Self.file) == Array(repeating: "\"one\"", count: 12))
    }

    @Test
    func `seek reuses a prefetched block and cancels obsolete requests`() async throws {
        let block = Self.smallBlock
        let server = try LoopbackMediaServer(resources: [Self.file: media(10)], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(block), maximumConcurrentRequests: 4)
        let reader = try openReader(source)
        defer { reader.cancel() }
        server.holdResponse(Self.file, startingAt: block)
        defer { server.releaseHeldResponse() }
        #expect(try read(reader, at: 0) == Data(repeating: 0, count: 16))
        try await eventually("one held block and three following requests") {
            server.heldResponseCount == 1 && server.requestCount(Self.file) == 6
        }
        #expect(try read(reader, at: 2 * block) == Data(repeating: 2, count: 16))
        try await eventually("seek cancels obsolete prefetch") { server.heldResponseCount == 0 }
        let reusedRange = "bytes=\(2 * block)-\(3 * block - 1)"
        #expect(server.headerValues("Range", for: Self.file).filter { $0 == reusedRange }.count == 1)
        #expect(try read(reader, at: 10 * block) == Data([42, 43, 44]))
        server.releaseHeldResponse()
        #expect(try read(reader, at: block) == Data(repeating: 1, count: 16))
    }

    @Test
    func `rolling cache`() async throws {
        let block = Self.block
        var bytes = Data()
        for n in 0 ... 3 {
            bytes.append(Data(repeating: UInt8(n), count: block))
        }
        bytes.append(contentsOf: [4, 5, 6])
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(2 * block))
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(reader.byteCount == Int64(bytes.count))
        #expect(try read(reader, at: 0) == Data(repeating: 0, count: 16))
        try await eventually("next block requested ahead of the cursor") { server.requestedRange(Self.file, startingAt: block) }
        #expect(try read(reader, at: block) == Data(repeating: 1, count: 16))
        try await eventually("second prefetch") { server.requestedRange(Self.file, startingAt: 2 * block) }
        let before = server.requestCount(Self.file)
        #expect(try read(reader, at: block - 3) == Data(repeating: 0, count: 3))
        #expect(server.requestCount(Self.file) == before)
        #expect(try read(reader, at: 4 * block) == Data([4, 5, 6]))
        let after = server.requestCount(Self.file)
        #expect(try read(reader, at: 0) == Data(repeating: 0, count: 16))
        #expect(server.requestCount(Self.file) == after + 1)
    }

    @Test
    func `representation changes fail before mixing bytes`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: Data(repeating: 0, count: Self.block * 4)], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(Self.block))
        let reader = try openReader(source)
        defer { reader.cancel() }
        _ = try read(reader, at: 0)
        server.setEntityTag("\"two\"")
        #expect(throws: URLError.self) { try read(reader, at: Self.block * 3) }
    }

    @Test(arguments: [false, true], [false, true])
    func `truncated or resized responses never populate the cache`(truncated: Bool, ranges: Bool) async throws {
        let data = Data(repeating: 4, count: 65536)
        let server = try LoopbackMediaServer(
            resources: [Self.file: data],
            entityTag: "\"same\"",
            cutoffs: truncated ? [Self.file: .init(offset: 1024, resume: false)] : [:],
            versions: truncated ? [:] : [Self.file: [.init(afterRequests: [Self.file], bytes: data + Data([1]))]]
        )
        defer { server.stop() }
        if !ranges {
            server.ignoreRanges()
        }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536)
        let reader = try openReader(source)
        defer { reader.cancel() }
        for _ in 0 ..< 2 {
            let before = server.requestCount(Self.file)
            #expect(throws: URLError.self) { try read(reader, at: 0) }
            #expect(server.requestCount(Self.file) > before)
        }
    }

    @Test(arguments: [false, true])
    func `empty resources cannot enter the cache`(ranges: Bool) async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: Data()], entityTag: "\"empty\"")
        defer { server.stop() }
        if !ranges {
            server.ignoreRanges()
        }
        let url = try await server.start().appendingPathComponent(Self.file)
        await #expect(throws: URLError.self) {
            try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, maximumConcurrentRequests: 4)
        }
    }

    @Test(arguments: [nil, "W/\"old\"", "\"a\", \"b\"", "\"has space\""] as [String?])
    func `partial responses require a strong validator`(tag: String?) async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: Data([1, 2])], entityTag: tag)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        await #expect(throws: URLError.self) {
            try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(Self.block))
        }
    }

    @Test
    func `same origin redirects resolve once and retain authentication`() async throws {
        let server = try LoopbackMediaServer(
            resources: [Self.file: media(3)],
            entityTag: "\"one\"",
            authorization: "Bearer fixture",
            redirects: ["redirect": "middle", "middle": Self.file]
        )
        defer { server.stop() }
        var request = try await URLRequest(url: server.start().appendingPathComponent("redirect"))
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        let source = try await MPVMediaSource.cachedHTTP(request, maximumBytes: 65536, maximumConcurrentRequests: 4)
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(try readAll(reader) == media(3))
        #expect(server.requestCount("redirect") == 1)
        #expect(server.requestCount("middle") == 1)
        #expect(server.requestCount(Self.file) == 5)
    }

    @Test
    func `redirect to another origin drops caller credentials for the probe and ranges`() async throws {
        let destination = try LoopbackMediaServer(resources: [Self.file: media(3)], entityTag: "\"one\"", recordHeaders: true)
        defer { destination.stop() }
        let target = try await destination.start().appendingPathComponent(Self.file)
        let origin = try LoopbackMediaServer(
            authorization: "Bearer fixture",
            redirects: ["entry": target.absoluteString + "?signature=test"]
        )
        defer { origin.stop() }
        var request = try await URLRequest(url: origin.start().appendingPathComponent("entry"))
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        request.setValue("private=1", forHTTPHeaderField: "Cookie")
        request.setValue("private", forHTTPHeaderField: "X-Api-Key")
        let source = try await MPVMediaSource.cachedHTTP(request, maximumBytes: 65536, maximumConcurrentRequests: 4)
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(try readAll(reader) == media(3))
        #expect(origin.requestCount("entry") == 1)
        #expect(destination.headerValues("Range", for: Self.file).count == 5)
        for field in ["Authorization", "Cookie", "X-Api-Key"] {
            #expect(destination.headerValues(field, for: Self.file).isEmpty)
        }
        #expect(!source.url.absoluteString.contains("signature"))
    }

    @Test(arguments: ["redirect", "file:///tmp/forbidden", "http://user:password@127.0.0.1/asset"])
    func `invalid redirects and loops fail before opening a reader`(target: String) async throws {
        let server = try LoopbackMediaServer(redirects: ["redirect": target])
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent("redirect")
        await #expect(throws: URLError.self) {
            try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536)
        }
        #expect(server.requestCount("redirect") <= 6)
    }

    @Test(arguments: [false, true])
    func `ignored ranges stream once and restart only for an evicted rewind`(afterProbe: Bool) async throws {
        let bytes = media(40)
        let server = try LoopbackMediaServer(
            resources: [Self.file: bytes],
            entityTag: afterProbe ? "\"one\"" : nil,
            recordHeaders: true,
            authorization: "Bearer fixture",
            redirects: ["entry": Self.file]
        )
        defer { server.stop() }
        if !afterProbe {
            server.ignoreRanges()
        }
        var request = try await URLRequest(url: server.start().appendingPathComponent("entry"))
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        let source = try await MPVMediaSource.cachedHTTP(request, maximumBytes: 65536, maximumConcurrentRequests: 4)
        if afterProbe {
            server.ignoreRanges()
        }
        let reader = try openReader(source)
        defer { reader.cancel() }
        let actual = try readAll(reader)
        #expect(actual == bytes)
        let ranged = server.headerValues("Range", for: Self.file)
        #expect(ranged.first == "bytes=0-0")
        if !afterProbe {
            #expect(ranged.count == 1)
        }
        #expect(server.requestCount(Self.file) == ranged.count + 1)
        #expect(try read(reader, at: 40 * Self.smallBlock) == Data([42, 43, 44]))
        #expect(server.requestCount(Self.file) == ranged.count + 1)
        #expect(try read(reader, at: Self.smallBlock * 2) == Data(repeating: 2, count: 16))
        #expect(server.requestCount(Self.file) == ranged.count + 2)
        #expect(server.requestCount("entry") == 1)
    }

    @Test
    func `loss of range support after playback starts preserves the requested offset`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(16)], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, maximumConcurrentRequests: 4)
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(try read(reader, at: 0) == Data(repeating: 0, count: 16))
        try await eventually("first prefetch window") { server.requestCount(Self.file) == 6 }
        server.ignoreRanges()
        let block = Self.smallBlock
        #expect(try read(reader, at: 12 * block + 7) == Data(repeating: 12, count: 16))
        #expect(try read(reader, at: 13 * block) == Data(repeating: 13, count: 16))
        #expect(try read(reader, at: 16 * block) == Data([42, 43, 44]))
        let ranges = server.headerValues("Range", for: Self.file)
        #expect(ranges.contains("bytes=\(12 * block)-\(13 * block - 1)"))
        #expect(server.requestCount(Self.file) == ranges.count + 1)
    }

    @Test
    func `full response cannot bypass a changed validator`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(3)], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, maximumConcurrentRequests: 4)
        server.setEntityTag("\"two\"")
        server.ignoreRanges()
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(throws: URLError.self) { try read(reader, at: 3 * Self.smallBlock) }
        #expect(server.headerValues("Range", for: Self.file).count == server.requestCount(Self.file))
    }

    @Test
    func `transient failure reduces parallelism for the rest of this reader`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(20)], entityTag: "\"one\"", unavailableAttempts: [Self.file: [2]])
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, maximumConcurrentRequests: 4)
        let reader = try openReader(source)
        defer { reader.cancel() }
        for index in 0 ..< 4 {
            #expect(try read(reader, at: index * Self.smallBlock) == Data(repeating: UInt8(index), count: 16))
        }
        #expect(server.respondedWithError(503))
        server.holdResponse(Self.file)
        defer { server.releaseHeldResponse() }
        let seek = Task.detached { try read(reader, at: 12 * Self.smallBlock) }
        try await eventually("one serial read") { server.requestedRange(Self.file, startingAt: 12 * Self.smallBlock) }
        server.releaseHeldResponse()
        #expect(try await seek.value == Data(repeating: 12, count: 16))
        try await eventually("single following block prefetched") { server.requestedRange(Self.file, startingAt: 13 * Self.smallBlock) }
        #expect(!server.requestedRange(Self.file, startingAt: 14 * Self.smallBlock))
    }

    @Test
    func `transient failure on prefetch is retried when needed`() async throws {
        let data = Data(repeating: 7, count: Self.block * 2)
        let server = try LoopbackMediaServer(resources: [Self.file: data], entityTag: "\"one\"", unavailableAttempts: [Self.file: [3]])
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(Self.block))
        let reader = try openReader(source)
        defer { reader.cancel() }
        _ = try read(reader, at: 0)
        try await eventually("the speculative request fails") { server.respondedWithError(503) }
        #expect(try read(reader, at: Self.block) == Data(repeating: 7, count: 16))
        #expect(server.requestCount(Self.file) == 4)
    }

    @Test(arguments: [false, true], [false, true])
    func `cancellation releases all blocked reads`(parallel: Bool, ranges: Bool) async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(6)], entityTag: "\"one\"")
        defer { server.stop() }
        if !ranges {
            server.ignoreRanges()
        }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = if parallel {
            try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, maximumConcurrentRequests: 4)
        } else {
            try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536)
        }
        let reader = try openReader(source)
        server.holdResponse(Self.file)
        defer { server.releaseHeldResponse() }
        let pending = Task.detached { try read(reader, at: 0) }
        try await eventually("data reads are blocked") { server.heldResponseCount == (ranges && parallel ? 4 : 1) }
        reader.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        try await eventually("all transfers closed") { server.heldResponseCount == 0 }
        #expect(throws: CancellationError.self) { try read(reader, at: 0) }
    }

    @Test
    func `cancelling one reader leaves another reader of the same source active`() async throws {
        let bytes = media(8)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, maximumConcurrentRequests: 2)
        let first = try openReader(source)
        let second = try openReader(source)
        defer {
            first.cancel()
            second.cancel()
        }
        server.holdResponse(Self.file)
        defer { server.releaseHeldResponse() }
        let interrupted = Task.detached { try read(first, at: 0) }
        let remaining = Task.detached { try readAll(second) }
        try await eventually("two requests per reader") { server.heldResponseCount == 4 }
        first.cancel()
        await #expect(throws: CancellationError.self) { try await interrupted.value }
        try await eventually("second reader still active") { server.heldResponseCount == 2 }
        server.releaseHeldResponse()
        #expect(try await remaining.value == bytes)
    }

    @Test(arguments: [false, true])
    @MainActor
    func `cached playback and seeking`(ranges: Bool) async throws {
        let media = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [Self.file: media], entityTag: "\"audio\"", redirects: ["entry": Self.file])
        defer { server.stop() }
        if !ranges {
            server.ignoreRanges()
        }
        let url = try await server.start().appendingPathComponent("entry")
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 131_072, maximumConcurrentRequests: 4)
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null", "cache": "no"], automaticallyPlays: false))
        defer { player.stop() }
        player.load(source)
        try await eventually("cached file ready") { player.isPlaybackReady && player.isSeekable }
        for time in [4.5, 0.5] {
            player.seek(to: .seconds(time))
            try await eventually("cached seek settles") {
                player.state == .paused && abs(player.position.seconds - time) < 0.1
            }
        }
        #expect(server.requestedNonzeroRange(Self.file) == ranges)
        #expect(server.requestCount("entry") == 1)
    }

    private func media(_ count: Int) -> Data {
        var bytes = Data()
        for i in 0 ..< count {
            bytes.append(Data(repeating: UInt8(i), count: Self.smallBlock))
        }
        bytes.append(contentsOf: [42, 43, 44])
        return bytes
    }

    private func openReader(_ source: MPVMediaSource) throws -> any MPVSeekableStream {
        let open = try #require(source.open)
        return try open()
    }

    private func readAll(_ reader: any MPVSeekableStream) throws -> Data {
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 16001)
        while bytes.count < reader.byteCount {
            let count = try buffer.withUnsafeMutableBytes {
                try reader.read(at: Int64(bytes.count), into: $0)
            }
            try #require(count > 0)
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return bytes
    }

    private func read(_ reader: any MPVSeekableStream, at position: Int) throws -> Data {
        var bytes = Data(count: 16)
        let count = try bytes.withUnsafeMutableBytes { try reader.read(at: Int64(position), into: $0) }
        return bytes.prefix(count)
    }
}
