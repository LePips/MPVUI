import Foundation
import MPVCore
import Synchronization
import Testing

@Suite(.tags(.unit))
struct MPVVideoFrameReaderTests {

    private final class Frames: MPVVideoFrameReader {

        let width: Int
        let height: Int
        let frameRateNumerator: Int
        let frameRateDenominator: Int
        let frameCount: Int64
        let requested = Mutex<[Int64]>([])
        let lastDestination = Mutex<Int?>(nil)
        let cancelled = Mutex(false)

        init(width: Int = 4, height: Int = 2, numerator: Int = 30000, denominator: Int = 1001, count: Int64 = 3) {
            self.width = width
            self.height = height
            frameRateNumerator = numerator
            frameRateDenominator = denominator
            frameCount = count
        }

        func readFrame(at frame: Int64, into buffer: UnsafeMutableBufferPointer<UInt8>) throws {
            if cancelled.withLock({ $0 }) {
                throw CancellationError()
            }
            requested.withLock { $0.append(frame) }
            lastDestination.withLock { $0 = Int(bitPattern: buffer.baseAddress) }
            #expect((0 ..< frameCount).contains(frame))
            #expect(buffer.count == width * height * 3)
            for byte in buffer.indices {
                buffer[byte] = UInt8(frame % 100) + UInt8(byte)
            }
        }

        func cancel() {
            cancelled.withLock { $0 = true }
        }
    }

    @Test(arguments: [1, 2, 3, 4])
    func `unaligned byte reads preserve image headers and pad each packed RGB row to a word`(width: Int) throws {
        let reader = Frames(width: width)
        let source = MPVMediaSource.rgb24 { reader }
        #expect(source.url.pathExtension == "mov")
        let stream = try open(source)
        let movie = try readHeader(stream)
        let image = try read(stream, at: Int64(movie.count), count: 1664)
        let rowBytes = width * 3
        let stride = (rowBytes + 3) & ~3
        let sampleBytes = 1664 + stride * reader.height
        #expect(image.count == 1664 && image.starts(with: "SDPX".utf8))
        #expect(integer(in: image, at: 4) == 1664)
        #expect(integer(in: image, at: 16) == sampleBytes)
        #expect(integer(in: image, at: 772) == width && integer(in: image, at: 776) == reader.height)
        #expect(image[800 ..< 804] == Data([50, 6, 6, 8]))
        #expect(integer(in: image, at: 808) == 1664)
        #expect(reader.requested.withLock { $0.isEmpty })

        var expected = movie
        for frame in 0 ..< Int(reader.frameCount) {
            expected.append(image)
            for row in 0 ..< reader.height {
                let start = row * rowBytes
                expected.append(contentsOf: (start ..< start + rowBytes).map { UInt8(frame + $0) })
                expected.append(Data(count: stride - rowBytes))
            }
        }
        #expect(stream.byteCount == Int64(expected.count))
        for frame in (0 ..< Int(reader.frameCount)).reversed() {
            let firstPixel = movie.count + frame * sampleBytes + image.count
            for offset in (firstPixel - 2 ..< firstPixel + stride * reader.height).reversed() {
                for capacity in [1, 7, 23] {
                    let chunk = try read(stream, at: Int64(offset), count: min(capacity, expected.count - offset))
                    #expect(!chunk.isEmpty && chunk == expected[offset ..< offset + chunk.count])
                }
            }
        }
        #expect(reader.requested.withLock { $0 } == [2, 1, 0])
    }

    @Test(arguments: [3, 4], [0, 1])
    func `whole frames fill the caller's buffer directly and partial reads reuse cached pixels`(width: Int, extra: Int) throws {
        let reader = Frames(width: width, height: 3)
        let stream = try open(.rgb24 { reader })
        let first = try Int64(readHeader(stream).count + 1664)
        let rowBytes = width * 3
        let stride = (rowBytes + 3) & ~3
        let length = stride * reader.height
        let second = first + Int64(1664 + length)

        var bytes = Data(repeating: 255, count: length + 2)
        try bytes.withUnsafeMutableBytes { raw in
            let destination = UnsafeMutableRawBufferPointer(rebasing: raw[1 ..< 1 + length + extra])
            let written = try stream.read(at: second, into: destination)
            #expect(written == length)
            #expect(reader.lastDestination.withLock { $0 } == Int(bitPattern: destination.baseAddress))
        }
        var expected = Data([255])
        for row in 0 ..< reader.height {
            expected.append(contentsOf: (0 ..< rowBytes).map { UInt8(1 + row * rowBytes + $0) })
            expected.append(Data(count: stride - rowBytes))
        }
        expected.append(255)
        #expect(bytes == expected)

        #expect(try read(stream, at: first + 1, count: length).count == length - 1)
        #expect(try read(stream, at: first, count: 2) == Data([0, 1]))
        #expect(reader.requested.withLock { $0 } == [1, 0])

        // A direct read of a different frame retires the scratch image and its identity.
        #expect(try read(stream, at: second, count: length) == expected.dropFirst().dropLast())
        #expect(try read(stream, at: first, count: 2) == Data([0, 1]))
        #expect(reader.requested.withLock { $0 } == [1, 0, 1, 0])
    }

    @Test
    func `opens cache and cancel independently and forward reader errors`() throws {
        let readers = Mutex<[Frames]>([])
        let source = MPVMediaSource.rgb24 {
            let reader = Frames()
            readers.withLock { $0.append(reader) }
            return reader
        }
        let first = try open(source)
        let second = try open(source)
        let pixels = try Int64(readHeader(first).count + 1664)
        #expect(try read(first, at: pixels, count: 1) == Data([0]))
        #expect(try read(first, at: pixels + 1, count: 1) == Data([1]))
        first.cancel()
        #expect(throws: CancellationError.self) { try read(first, at: pixels + 1664 + 24, count: 1) }
        #expect(try read(second, at: pixels, count: 1) == Data([0]))
        let requests = readers.withLock { $0.map { reader in reader.requested.withLock { $0 } } }
        #expect(requests == [[0], [0]])
    }

    @Test
    func `MOV sample size includes the DPX header when checking the index limit`() throws {
        let reader = Frames(width: 12800, height: 13980, count: 1)
        let stream = try open(.rgb24 { reader })
        let movie = try readHeader(stream)
        #expect(stream.byteCount == Int64(movie.count + 1664 + reader.width * reader.height * 3))
        #expect(reader.requested.withLock { $0.isEmpty })

        // One more row leaves just 512 bytes below 512 MiB for the 1664-byte header.
        let oversized = Frames(width: 12800, height: 13981, count: 1)
        #expect(throws: (any Error).self) { try open(.rgb24 { oversized }) }
        #expect(oversized.requested.withLock { $0.isEmpty })
    }

    @Test
    func `frame count supports empty and long timelines and checks invalid layouts before allocation`() throws {
        let empty = try open(.rgb24 { Frames(count: 0) })
        let emptyHeader = try readHeader(empty)
        #expect(empty.byteCount == Int64(emptyHeader.count))
        let emptyTable = try #require(emptyHeader.range(of: Data("stco".utf8)))
        #expect(integer(in: emptyHeader, at: emptyTable.upperBound + 4) == 0)
        let count: Int64 = 89_478_485
        let reader = Frames(count: count)
        let long = try open(.rgb24 { reader })
        let movie = try readHeader(long)
        let table = try #require(movie.range(of: Data("stco".utf8)))
        #expect(integer(in: movie, at: table.upperBound + 4) == 1)
        #expect(integer(in: movie, at: table.upperBound + 8) == movie.count)
        #expect(long.byteCount == Int64(movie.count) + count * (1664 + 24))
        #expect(try read(long, at: long.byteCount - 1, count: 1) == Data([UInt8((count - 1) % 100) + 23]))
        #expect(reader.requested.withLock { $0 } == [count - 1])

        for invalid in [
            Frames(width: 0),
            Frames(height: -2),
            Frames(width: .max),
            Frames(width: 65536),
            Frames(width: 32768, height: 32768),
            Frames(numerator: 0),
            Frames(denominator: 0),
            Frames(numerator: .max),
            Frames(count: -1),
            Frames(count: count + 1),
        ] {
            #expect(throws: (any Error).self) { try open(.rgb24 { invalid }) }
        }
    }

    private func readHeader(_ stream: any MPVSeekableStream) throws -> Data {
        try read(stream, at: 0, count: Int(min(stream.byteCount, 8192)))
    }

    private func integer(in bytes: Data, at offset: Int) -> Int {
        bytes[offset ..< offset + 4].reduce(0) { ($0 << 8) | Int($1) }
    }

    private func open(_ source: MPVMediaSource) throws -> any MPVSeekableStream {
        let factory = try #require(source.open)
        return try factory()
    }

    private func read(_ stream: any MPVSeekableStream, at offset: Int64, count: Int) throws -> Data {
        // A pre-zeroed buffer would hide unwritten padding.
        var bytes = Data(repeating: 255, count: count)
        let length = try bytes.withUnsafeMutableBytes { try stream.read(at: offset, into: $0) }
        return bytes.prefix(length)
    }
}
