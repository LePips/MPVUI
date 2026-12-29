import Foundation
import MPVCore
import Synchronization
import Testing

@Suite(.tags(.unit))
struct MPVMediaSourceTests {

    private final class Samples: MPVPCMReader {

        let sampleRate: Int
        let channelCount: Int
        let frameCount: Int64
        let shortReads: Bool
        let reportedFrames: Int?
        let cancelled = Mutex(false)
        let requests = Mutex<[Int64]>([])

        init(rate: Int = 48000, channels: Int = 2, frames: Int64 = 4, shortReads: Bool = true, reportedFrames: Int? = nil) {
            sampleRate = rate
            channelCount = channels
            frameCount = frames
            self.shortReads = shortReads
            self.reportedFrames = reportedFrames
        }

        func readFrames(at frame: Int64, into buffer: UnsafeMutableBufferPointer<Float>) throws -> Int {
            requests.withLock { $0.append(frame) }
            #expect(buffer.count.isMultiple(of: channelCount))
            #expect(frame >= 0 && frame + Int64(buffer.count / channelCount) <= frameCount)
            let frames = shortReads ? 1 : buffer.count / channelCount
            for index in 0 ..< frames * channelCount {
                let position = frame + Int64(index / channelCount)
                buffer[index] = Float(position % 13) + Float(index % channelCount) / Float(channelCount)
            }
            return reportedFrames ?? frames
        }

        func cancel() {
            cancelled.withLock { $0 = true }
        }
    }

    @Test
    @MainActor
    func `generated audio loops through an independent reader without restarting the incoming item`() async throws {
        let source = MPVMediaSource.pcmFloat32 { Samples(frames: 72000, shortReads: false) }
        let queue = MPVAudioQueue(
            settings: .init(additionalOptions: ["ao": "null"], isLoopingEnabled: true),
            platform: .init(),
            crossfadeDuration: .seconds(3)
        )
        defer { queue.stop() }
        queue.load([source])
        let generation = queue.snapshot.generation
        let deadline = ContinuousClock.now + .seconds(6)
        var overlapped = false
        while queue.snapshot.generation == generation, ContinuousClock.now < deadline {
            if let error = queue.snapshot.error ?? queue.nextItemError {
                throw error
            }
            if (queue.crossfadeProgress ?? 0) > 0 {
                overlapped = true
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(overlapped && queue.snapshot.generation > generation)
        #expect(queue.snapshot.position > .milliseconds(150))
        #expect(queue.currentIndex == 0 && queue.nextIndex == 0)
    }

    @Test
    func `PCM fragments reuse one sample frame until the next frame is requested`() throws {
        let samples = Samples()
        let stream = try open(.pcmFloat32 { samples })
        let expected = [Float(0), 0.5, 1, 1.5].withUnsafeBytes { Data($0) }
        var bytes = Data()
        for index in expected.indices {
            try bytes.append(read(stream, at: 68 + Int64(index), count: 1))
        }
        #expect(bytes == expected)
        #expect(samples.requests.withLock { $0 } == [0, 1])
    }

    @Test
    func `PCM fills whole frames directly and supports a misaligned destination on the next read`() throws {
        let stream = try open(.pcmFloat32 { Samples(channels: 3, frames: 5, shortReads: false) })
        let expected = (0 ..< 15).map { Float($0 / 3) + Float($0 % 3) / 3 }
        let bytes = expected.withUnsafeBytes { Data($0) }
        var storage = [Float](repeating: -1, count: 10)
        try storage.withUnsafeMutableBytes { raw in
            // Eight samples fit only two complete three-channel frames.
            let first = try stream.read(at: 68, into: .init(rebasing: raw.prefix(32)))
            try #require(first == 24)
            #expect(Data(raw.prefix(first)) == bytes.prefix(first))
            #expect(raw.load(fromByteOffset: first, as: Float.self) == -1)

            let destination = UnsafeMutableRawBufferPointer(rebasing: raw[1 ..< 37])
            let remaining = try stream.read(at: 68 + Int64(first), into: destination)
            #expect(remaining == destination.count && Data(destination) == bytes.dropFirst(first))

            let partial = try stream.read(at: 69, into: .init(rebasing: raw.prefix(32)))
            #expect(partial == 23 && Data(raw.prefix(partial)) == bytes[1 ..< 24])
        }
    }

    @Test
    func `data slices preserve their bounds and source identity across opens`() throws {
        let original = Data(0 ..< 8)
        let data = original[2 ..< 7]
        let source = MPVMediaSource(data: data, filename: "same #?.srt")
        let copy = source
        #expect(copy == source)
        #expect(copy != MPVMediaSource(data: data, filename: "same #?.srt"))
        #expect(copy.url.lastPathComponent == "same #?.srt")
        let open = try #require(source.open)
        let first = try open()
        let second = try open()
        #expect(first !== second && first.byteCount == 5)
        first.cancel()
        #expect(try read(second, at: 2, count: 3) == Data([4, 5, 6]))
    }

    @Test(arguments: [1, 2, 6])
    func `PCM preserves every byte across unaligned reads and short frame returns`(channels: Int) throws {
        let reader = Samples(channels: channels)
        let source = MPVMediaSource.pcmFloat32 { reader }
        let stream = try open(source)
        let header = try read(stream, at: 0, count: 70)
        #expect(header.count == 68 && header.starts(with: "caff".utf8))
        #expect(header[28 ..< 32] == Data("lpcm".utf8))
        let expected = (0 ..< 4 * channels).map { Float($0 / channels) + Float($0 % channels) / Float(channels) }
        let bytes = expected.withUnsafeBytes { Data($0) }
        #expect(stream.byteCount == Int64(header.count + bytes.count))
        for offset in bytes.indices.reversed() {
            let chunk = try read(stream, at: Int64(header.count + offset), count: min(17, bytes.count - offset))
            #expect(!chunk.isEmpty && chunk == bytes[offset ..< offset + chunk.count])
        }
        stream.cancel()
        #expect(reader.cancelled.withLock { $0 })
    }

    @Test
    func `PCM supports empty and large timelines and rejects unrepresentable formats`() throws {
        let frames: Int64 = 1 << 31
        let stream = try open(.pcmFloat32 { Samples(frames: frames) })
        #expect(stream.byteCount == 68 + frames * 8)
        let header = try read(stream, at: 0, count: 68)
        let chunkSize = header[56 ..< 64].reduce(Int64(0)) { ($0 << 8) | Int64($1) }
        #expect(chunkSize == frames * 8 + 4)
        let last = try read(stream, at: stream.byteCount - 3, count: 3)
        let expected = Float((frames - 1) % 13) + 0.5
        #expect(last == withUnsafeBytes(of: expected) { Data($0.suffix(3)) })
        let empty = try open(.pcmFloat32 { Samples(frames: 0) })
        #expect(empty.byteCount == 68)
        for invalid in [Samples(rate: 0), Samples(channels: 0), Samples(channels: 65), Samples(frames: -1), Samples(frames: .max)] {
            let source = MPVMediaSource.pcmFloat32 { invalid }
            #expect(throws: (any Error).self) { try open(source) }
        }
    }

    @Test(arguments: [-1, 0, 2])
    func `PCM rejects invalid frame counts for partial and complete reads`(count: Int) throws {
        let stream = try open(.pcmFloat32 { Samples(reportedFrames: count) })
        #expect(throws: (any Error).self) { try read(stream, at: 69, count: 1) }
        #expect(throws: (any Error).self) { try read(stream, at: 68, count: 8) }
    }

    private func read(_ stream: any MPVSeekableStream, at offset: Int64, count: Int) throws -> Data {
        var bytes = Data(count: count)
        let length = try bytes.withUnsafeMutableBytes { try stream.read(at: offset, into: $0) }
        return bytes.prefix(length)
    }

    private func open(_ source: MPVMediaSource) throws -> any MPVSeekableStream {
        let factory = try #require(source.open)
        return try factory()
    }
}
