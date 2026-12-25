import Foundation

/// A finite, seekable source of interleaved Float32 audio. Frame positions are absolute.
/// Supply a fresh reader per open through ``MPVMediaSource/pcmFloat32(open:)``.
public protocol MPVPCMReader: AnyObject, Sendable {

    /// The fixed sample rate in Hz, in the positive Int32 range supported by the decoder.
    var sampleRate: Int { get }
    /// The number of interleaved channels per frame, from 1 through 64.
    var channelCount: Int { get }
    /// The total number of sample frames, fixed for this reader.
    var frameCount: Int64 { get }

    /// Fills up to `buffer.count / channelCount` whole frames starting at `frame`.
    /// Return a positive number of frames written. Short reads are valid. Throw on failure.
    /// Calls are serialized, with a nonempty buffer bounded by the remaining frames. Repeated reads should return the same samples.
    func readFrames(at frame: Int64, into buffer: UnsafeMutableBufferPointer<Float>) throws -> Int

    /// Interrupts a pending read and returns promptly. May run concurrently with a read.
    func cancel()
}

public extension MPVPCMReader {

    /// Readers whose operations finish promptly can use the default implementation.
    func cancel() {}
}

public extension MPVMediaSource {

    /// Plays generated PCM as primary media or an external audio track. The factory runs on a native reader thread.
    /// Each open starts an independent reader over the same timeline. Audio is requested on demand, including after seeks.
    ///
    /// ```swift
    /// let source = MPVMediaSource.pcmFloat32 { try InstrumentalReader(song: song) }
    /// let track = MPVExternalTrack(source: source, type: .audio, title: "Instrumental")
    /// try await player.loadExternalTrack(track)
    /// ```
    static func pcmFloat32(open: @escaping @Sendable () throws -> any MPVPCMReader) -> Self {
        var source = Self(filename: "audio.caf") { try PCMStream(open()) }
        source.streamPolicy = .generatedAudio
        return source
    }
}

/// Maps arbitrary byte reads to bounded, whole-frame reads. CAF carries a 64-bit data length.
private final class PCMStream: MPVSeekableStream, @unchecked Sendable {

    private enum InvalidPCM: LocalizedError {

        case format
        case length
        case frameCount(Int)

        var errorDescription: String? {
            switch self {
            case .format: "PCM requires a positive 32-bit sample rate and 1 to 64 interleaved channels."
            case .length: "The PCM frame count exceeds the supported byte range or is negative."
            case let .frameCount(count): "The PCM reader returned an invalid frame count (\(count))."
            }
        }
    }

    private static let readLimit = 64 * 1024

    let byteCount: Int64
    private let reader: any MPVPCMReader
    private let channels: Int
    private let frameBytes: Int
    private let header: Data
    // Native reads are serialized. Cancellation never touches the partial sample frame.
    private var fragment: [Float] = []
    private var fragmentFrame: Int64?

    init(_ reader: any MPVPCMReader) throws {
        let channels = reader.channelCount
        let rate = reader.sampleRate
        guard (1 ... Int(Int32.max)).contains(rate), (1 ... 64).contains(channels) else { throw InvalidPCM.format }

        let frameBytes = channels * MemoryLayout<Float>.size
        let frames = reader.frameCount
        let (audioBytes, overflow) = frames.multipliedReportingOverflow(by: Int64(frameBytes))
        guard frames >= 0, !overflow, audioBytes <= Int64.max - 68 else { throw InvalidPCM.length }

        var header = Data()
        func write(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.bigEndian) { header.append(contentsOf: $0) }
        }
        header.append(contentsOf: "caff".utf8)
        write(UInt16(1))
        write(UInt16(0))
        header.append(contentsOf: "desc".utf8)
        write(Int64(32))
        write(Double(rate).bitPattern)
        header.append(contentsOf: "lpcm".utf8)
        #if _endian(little)
        write(UInt32(3)) // CAF LPCM flags: floating point, little-endian.
        #else
        write(UInt32(1))
        #endif
        write(UInt32(frameBytes))
        write(UInt32(1))
        write(UInt32(channels))
        write(UInt32(32))
        header.append(contentsOf: "data".utf8)
        write(audioBytes + 4)
        write(UInt32(0)) // Edit count.

        self.reader = reader
        self.channels = channels
        self.frameBytes = frameBytes
        self.header = header
        byteCount = Int64(header.count) + audioBytes
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if offset < header.count {
            return header.copyStreamBytes(at: Int(offset), into: buffer)
        }

        let audioOffset = offset - Int64(header.count)
        let frame = audioOffset / Int64(frameBytes)
        let skip = Int(audioOffset % Int64(frameBytes))
        // End on a frame boundary whenever possible, so the next read needn't regenerate a partial frame.
        let bytes = min(buffer.count, Self.readLimit - skip)
        let frames = (skip + bytes) / frameBytes
        if frames == 0 || fragmentFrame == frame {
            if fragmentFrame != frame {
                fragmentFrame = nil
                if fragment.isEmpty {
                    fragment = Array(repeating: 0, count: channels)
                }
                _ = try fragment.withUnsafeMutableBufferPointer { try readFrameBytes(at: frame, into: $0) }
                fragmentFrame = frame
            }
            let count = min(bytes, frameBytes - skip)
            fragment.withUnsafeBytes { buffer.copyMemory(from: .init(rebasing: $0[skip ..< skip + count])) }
            return count
        }
        if skip == 0, Int(bitPattern: buffer.baseAddress).isMultiple(of: MemoryLayout<Float>.alignment) {
            let destination = UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(frames * frameBytes))
            return try destination.withMemoryRebound(to: Float.self) { try readFrameBytes(at: frame, into: $0) }
        }

        // A byte seek or an unaligned destination needs temporary aligned storage.
        return try withUnsafeTemporaryAllocation(of: Float.self, capacity: frames * channels) { samples in
            let written = try readFrameBytes(at: frame, into: samples)
            let count = min(bytes, written - skip)
            let raw = UnsafeRawBufferPointer(samples)
            buffer.copyMemory(from: .init(rebasing: raw[skip ..< skip + count]))
            return count
        }
    }

    func cancel() {
        reader.cancel()
    }

    private func readFrameBytes(at frame: Int64, into samples: UnsafeMutableBufferPointer<Float>) throws -> Int {
        let written = try reader.readFrames(at: frame, into: samples)
        guard (1 ... samples.count / channels).contains(written) else { throw InvalidPCM.frameCount(written) }

        return written * frameBytes
    }
}
