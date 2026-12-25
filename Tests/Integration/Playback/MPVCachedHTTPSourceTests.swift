import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
struct MPVCachedHTTPSourceTests {

    private static let file = "sample.mka"
    private static let block = 1024 * 1024
    private static let smallBlock = 65536

    @Test(arguments: [false, true])
    func `seek preparation preserves validated ranges`(adaptive: Bool) async throws {
        let block = Self.smallBlock
        let bytes = media(adaptive ? 1 : 3)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let policy: MPVHTTPConcurrency = adaptive ? .adaptive(network: .init(maximumConcurrentRequests: 1)) : .fixed(3)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(block), concurrency: policy)
        let reader = try #require(try openReader(source) as? MPVHTTPRangeReader)
        defer { reader.cancel() }
        _ = try read(reader, at: 0)
        try await eventually("all speculative transfers completed") {
            reader.meter.isIdle && reader.meter.snapshot().bytes == bytes.count
        }
        let before = server.headerValues("Range", for: Self.file)
        reader.prepareForSeek()
        #expect(try read(reader, at: bytes.count - 3) == bytes.suffix(3))
        if !adaptive {
            // A seek can probe the trailer and then return to an earlier completed response.
            #expect(try read(reader, at: block) == bytes[block ..< (block + 16)])
        }
        #expect(server.headerValues("Range", for: Self.file) == before)
    }

    @Test
    func `a slow cursor keeps coalescing fast completed responses`() async throws {
        let block = 256 * 1024
        let bytes = media(36).prefix(9 * block)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(
            URLRequest(url: url),
            maximumBytes: Int64(4 * block),
            concurrency: .adaptive(network: .init(maximumConcurrentRequests: 1))
        )
        let reader = try #require(try openReader(source) as? MPVHTTPRangeReader)
        defer { reader.cancel() }
        _ = try read(reader, at: 0)
        try await eventually("the first four speculative blocks arrived") {
            reader.meter.isIdle && reader.meter.snapshot().bytes == 5 * block
        }
        // Consuming 1 MiB after half a second would put it below the 2 MiB/s threshold.
        try await Task.sleep(for: .milliseconds(550))
        for index in 1 ... 4 {
            _ = try read(reader, at: index * block)
        }
        try await eventually("the next range starts") { server.requestCount(Self.file) == 4 }
        #expect(server.headerValues("Range", for: Self.file).last == "bytes=\(5 * block)-\(bytes.count - 1)")
    }

    @Test(arguments: [false, true])
    func `a seek into a coalesced response preserves all of its disk blocks`(partialTail: Bool) async throws {
        let block = 256 * 1024
        let bytes = media(20).prefix(5 * block - (partialTail ? 71 : 0))
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(
            URLRequest(url: url),
            maximumBytes: Int64(4 * block),
            concurrency: .adaptive(network: .init(maximumConcurrentRequests: 1))
        )
        let reader = try #require(try openReader(source) as? MPVHTTPRangeReader)
        defer { reader.cancel() }
        _ = try read(reader, at: 0)
        try await eventually("the next four blocks arrived in one range") {
            reader.meter.isIdle && reader.meter.snapshot().bytes == bytes.count
        }
        let before = server.headerValues("Range", for: Self.file)
        #expect(before.count == 3)
        reader.prepareForSeek()
        for index in [3, 1, 4, 2] {
            let position = index * block + 5
            #expect(try read(reader, at: position) == bytes[position ..< (position + 16)])
        }
        #expect(try read(reader, at: bytes.count - 3) == bytes.suffix(3))
        #expect(server.headerValues("Range", for: Self.file) == before)
    }

    @Test
    func `an index read into an unfinished coalesced range reuses the original request`() async throws {
        let block = 256 * 1024
        let bytes = media(20).prefix(5 * block)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(
            URLRequest(url: url),
            maximumBytes: Int64(4 * block),
            concurrency: .adaptive(network: .init(maximumConcurrentRequests: 1))
        )
        let reader = try #require(try openReader(source) as? MPVHTTPRangeReader)
        defer { reader.cancel() }
        server.holdResponse(Self.file, startingAt: block, afterBytes: 3 * block)
        defer { server.releaseHeldResponse() }
        _ = try read(reader, at: 0)
        try await eventually("the response includes the index but still lacks its final block") {
            reader.meter.snapshot().bytes > 3 * block && server.heldResponseCount == 1
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { server.releaseHeldResponse() }
        let position = 3 * block + 5
        #expect(try read(reader, at: position) == bytes[position ..< (position + 16)])
        #expect(try read(reader, at: block) == bytes[block ..< (block + 16)])
        #expect(server.requestCount(Self.file) == 3)
    }

    @Test
    func `switching between gaps in a prepared source retains rolling cache hits`() async throws {
        let name = "audio-pcm-24bit-96000.wav"
        let bytes = try Data(contentsOf: TestPaths.testMedia(name))
        let server = try LoopbackMediaServer(resources: [name: bytes], entityTag: "\"audio\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(name)
        let prepared = try await MPVPlayer().prefetch(
            url,
            startTime: .seconds(2.75),
            maximumBytes: 512 * 1024 + 7,
            playbackCacheBytes: 4 * 1024 * 1024,
            concurrency: .adaptive(network: .init(maximumConcurrentRequests: 1))
        )
        let reader = try #require(try openReader(prepared) as? MPVHTTPRangeReader)
        defer { reader.cancel() }
        reader.prepareForSeek()
        let initial = server.requestCount(name)
        for position in [1_050_000, bytes.count - 16, 1_050_000] {
            #expect(try read(reader, at: position) == bytes[position ..< (position + 16)])
        }
        let ranges = server.headerValues("Range", for: name).dropFirst(initial)
        #expect(ranges.count == 2)
        #expect(Set(ranges).count == 2)
    }

    @Test(arguments: [false, true])
    @MainActor
    func `cached playback advances before the first response completes`(ranges: Bool) async throws {
        let name = "clip.raw"
        let server = try LoopbackMediaServer(resources: [name: media(27)], entityTag: "\"one\"")
        defer { server.stop() }
        if !ranges {
            server.ignoreRanges()
        }
        let url = try await server.start().appendingPathComponent(name)
        let source = try await MPVMediaSource.cachedHTTP(
            URLRequest(url: url),
            maximumBytes: Int64(4 * Self.block),
            concurrency: .sequential
        )

        // Hold the body after the probe, including on a server that sends a single 200 response.
        server.holdResponse(name, afterBytes: Self.block / 2)
        defer { server.releaseHeldResponse() }
        let player = rawAudioPlayer()
        defer { player.stop() }
        player.load(source)
        try await eventually("audio advances while the first response is held") {
            try #require(player.lastError == nil)
            return server.heldResponseCount == 1 && player.isPlaybackReady && player.position > .milliseconds(100)
        }
        #expect(server.requestCount(name) == 2)
        server.releaseHeldResponse()
        // Six seconds of stereo 48 kHz s16le sits in the second block.
        _ = try await player.seekAndWait(to: .seconds(6))
        try await eventually("audio advances beyond the seek position") {
            try #require(player.lastError == nil)
            return player.position.seconds > 6.1
        }
        #expect(server.requestedNonzeroRange(name) == ranges)
        // One probe, then either two distinct ranges or a single uninterrupted stream.
        #expect(server.requestCount(name) == (ranges ? 3 : 2))
    }

    @Test(arguments: [false, true])
    @MainActor
    func `handoff plays the unfinished first response without requesting it twice`(byURL: Bool) async throws {
        let name = "clip.raw"
        let server = try LoopbackMediaServer(resources: [name: media(50)], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(name)
        server.holdResponse(name, startingAt: 1, afterBytes: 512 * 1024)
        defer { server.releaseHeldResponse() }
        let player = rawAudioPlayer()
        defer { player.stop() }
        let candidate = player.startPrefetch(url, maximumBytes: 3 * 1024 * 1024)
        try await eventually("half of the first data range sent") { server.heldResponseCount == 1 }
        if byURL {
            player.load(url)
        } else {
            player.load(candidate)
        }
        candidate.cancel()
        try await eventually("playback advances before the range completes") {
            try #require(player.lastError == nil)
            return player.isPlaybackReady && player.position > .seconds(0.1)
        }
        #expect(server.heldResponseCount == 1)
        #expect(server.headerValues("Range", for: name) == ["bytes=0-0", "bytes=1-1048576"])
        server.releaseHeldResponse()
        let source = try await candidate.value
        #expect(player.mediaInformation.sourceURL == source.url)
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(try read(reader, at: Self.block - 16) == Data(repeating: 15, count: 16))
        #expect(server.headerValues("Range", for: name).filter { $0 == "bytes=1-1048576" }.count == 1)
    }

    @Test(arguments: [0, 1])
    @MainActor
    func `handoff during the metadata or seek probe preserves the start and authenticated request`(offset: Int) async throws {
        let data = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(
            resources: [Self.file: data],
            entityTag: "\"one\"",
            recordHeaders: true,
            authorization: "Bearer fixture",
            redirects: ["entry": Self.file]
        )
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent("entry")
        server.holdResponse(Self.file, startingAt: offset)
        defer { server.releaseHeldResponse() }
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        var request = URLRequest(url: url)
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        let candidate = player.startPrefetch(request, startTime: .seconds(3), maximumBytes: 512 * 1024)
        try await eventually("probe is blocked") { server.heldResponseCount == 1 }
        player.load(candidate, playAutomatically: false)
        #expect(player.state == .loading)
        #expect(player.position == .seconds(3))
        #expect(player.isPaused)
        candidate.cancel()
        server.releaseHeldResponse()
        try await eventually("playback starts at the prepared time") {
            try #require(player.lastError == nil)
            return player.isPlaybackReady && player.isPaused && abs(player.position.seconds - 3) < 0.1
        }
        let source = try await candidate.value
        #expect(player.mediaInformation.sourceURL == source.url)
        #expect(server.requestCount("entry") == 1)
        let ranges = server.headerValues("Range", for: Self.file)
        #expect(ranges.filter { $0 == "bytes=0-0" }.count == 1)
        #expect(ranges.filter { $0.hasPrefix("bytes=1-") }.count == 1)
        if offset == 1 {
            #expect(ranges.contains("bytes=1-32768"))
            #expect(ranges.contains("bytes=32769-294912"))
        }
        #expect(server.headerValues("Authorization", for: Self.file) == Array(repeating: "Bearer fixture", count: ranges.count))
    }

    @Test
    func `handoff shares completed and pending ranges across independent readers and seeks`() async throws {
        let bytes = media(33)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let second = Self.block + 1
        let gap = second + Self.block
        server.holdResponse(Self.file, startingAt: second, afterBytes: 131_072)
        defer { server.releaseHeldResponse() }
        let candidate = await MPVPlayer().startPrefetch(url, maximumBytes: Int64(bytes.count), concurrency: .sequential)
        try await eventually("second range pending") { server.heldResponseCount == 1 }
        let source = candidate.playbackSource()
        let first = try openReader(source)
        let other = try openReader(source)
        defer {
            first.cancel()
            other.cancel()
        }
        #expect(try read(first, at: 0) == bytes.prefix(16))
        #expect(try read(first, at: second) == bytes[second ..< (second + 16)])
        first.cancel()
        candidate.cancel()
        #expect(try read(other, at: gap) == bytes[gap ..< (gap + 16)])
        #expect(server.heldResponseCount == 1)
        server.releaseHeldResponse()
        #expect(try await candidate.value == source)
        #expect(try readAll(other) == bytes)
        #expect(server.headerValues("Range", for: Self.file) == [
            "bytes=0-0",
            "bytes=1-1048576",
            "bytes=1048577-2097152",
            "bytes=2097153-\(bytes.count - 1)"
        ])
    }

    @Test(arguments: [0, 1])
    @MainActor
    func `handoff stops a pending request on replacement`(offset: Int) async throws {
        let bytes = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        server.holdResponse(Self.file, startingAt: offset)
        defer { server.releaseHeldResponse() }
        let session = MPVSession(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false)) { _ in }
        defer { session.shutdownSynchronously() }
        let candidate = MPVPlayer().startPrefetch(url)
        try await eventually("candidate request held") { server.heldResponseCount == 1 }
        try session.send(.loadSource(candidate.playbackSource()))
        try await eventually("native open before replacement") { session.streams.primaryFeedback != nil }
        let replacement = MPVMediaSource(data: bytes, filename: Self.file)
        let load = try session.send(.loadSource(replacement))
        try await eventually("replacement opens and the inherited connection closes") {
            server.heldResponseCount == 0 && session.snapshot.generation == load.generation && session.snapshot.isPlaybackReady
        }
        #expect(session.snapshot.error == nil)
        withExtendedLifetime(candidate) {}
    }

    @Test(arguments: [0, 1, 1_048_577])
    @MainActor
    func `handoff can replay after stopping during a transfer`(offset: Int) async throws {
        let bytes = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        server.holdResponse(Self.file, startingAt: offset)
        defer { server.releaseHeldResponse() }
        let session = MPVSession(configuration: .init(additionalOptions: ["ao": "null"])) { _ in }
        defer { session.shutdownSynchronously() }
        let candidate = MPVPlayer().startPrefetch(url)
        try await eventually("candidate request held") { server.heldResponseCount == 1 }
        try session.send(.loadSource(candidate.playbackSource()))
        try await eventually("native open before stop") { session.streams.primaryFeedback != nil }
        try session.send(.stop)
        try await eventually("stop interrupts the current transfer") {
            session.snapshot.state == .stopped && server.heldResponseCount == 0
        }
        server.releaseHeldResponse()
        try session.send(.play)
        try await eventually("replay recovers the stream") {
            try #require(session.snapshot.error == nil)
            return session.snapshot.isPlaybackReady && session.snapshot.state == .playing
        }
        let ranges = server.headerValues("Range", for: Self.file)
        #expect(ranges.filter { $0 == "bytes=0-0" }.count == (offset == 0 ? 2 : 1))
        if offset > 1 {
            #expect(ranges.filter { $0.hasPrefix("bytes=1-") }.count == 1)
        }
    }

    @Test
    @MainActor
    func `a failed range does not intercept later URL loads`() async throws {
        let audio = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [Self.file: audio], entityTag: "\"one\"")
        defer { server.stop() }
        server.reject(attempt: 2, status: 403)
        let url = try await server.start().appendingPathComponent(Self.file)
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
        defer { player.stop() }
        let candidate = player.startPrefetch(url)
        await #expect(throws: URLError(.badServerResponse)) { try await candidate.value }
        player.load(url)
        withExtendedLifetime(candidate) {}
        try #require(player.mediaInformation.sourceURL == url)
        try await eventually("a fresh URL load recovers") {
            try #require(player.lastError == nil)
            return player.isPlaybackReady
        }
    }

    @Test
    @MainActor
    func `handoff reuses completed sources and keeps other players and custom requests separate`() async throws {
        let audio = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [Self.file: audio], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
        defer { player.stop() }
        let source = try await player.prefetch(url, startTime: .seconds(2))
        let another = try await player.startPrefetch(url, startTime: .seconds(3)).value
        var custom = URLRequest(url: url)
        custom.setValue("personal", forHTTPHeaderField: "X-Session")
        let credentialed = try await player.startPrefetch(custom, startTime: .seconds(2)).value
        let other = MPVPlayer(configuration: player.configuration)
        defer { other.stop() }
        other.load(url, startTime: .seconds(2))
        #expect(other.mediaInformation.sourceURL == url)
        other.stop()
        server.stop()
        for selected in [source, another] {
            player.load(MPVMediaSource(url: url), startTime: selected.startTime)
            #expect(player.mediaInformation.sourceURL == selected.url)
            try await eventually("offline playback from matching source") {
                try #require(player.lastError == nil)
                return player.isPlaybackReady && abs(player.position.seconds - (selected.startTime ?? .zero).seconds) < 0.1
            }
        }
        withExtendedLifetime(credentialed) {}
    }

    @Test(arguments: [false, true])
    @MainActor
    func `handoff keeps unused handles independently cancellable`(drop: Bool) async throws {
        let server = try LoopbackMediaServer(
            resources: ["discard": media(2), Self.file: media(1)],
            entityTag: "\"one\"",
            recordHeaders: true
        )
        defer { server.stop() }
        let root = try await server.start()
        server.holdResponse("discard", startingAt: 1)
        defer { server.releaseHeldResponse() }
        let player = MPVPlayer()
        let discarded = root.appendingPathComponent("discard")
        var unused: MPVPrefetchHandle? = player.startPrefetch(discarded)
        let selected = player.startPrefetch(root.appendingPathComponent(Self.file))
        try await eventually("unselected candidate in progress") { server.heldResponseCount == 1 }
        if drop {
            unused = nil
        } else {
            let handle = try #require(unused)
            handle.cancel()
            await #expect(throws: CancellationError.self) { try await handle.value }
        }
        try await eventually("unselected transfer closed") { server.heldResponseCount == 0 }
        let source = try await selected.value
        #expect(player.state == .idle)
        server.stop()
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(try readAll(reader) == media(1))
    }

    @Test
    func `handoff retains the bounded rolling cache for the next reader`() async throws {
        let bytes = media(6)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVPlayer().prefetch(url, maximumBytes: 19, playbackCacheBytes: 2 * 65536, concurrency: .sequential)
        do {
            let reader = try openReader(source)
            defer { reader.cancel() }
            #expect(try readAll(reader) == bytes)
        }
        let requests = server.requestCount(Self.file)
        let replay = try openReader(source)
        defer { replay.cancel() }
        let end = bytes.count - 16
        #expect(try read(replay, at: end) == bytes.suffix(16))
        #expect(try read(replay, at: 0) == bytes.prefix(16))
        #expect(server.requestCount(Self.file) == requests)
        #expect(try read(replay, at: 19) == bytes[19 ..< 35])
        #expect(server.requestCount(Self.file) > requests)
    }

    @Test(arguments: [false, true])
    @MainActor
    func `handoff separates cancellation of an awaiting task from playback`(selected: Bool) async throws {
        let bytes = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        server.holdResponse(Self.file, startingAt: 1)
        defer { server.releaseHeldResponse() }
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
        defer { player.stop() }
        let waiter: Task<MPVMediaSource, Error>
        if selected {
            waiter = Task { try await player.prefetch(url) }
            try await eventually("async prefetch started") { server.heldResponseCount == 1 }
            player.load(url)
        } else {
            let handle = player.startPrefetch(url)
            waiter = Task { try await handle.value }
            try await eventually("handle prefetch started") { server.heldResponseCount == 1 }
            waiter.cancel()
            await #expect(throws: CancellationError.self) { try await waiter.value }
            player.load(handle)
        }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(server.heldResponseCount == 1)
        server.releaseHeldResponse()
        try await eventually("selected transfer still plays") {
            try #require(player.lastError == nil)
            return player.isPlaybackReady
        }
        let ranges = server.headerValues("Range", for: Self.file)
        #expect(ranges.filter { $0 == "bytes=0-0" }.count == 1)
        #expect(ranges.filter { $0.hasPrefix("bytes=1-") }.count == 1)
    }

    @Test
    @MainActor
    func `handoff reuses the validated prefix after the seek budget is exhausted`() async throws {
        let bytes = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
        defer { player.stop() }
        let handle = player.startPrefetch(url, startTime: .seconds(3), maximumBytes: 1)
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) { try await handle.value }
        player.load(handle, startTime: .seconds(1))
        try await eventually("playback continues at the overridden start") {
            try #require(player.lastError == nil)
            return player.isPlaybackReady && abs(player.position.seconds - 1) < 0.1
        }
        #expect(server.headerValues("Range", for: Self.file).prefix(2) == ["bytes=0-0", "bytes=1-262144"])
    }

    @Test
    func `time based prefetch stores the header and target packets under one budget`() async throws {
        let name = "audio-pcm-24bit-96000.wav"
        let bytes = try Data(contentsOf: TestPaths.testMedia(name))
        let server = try LoopbackMediaServer(resources: [name: bytes], entityTag: "\"audio\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(name)
        let budget = 512 * 1024 + 7
        let prepared = try await MPVPlayer().prefetch(
            url,
            startTime: .seconds(2.75),
            maximumBytes: Int64(budget),
            playbackCacheBytes: 131_072,
            concurrency: .fixed(3)
        )
        let ranges = server.headerValues("Range", for: name).compactMap { MPVHTTPMediaServer.byteRange($0, count: bytes.count) }
        // Four seconds of 96 kHz stereo PCM with three bytes per sample.
        let target = bytes.count - 120_000 * 2 * 3
        #expect(ranges.reduce(0) { $0 + $1.count } <= budget)
        #expect(ranges.contains { $0.contains(target) })
        #expect(!ranges.contains { $0.contains(bytes.count / 2) })
        let reader = try openReader(prepared)
        defer { reader.cancel() }
        #expect(try read(reader, at: target) == bytes[target ..< (target + 16)])
        #expect(try read(reader, at: 0) == bytes.prefix(16))
        #expect(server.requestCount(name) == ranges.count)
        #expect(try readAll(reader) == bytes)
        let all = server.headerValues("Range", for: name).compactMap { MPVHTTPMediaServer.byteRange($0, count: bytes.count) }
        #expect(all.reduce(0) { $0 + $1.count } == bytes.count)
    }

    @Test
    @MainActor
    func `independent candidates use their own timestamps and the player raw audio settings`() async throws {
        let bytes = media(32)
        let name = "stream.raw"
        let server = try LoopbackMediaServer(resources: [name: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(name)
        let player = MPVPlayer(configuration: .init(additionalOptions: [
            "ao": "null",
            "demuxer": "rawaudio",
            "demuxer-rawaudio-channels": "stereo",
            "demuxer-rawaudio-format": "s16le",
            "demuxer-rawaudio-rate": "65536"
        ], automaticallyPlays: false, startTime: .seconds(2)))
        defer { player.stop() }
        async let earlier = player.prefetch(url, maximumBytes: 256 * 1024)
        async let later = player.prefetch(url, startTime: .seconds(6), maximumBytes: 256 * 1024)
        let candidates = try await [earlier, later]
        #expect(candidates.map(\.startTime) == [.seconds(2), .seconds(6)])
        let before = server.requestCount(name)
        for (source, block) in zip(candidates, [8, 24]) {
            let reader = try openReader(source)
            defer { reader.cancel() }
            #expect(try read(reader, at: Self.smallBlock * block) == Data(repeating: UInt8(block), count: 16))
        }
        #expect(server.requestCount(name) == before)
        for source in candidates.reversed() {
            let start = try #require(source.startTime)
            player.load(source)
            try await eventually("each candidate retains its start") {
                player.isPlaybackReady && abs(player.position.seconds - start.seconds) < 0.05
            }
        }
    }

    @Test
    @MainActor
    func `long GOP playback reuses the header index and packets from timed prefetch`() async throws {
        for ext in ["mp4", "mkv"] {
            let name = "video-h264-long-gop.\(ext)"
            let bytes = try Data(contentsOf: TestPaths.testMedia(name))
            let server = try LoopbackMediaServer(resources: [name: bytes], entityTag: "\"video\"", recordHeaders: true)
            defer { server.stop() }
            let url = try await server.start().appendingPathComponent(name)
            let fixture = PlaybackFixture(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
            defer { fixture.close() }
            let player = fixture.player
            // The first keyframe fits in 192 KiB, but the frame at eight seconds does not.
            await #expect(throws: URLError(.dataLengthExceedsMaximum)) {
                try await player.prefetch(url, startTime: .seconds(8), maximumBytes: 192 * 1024, concurrency: .sequential)
            }
            let before = server.requestCount(name)
            let source = try await player.prefetch(url, startTime: .seconds(8), maximumBytes: 416 * 1024, concurrency: .sequential)
            player.load(source)
            try await eventually("playback decodes the requested frame") {
                if let error = player.lastError {
                    throw error
                }
                return player.isPlaybackReady && player.hasVideoFrame && abs(player.position.seconds - 8) < 0.1
            }
            let result = try await player.seekAndWait(to: .seconds(2))
            #expect(abs(result.position.seconds - 2) < 0.1)
            let ranges = try server.headerValues("Range", for: name)
                .dropFirst(before)
                .map {
                    try #require(MPVHTTPMediaServer.byteRange($0, count: bytes.count))
                }
                .sorted { $0.lowerBound < $1.lowerBound }
            #expect(!ranges.isEmpty)
            for (left, right) in zip(ranges, ranges.dropFirst()) {
                #expect(left.upperBound <= right.lowerBound)
            }
        }
    }

    @Test
    @MainActor
    func `prepared video starts at the requested timestamp unless load overrides it`() async throws {
        let bytes = try Data(contentsOf: TestPaths.baselineMedia)
        let server = try LoopbackMediaServer(resources: ["video.mp4": bytes], entityTag: "\"video\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent("video.mp4")
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            startTime: .seconds(1)
        ))
        defer { fixture.close() }
        let player = fixture.player
        let source = try await player.prefetch(URLRequest(url: url), startTime: .seconds(8.25), maximumBytes: 256 * 1024)
        let ranges = server.headerValues("Range", for: "video.mp4").compactMap { MPVHTTPMediaServer.byteRange($0, count: bytes.count) }
        #expect(ranges.contains { $0.lowerBound > bytes.count / 2 })
        #expect(ranges.reduce(0) { $0 + $1.count } <= 256 * 1024)
        #expect(source.startTime == .seconds(8.25))
        #expect(player.state == .idle)
        for start in [nil, Duration.zero] {
            player.load(source, startTime: start)
            let expected = start ?? .seconds(8.25)
            #expect(player.position == expected)
            try await eventually("video opens at the selected time") {
                try #require(player.lastError == nil)
                return player.isPlaybackReady && player.hasVideoFrame && abs(player.position.seconds - expected.seconds) < 0.1
            }
        }
        let configured = try await player.prefetch(url)
        #expect(configured.startTime == .seconds(1))
        let beginning = try await player.prefetch(url, startTime: .seconds(-1), maximumBytes: 1)
        #expect(beginning.startTime == .zero)
    }

    @Test
    @MainActor
    func `time based prefetch cancels a blocked seek and rejects an insufficient budget`() async throws {
        let bytes = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let player = MPVPlayer()
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) {
            try await player.prefetch(url, startTime: .seconds(4), maximumBytes: 1)
        }
        #expect(server.requestCount(Self.file) == 1)
        server.holdResponse(Self.file, startingAt: 1)
        defer { server.releaseHeldResponse() }
        let task = Task { try await player.prefetch(url, startTime: .seconds(4), maximumBytes: 512 * 1024) }
        defer { task.cancel() }
        try await eventually("time probe is reading the file") { server.heldResponseCount == 1 }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await eventually("the probe closed its connection") { server.heldResponseCount == 0 }
        #expect(player.state == .idle)
        #expect(player.lastError == nil)
    }

    @Test(arguments: [1, 65539, 1_048_579, Int.max])
    func `prefetch bounds include the probe and playback starts at the first missing byte`(limit: Int) async throws {
        let bytes = media(20)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVPlayer().prefetch(
            url,
            maximumBytes: Int64(limit),
            playbackCacheBytes: Int64(Self.smallBlock),
            concurrency: .fixed(3)
        )
        let boundary = min(limit, bytes.count)
        var expected = ["bytes=0-0"]
        for start in stride(from: 1, to: boundary, by: Self.block) {
            expected.append("bytes=\(start)-\(min(start + Self.block, boundary) - 1)")
        }
        #expect(server.headerValues("Range", for: Self.file) == expected)

        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(try read(reader, at: boundary - 1) == bytes[(boundary - 1) ..< boundary])
        #expect(server.requestCount(Self.file) == expected.count)
        #expect(try readAll(reader) == bytes)
        for start in stride(from: boundary, to: bytes.count, by: Self.smallBlock) {
            expected.append("bytes=\(start)-\(min(start + Self.smallBlock, bytes.count) - 1)")
        }
        #expect(server.headerValues("Range", for: Self.file).sorted() == expected.sorted())
        #expect(server.headerValues("If-Match", for: Self.file) == Array(repeating: "\"one\"", count: expected.count - 1))

        // The rolling cache has only one slot. Rewinding and reopening still use the same prefix.
        let replay = try openReader(source)
        defer { replay.cancel() }
        #expect(try read(reader, at: 0) == bytes.prefix(min(16, boundary)))
        reader.cancel()
        #expect(try read(replay, at: 0) == bytes.prefix(min(16, boundary)))
        #expect(server.requestCount(Self.file) == expected.count)
    }

    @Test
    @MainActor
    func `playback continues while two candidates prepare and resumes downloading only the selected item`() async throws {
        let audio = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(
            resources: [Self.file: audio, "other.mka": audio],
            entityTag: "\"one\"",
            recordHeaders: true
        )
        defer { server.stop() }
        let root = try await server.start()
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        player.load(MPVMediaSource(data: audio, filename: "current.mka"))
        try await eventually("current item playing") { player.state == .playing }
        let generation = player.generation
        let position = player.position

        async let other = player.prefetch(root.appendingPathComponent("other.mka"), maximumBytes: 1024)
        async let selected = player.prefetch(root.appendingPathComponent(Self.file), maximumBytes: 65539)
        let (unused, prepared) = try await (other, selected)
        #expect(unused != prepared)
        try await eventually("the original timeline is still advancing") { player.position > position }
        #expect(player.generation == generation)
        #expect(server.headerValues("Range", for: Self.file) == ["bytes=0-0", "bytes=1-65538"])

        player.load(prepared)
        try await eventually("playback continues into uncached data") {
            player.isPlaybackReady && player.state == .playing && player.position > .seconds(0.5) &&
                player.bufferStatus.httpRanges != nil
        }
        #expect(player.mediaInformation.sourceURL == prepared.url)
        let ranges = server.headerValues("Range", for: Self.file)
        #expect(ranges.contains("bytes=65539-327682"))
        #expect(ranges.dropFirst(2).allSatisfy { range in
            guard let start = range.dropFirst("bytes=".count).split(separator: "-").first.flatMap({ Int($0) }) else { return false }

            return start >= 65539
        })
        #expect(server.headerValues("Range", for: "other.mka") == ["bytes=0-0", "bytes=1-1023"])
    }

    @Test(arguments: [0, 1, 1_048_577])
    @MainActor
    func `cancelling one candidate closes its transfer and leaves the others playable`(offset: Int) async throws {
        let audio = try Data(contentsOf: TestPaths.testMedia("audio-pcm-stereo.mka"))
        let server = try LoopbackMediaServer(
            resources: [Self.file: audio, "other.mka": media(18)],
            entityTag: "\"one\"",
            authorization: "Bearer fixture",
            redirects: ["entry": Self.file]
        )
        defer { server.stop() }
        let root = try await server.start()
        server.holdResponse("other.mka", startingAt: offset)
        defer { server.releaseHeldResponse() }
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"], automaticallyPlays: false))
        defer { player.stop() }
        let current = MPVMediaSource(data: audio, filename: "current.mka")
        player.load(current, startTime: .seconds(1))
        try await eventually("current source ready") { player.isPlaybackReady }
        let generation = player.generation
        var other = URLRequest(url: root.appendingPathComponent("other.mka"))
        other.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        let pending = Task { try await player.prefetch(other) }
        defer { pending.cancel() }
        try await eventually("candidate request held") { server.heldResponseCount == 1 }
        var chosen = URLRequest(url: root.appendingPathComponent("entry"))
        chosen.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        let prepared = try await player.prefetch(chosen)
        pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        try await eventually("cancelled request closed") { server.heldResponseCount == 0 }
        #expect(player.generation == generation)
        #expect(player.mediaInformation.sourceURL == current.url)
        #expect(player.state == .paused)
        #expect(player.lastError == nil)
        #expect(server.requestCount("entry") == 1)
        server.stop()
        for seconds in [2, 4] {
            player.load(prepared, startTime: .seconds(seconds))
            try await eventually("prepared media opens offline") {
                player.isPlaybackReady && player.state == .paused && abs(player.position.seconds - Double(seconds)) < 0.1
            }
            #expect(player.mediaInformation.sourceURL == prepared.url)
            #expect(player.lastError == nil)
        }
    }

    @Test
    @MainActor
    func `prefetch rejects invalid budgets and cannot fall back to an unbounded stream`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(3)], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let player = MPVPlayer()
        await #expect(throws: URLError.self) { try await player.prefetch(url, maximumBytes: 0) }
        await #expect(throws: URLError.self) { try await player.prefetch(url, maximumBytes: -1) }
        await #expect(throws: URLError.self) { try await player.prefetch(url, playbackCacheBytes: 65535) }
        #expect(!server.acceptedConnection)
        server.ignoreRanges()
        await #expect(throws: URLError.self) { try await player.prefetch(url, maximumBytes: 65536) }
        #expect(server.requestCount(Self.file) == 1)
        #expect(player.state == .idle)
    }

    @Test(arguments: [false, true])
    func `prefetched bytes stay pinned when the server stops honoring ranges`(changed: Bool) async throws {
        let bytes = media(6)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVPlayer().prefetch(url, maximumBytes: 65539, playbackCacheBytes: 65536)
        if changed {
            server.setEntityTag("\"two\"")
        }
        server.ignoreRanges()
        let reader = try openReader(source)
        defer { reader.cancel() }
        if changed {
            #expect(throws: URLError.self) { try read(reader, at: 65539) }
        } else {
            #expect(try readAll(reader) == bytes)
        }
        #expect(try read(reader, at: Self.smallBlock) == Data(repeating: 1, count: 3))
    }

    @Test
    @MainActor
    func `prepared spans inside one block do not make adjacent gaps evict each other`() async throws {
        let name = "clip.raw"
        let bytes = media(32)
        let server = try LoopbackMediaServer(resources: [name: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(name)
        let prepared = try await rawAudioPlayer().prefetch(
            url,
            startTime: .seconds(4),
            maximumBytes: 256 * 1024,
            playbackCacheBytes: 2 * 1024 * 1024,
            concurrency: .sequential
        )
        let before = server.requestCount(name)
        // Both gaps start within the first MiB, on either side of the prepared seek target.
        for _ in 0 ..< 2 {
            let reader = try #require(try openReader(prepared) as? MPVHTTPRangeReader)
            defer { reader.cancel() }
            reader.prepareForSeek()
            for position in [6 * Self.smallBlock, Self.block + 16, 6 * Self.smallBlock] {
                #expect(try read(reader, at: position) == bytes[position ..< (position + 16)])
            }
            #expect(server.requestCount(name) == before + 2)
        }
        let requested = server.headerValues("Range", for: name).dropFirst(before)
        #expect(requested.allSatisfy { (MPVHTTPMediaServer.byteRange($0, count: bytes.count)?.lowerBound ?? .max) < Self.block })
    }

    @Test
    @MainActor
    func `sequential fallback delivers a short gap before the next full block arrives`() async throws {
        let name = "clip.raw"
        let bytes = media(32)
        let server = try LoopbackMediaServer(resources: [name: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(name)
        let prepared = try await rawAudioPlayer().prefetch(
            url,
            startTime: .seconds(4),
            maximumBytes: 256 * 1024,
            concurrency: .sequential
        )
        let reader = try openReader(prepared)
        defer { reader.cancel() }
        // The seek target is at byte 768000. Stop the full response after the gap
        // before that target, but short of the reader's 1 MiB block size.
        server.ignoreRanges()
        server.holdResponse(name, afterBytes: 900_000)
        defer { server.releaseHeldResponse() }
        let position = 6 * Self.smallBlock
        let pending = Task.detached { try read(reader, at: position) }
        var result: Result<Data, Error>?
        Task { result = await pending.result }
        try await eventually("the complete gap is available while the response is held") {
            result != nil && server.heldResponseCount == 1
        }
        let received = try #require(result).get()
        #expect(received == bytes[position ..< (position + 16)])
    }

    @Test
    func `prefetch discards a truncated response instead of returning a partial source`() async throws {
        let server = try LoopbackMediaServer(
            resources: [Self.file: media(18)],
            entityTag: "\"one\"",
            cutoffs: [Self.file: .init(offset: Self.block + 17, resume: false)]
        )
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        await #expect(throws: URLError.self) { try await MPVPlayer().prefetch(url) }
        #expect(server.requestedRange(Self.file, startingAt: Self.block + 1))
    }

    @Test
    func `prefetch cancellation interrupts a retry delay`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(3)], entityTag: "\"one\"")
        defer { server.stop() }
        server.reject(attempt: 2, status: 429, retryAfter: "60")
        let url = try await server.start().appendingPathComponent(Self.file)
        let task = Task { try await MPVPlayer().prefetch(url) }
        defer { task.cancel() }
        try await eventually("prefetch receives rate limit") { server.respondedWithError(429) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(server.requestCount(Self.file) == 2)
    }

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

    @Test(arguments: [0, 32768])
    func `idle feedback releases empty speculation and preserves demand and partial bytes`(prefix: Int) async throws {
        let block = Self.smallBlock
        let bytes = media(3)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(block), concurrency: .fixed(2))
        let reader = try #require(try openReader(source) as? MPVHTTPRangeReader)
        defer { reader.cancel() }
        server.holdResponse(Self.file, afterBytes: prefix)
        defer { server.releaseHeldResponse() }
        let pending = Task.detached { try read(reader, at: 0) }
        try await eventually("the demand and speculative ranges are held") {
            server.heldResponseCount == 2 && reader.meter.snapshot().bytes == 2 * prefix
        }
        _ = reader.updatePlayback(.init(buffer: .init(), position: .zero, duration: .seconds(4), rate: 1, isActive: true, isIdle: true))
        try await eventually("only useful transfers remain") { server.heldResponseCount == (prefix == 0 ? 1 : 2) }
        server.releaseHeldResponse()
        #expect(try await pending.value == bytes.prefix(16))
        #expect(try read(reader, at: block) == bytes[block ..< (block + 16)])
        #expect(server.requestCount(Self.file) == (prefix == 0 ? 4 : 3))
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
    func `plain HTTP replay inherits only the last validated disk slots`() async throws {
        let block = Self.smallBlock
        let bytes = media(3)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(block))
        do {
            let reader = try #require(try openReader(source) as? MPVHTTPRangeReader)
            defer { reader.cancel() }
            reader.prepareForSeek()
            _ = try read(reader, at: 0)
            _ = try read(reader, at: 2 * block)
        }
        let requests = server.requestCount(Self.file)
        let replay = try #require(try openReader(source) as? MPVHTTPRangeReader)
        defer { replay.cancel() }
        replay.prepareForSeek()
        #expect(try read(replay, at: 2 * block) == bytes[2 * block ..< (2 * block + 16)])
        #expect(server.requestCount(Self.file) == requests)
        #expect(try read(replay, at: 0) == bytes.prefix(16))
        #expect(server.requestCount(Self.file) == requests + 1)
        let other = try #require(try openReader(source) as? MPVHTTPRangeReader)
        defer { other.cancel() }
        other.prepareForSeek()
        #expect(try read(other, at: block) == bytes[block ..< (block + 16)])
        #expect(try read(replay, at: 0) == bytes.prefix(16))
        #expect(server.requestCount(Self.file) == requests + 2)
    }

    @Test(arguments: [false, true])
    func `replay cannot inherit an unvalidated or rejected representation`(ranges: Bool) async throws {
        let block = Self.smallBlock
        let bytes = media(2)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: ranges ? "\"one\"" : nil)
        defer { server.stop() }
        if !ranges {
            server.ignoreRanges()
        }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(block))
        do {
            let reader = try #require(try openReader(source) as? MPVHTTPRangeReader)
            defer { reader.cancel() }
            reader.prepareForSeek()
            #expect(try read(reader, at: 0) == bytes.prefix(16))
            if ranges {
                server.setEntityTag("\"two\"")
                #expect(throws: URLError.self) { try read(reader, at: block) }
            }
        }
        let requests = server.requestCount(Self.file)
        server.replace(Self.file, with: Data(repeating: 9, count: bytes.count))
        let replay = try openReader(source)
        defer { replay.cancel() }
        if ranges {
            #expect(throws: URLError.self) { try read(replay, at: 0) }
        } else {
            #expect(try read(replay, at: 0) == Data(repeating: 9, count: 16))
        }
        #expect(server.requestCount(Self.file) == requests + 1)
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

    @Test
    @MainActor
    func `a streamed prefix does not become a cache hit after a truncated range`() async throws {
        let server = try LoopbackMediaServer(
            resources: [Self.file: Data(repeating: 7, count: Self.block)],
            entityTag: "\"one\"",
            cutoffs: [Self.file: .init(offset: Self.block / 2, resume: false)]
        )
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: Int64(Self.block))
        let reader = try openReader(source)
        defer { reader.cancel() }

        // Hold the premature close until the cursor has consumed a valid prefix.
        server.holdResponse(Self.file)
        defer { server.releaseHeldResponse() }
        let readPrefix = Task.detached {
            var bytes = Data(count: Self.smallBlock)
            let count = try bytes.withUnsafeMutableBytes { try reader.read(at: 0, into: $0) }
            let shortRead = try read(reader, at: count + 3)
            return bytes.prefix(count) + shortRead
        }
        var prefix: Result<Data, Error>?
        Task { prefix = await readPrefix.result }
        try await eventually("prefix available before the truncated response closes") { prefix != nil }
        let bytes = try #require(prefix).get()
        #expect(bytes.count > 16 && bytes.allSatisfy { $0 == 7 })
        #expect(server.heldResponseCount == 1)
        server.releaseHeldResponse()
        #expect(throws: URLError.self) { try read(reader, at: Self.block - 1) }

        let before = server.requestCount(Self.file)
        server.setEntityTag("\"two\"")
        #expect(throws: URLError.self) { try read(reader, at: 0) }
        #expect(server.requestCount(Self.file) > before)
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
    func `fast adaptive reads combine adjacent slots and rewind within the disk budget`() async throws {
        let bytes = media(53)
        let server = try LoopbackMediaServer(resources: [Self.file: bytes], entityTag: "\"one\"", recordHeaders: true)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let network = MPVHTTPNetworkPolicy(maximumConcurrentRequests: 4)
        let source = try await MPVMediaSource.cachedHTTP(
            URLRequest(url: url),
            maximumBytes: 1_048_576,
            concurrency: .adaptive(network: network)
        )
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(try readAll(reader) == bytes)
        let requests = server.requestCount(Self.file)
        let ranges = server.headerValues("Range", for: Self.file)
        #expect(ranges.prefix(2) == ["bytes=0-0", "bytes=0-262143"])
        #expect(requests < 15)
        network.update(maximumConcurrentRequests: 1)
        #expect(try read(reader, at: 51 * Self.smallBlock) == Data(repeating: 51, count: 16))
        #expect(server.requestCount(Self.file) == requests)
    }

    @Test
    func `malformed range offsets never reach the cache`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(2)], entityTag: "\"one\"")
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, concurrency: .adaptive())
        let reader = try openReader(source)
        defer { reader.cancel() }
        server.corruptRanges()
        #expect(throws: URLError.self) { try read(reader, at: 0) }
        await #expect(throws: URLError.self) {
            try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, concurrency: .fixed(4))
        }
    }

    @Test(arguments: ["playlist.m3u8", "media.mpd"])
    func `playlist redirects cannot enter a parallel reader`(name: String) async throws {
        let server = try LoopbackMediaServer(resources: [name: media(2)], entityTag: "\"one\"", redirects: ["entry": name])
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent("entry")
        await #expect(throws: URLError.self) {
            try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, concurrency: .adaptive())
        }
        #expect(server.requestCount(name) == 0)
    }

    @Test(arguments: [429, 503])
    func `retry after suspends the whole window and retries on demand`(status: Int) async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(4)], entityTag: "\"one\"")
        defer { server.stop() }
        server.reject(attempt: 2, status: status, retryAfter: "1")
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, concurrency: .adaptive())
        let reader = try openReader(source)
        defer { reader.cancel() }
        let start = ContinuousClock.now
        #expect(try read(reader, at: 0) == Data(count: 16))
        #expect(start.duration(to: .now) >= .seconds(1))
        #expect(server.respondedWithError(status))
        #expect(server.requestCount(Self.file) <= 4)
    }

    @Test
    func `probe retries are bounded and excessive server delays fail closed`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(2)], entityTag: "\"one\"")
        defer { server.stop() }
        server.reject(attempt: 1, status: 503, retryAfter: "0")
        server.reject(attempt: 3, status: 429, retryAfter: "300")
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, concurrency: .adaptive())
        let reader = try openReader(source)
        defer { reader.cancel() }
        #expect(throws: URLError.self) { try read(reader, at: 0) }
        #expect(server.requestCount(Self.file) == 3)
    }

    @Test
    func `cancelling during a server delay wakes the cursor`() async throws {
        let server = try LoopbackMediaServer(resources: [Self.file: media(4)], entityTag: "\"one\"")
        defer { server.stop() }
        server.reject(attempt: 2, status: 429, retryAfter: "60")
        let url = try await server.start().appendingPathComponent(Self.file)
        let source = try await MPVMediaSource.cachedHTTP(URLRequest(url: url), maximumBytes: 65536, concurrency: .sequential)
        let reader = try openReader(source)
        let pending = Task.detached { try read(reader, at: 0) }
        try await eventually("the server returns a rate limit") { server.respondedWithError(429) }
        reader.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(server.requestCount(Self.file) == 2)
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
        let pending = Task.detached {
            var buffer = Data(count: Self.smallBlock)
            return try buffer.withUnsafeMutableBytes { try reader.read(at: 0, into: $0) }
        }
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

    @MainActor
    private func rawAudioPlayer() -> MPVPlayer {
        MPVPlayer(configuration: .init(additionalOptions: [
            "ao": "null",
            "demuxer": "rawaudio",
            "demuxer-rawaudio-channels": "stereo",
            "demuxer-rawaudio-format": "s16le",
            "demuxer-rawaudio-rate": "48000"
        ], cache: .init(mode: .disabled)))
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
