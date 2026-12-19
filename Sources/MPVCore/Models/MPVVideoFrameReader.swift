import Foundation

/// A finite, seekable source of progressive, square-pixel RGB video at a constant frame rate.
/// Supply an independent reader for each open through ``MPVMediaSource/rgb24(open:)``.
public protocol MPVVideoFrameReader: AnyObject, Sendable {

    /// The fixed frame width in pixels. Both dimensions must be positive, fit in 16 bits, and fit the decoder's image size limit.
    var width: Int { get }
    /// The fixed frame height in pixels.
    var height: Int { get }
    /// The positive 32-bit numerator of the frame rate in frames per second, such as 30000 for 30000/1001 fps.
    var frameRateNumerator: Int { get }
    /// The positive 32-bit denominator of the frame rate. Defaults to 1.
    var frameRateDenominator: Int { get }
    /// The total number of frames, fixed for this reader. The movie stores a 32-bit count and the demuxer indexes each frame.
    var frameCount: Int64 { get }

    /// Writes one complete frame at the given zero-based position. Calls are serialized on native threads.
    /// Supply full-range BT.709 RGB in row-major order, starting at the top left. Each pixel occupies three
    /// consecutive bytes (red, green, blue). The buffer holds exactly `width × height × 3` bytes.
    /// Repeated reads of the same frame should return the same pixels. Throw to report a read failure to the player.
    func readFrame(at frame: Int64, into buffer: UnsafeMutableBufferPointer<UInt8>) throws

    /// Interrupts a pending read and returns promptly. May run concurrently with a read.
    func cancel()
}

public extension MPVVideoFrameReader {

    /// Uses whole frames per second.
    var frameRateDenominator: Int {
        1
    }

    /// Readers whose operations finish promptly can use the default implementation.
    func cancel() {}
}

public extension MPVMediaSource {

    /// Plays generated RGB frames. Each native open creates a fresh reader over the same timeline.
    /// Frames are requested on demand during playback and seeking. The core supplies the container and frame headers.
    /// The factory and reader run on native threads and must avoid synchronous calls into the owning session.
    ///
    /// ```swift
    /// let source = MPVMediaSource.rgb24 { ColorBarsReader() }
    /// player.load(source)
    /// ```
    static func rgb24(open: @escaping @Sendable () throws -> any MPVVideoFrameReader) -> Self {
        Self(filename: "video.mov") { try RGB24Stream(open()) }
    }
}

/// Presents fixed-size DPX images in a seekable QuickTime movie. The reader only sees packed RGB pixels.
private final class RGB24Stream: MPVSeekableStream, @unchecked Sendable {

    private struct InvalidDimensions: LocalizedError {

        var errorDescription: String? {
            "The video dimensions exceed the supported RGB frame size or are nonpositive."
        }
    }

    let byteCount: Int64
    private let reader: any MPVVideoFrameReader
    private let movieHeader: Data
    private let imageHeader: Data
    private let sampleBytes: Int
    private let rowBytes: Int
    private let stride: Int
    private let height: Int

    // Native reads are serialized. Allocate the one-frame cache on the first pixel read.
    private lazy var pixels = Data(count: stride * height)
    private var cachedFrame: Int64?

    init(_ reader: any MPVVideoFrameReader) throws {
        let width = reader.width
        let height = reader.height
        // FFmpeg's av_image_check_size requires (w + 128) * (h + 128) * 8 to fit in a signed int.
        guard width > 0, height > 0, width <= Int(Int32.max), height <= Int(Int32.max),
              Int64(width) + 128 <= Int64(Int32.max - 1) / 8 / (Int64(height) + 128) else { throw InvalidDimensions() }

        self.height = height
        rowBytes = width * 3
        stride = (rowBytes + 3) & ~3
        let imageHeaderSize = 1664 // SMPTE ST 268 generic header.
        sampleBytes = imageHeaderSize + stride * height
        let frameCount = reader.frameCount
        movieHeader = try MPVVideoMovie.header(
            width: width,
            height: height,
            rate: reader.frameRateNumerator,
            scale: reader.frameRateDenominator,
            frameCount: frameCount,
            sampleBytes: sampleBytes
        )
        byteCount = Int64(movieHeader.count) + frameCount * Int64(sampleBytes)
        imageHeader = Self.dpxHeader(size: imageHeaderSize, width: width, height: height, sampleBytes: sampleBytes)
        self.reader = reader
    }

    private static func dpxHeader(size: Int, width: Int, height: Int, sampleBytes: Int) -> Data {
        var header = Data(count: size)
        func write(_ value: some FixedWidthInteger, at offset: Int) {
            withUnsafeBytes(of: value.bigEndian) { bytes in
                header.replaceSubrange(offset ..< offset + bytes.count, with: bytes)
            }
        }

        header.replaceSubrange(0 ..< 4, with: "SDPX".utf8) // Big-endian DPX.
        write(UInt32(size), at: 4)
        header.replaceSubrange(8 ..< 12, with: "V1.0".utf8)
        write(UInt32(sampleBytes), at: 16)
        write(UInt32(1), at: 20) // Original image.
        write(UInt32(size), at: 24) // Generic section size.
        write(UInt32.max, at: 660) // No encryption.

        write(UInt16(1), at: 770) // One image element, default left-to-right/top-to-bottom orientation.
        write(UInt32(width), at: 772)
        write(UInt32(height), at: 776)
        write(UInt32(255), at: 792) // Full-range white reference.
        write(Float(1).bitPattern, at: 796)
        header[800] = 50 // RGB.
        header[801] = 6 // BT.709 transfer.
        header[802] = 6 // BT.709 colorimetry.
        header[803] = 8 // Bits per component.
        write(UInt32(size), at: 808) // Image element offset.
        write(UInt32(1), at: 1628) // Pixel aspect ratio 1:1.
        write(UInt32(1), at: 1632)
        return header
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if offset < Int64(movieHeader.count) {
            return movieHeader.copyStreamBytes(at: Int(offset), into: buffer)
        }

        let position = offset - Int64(movieHeader.count)
        let sampleOffset = Int(position % Int64(sampleBytes))
        if sampleOffset < imageHeader.count {
            return imageHeader.copyStreamBytes(at: sampleOffset, into: buffer)
        }

        let frame = position / Int64(sampleBytes)
        if cachedFrame != frame {
            cachedFrame = nil
            try pixels.withUnsafeMutableBytes { bytes in
                let packed = UnsafeMutableRawBufferPointer(rebasing: bytes.prefix(rowBytes * height))
                try reader.readFrame(at: frame, into: packed.bindMemory(to: UInt8.self))
                if stride > rowBytes {
                    // Expand in place from the last row so DPX's word alignment never overwrites unread pixels.
                    for row in (0 ..< height).reversed() {
                        let destination = bytes.baseAddress!.advanced(by: row * stride)
                        destination.copyMemory(from: bytes.baseAddress!.advanced(by: row * rowBytes), byteCount: rowBytes)
                        destination.advanced(by: rowBytes).initializeMemory(as: UInt8.self, repeating: 0, count: stride - rowBytes)
                    }
                }
            }
            cachedFrame = frame
        }
        return pixels.copyStreamBytes(at: sampleOffset - imageHeader.count, into: buffer)
    }

    func cancel() {
        reader.cancel()
    }
}
