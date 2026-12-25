import Foundation

/// A QuickTime video track with one chunk of fixed-size, independently decodable DPX samples.
enum MPVVideoMovie {

    private enum InvalidMovie: LocalizedError {

        case format
        case length

        var errorDescription: String? {
            switch self {
            case .format: "The video dimensions, frame rate, or sample size are outside the supported QuickTime range."
            case .length: "The video must contain between 0 and \(MPVVideoMovie.maximumFrameCount) frames."
            }
        }
    }

    // FFmpeg's MOV demuxer allocates a single array of 24-byte AVIndexEntry records.
    // Each record stores a signed 30-bit sample size, and av_realloc caps the array at INT_MAX bytes.
    private static let maximumSampleSize = (1 << 29) - 1
    private static let maximumFrameCount = Int64(Int32.max) / 24

    static func header(width: Int, height: Int, rate: Int, scale: Int, frameCount: Int64, sampleBytes: Int) throws -> Data {
        guard let w = UInt16(exactly: width), w > 0, let h = UInt16(exactly: height), h > 0,
              (1 ... Int(Int32.max)).contains(rate), (1 ... Int(Int32.max)).contains(scale),
              (1 ... maximumSampleSize).contains(sampleBytes) else { throw InvalidMovie.format }
        guard (0 ... maximumFrameCount).contains(frameCount) else { throw InvalidMovie.length }

        let sampleSize = UInt32(sampleBytes)
        let count = UInt32(frameCount)
        let payload = UInt64(count) * UInt64(sampleSize)
        let duration = bytes(UInt64(count) * UInt64(scale))
        let matrix = words(0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000)
        // Version 1 time fields permit durations longer than UInt32 ticks.
        let clock = words(0x0100_0000, 0, 0, 0, 0, UInt32(rate)) + duration
        let mvhd = box("mvhd", clock + words(0x10000, 0x0100_0000, 0, 0) + matrix + words(0, 0, 0, 0, 0, 0, 2))
        let track = words(0x0100_0007, 0, 0, 0, 0, 1, 0) + duration + words(0, 0, 0, 0)
        let tkhd = box("tkhd", track + matrix + words(UInt32(w) << 16, UInt32(h) << 16))
        let mdhd = box("mdhd", clock + words(0))
        let hdlr = box("hdlr", words(0, 0) + Data("vide".utf8) + words(0, 0, 0) + Data([0]))
        let vmhd = box("vmhd", words(1, 0, 0))
        let dinf = box("dinf", box("dref", words(0, 1) + box("url ", words(1))))

        // VisualSampleEntry uses square pixels, 72 dpi, 24-bit color and no color table.
        let visual = words(0, 1, 0, 0, 0, 0) + bytes(w) + bytes(h) + words(0x0048_0000, 0x0048_0000, 0)
        let dpx = box("dpx ", visual + bytes(UInt16(1)) + Data(repeating: 0, count: 32) + words(0x0018_FFFF))
        let stsd = box("stsd", words(0, 1) + dpx)
        let stts = box("stts", count == 0 ? words(0, 0) : words(0, 1, count, UInt32(scale)))
        let stsc = box("stsc", count == 0 ? words(0, 0) : words(0, 1, 1, count, 1))
        let stsz = box("stsz", words(0, sampleSize, count))
        let sampleTables = stsd + stts + stsc + stsz
        let ftyp = box("ftyp", Data("qt  ".utf8) + words(0) + Data("qt  ".utf8))

        let stco = box("stco", count == 0 ? words(0, 0) : words(0, 1, 0))
        let minf = box("minf", vmhd + dinf + box("stbl", sampleTables + stco))
        let trak = box("trak", tkhd + box("mdia", mdhd + hdlr + minf))
        var header = ftyp + box("moov", mvhd + trak)
        let mdat = words(1) + Data("mdat".utf8) + bytes(payload + 16)
        // stco is the final box in moov. Fill its single offset in place
        // once the exact start of the sample payload is known.
        if count > 0 {
            let offset = UInt32(header.count + mdat.count)
            header.replaceSubrange((header.endIndex - 4)..., with: bytes(offset))
        }
        header.append(mdat)
        return header
    }

    private static func bytes(_ value: some FixedWidthInteger) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func words(_ fields: UInt32...) -> Data {
        fields.reduce(into: Data()) { $0.append(bytes($1)) }
    }

    private static func box(_ type: String, _ payload: Data) -> Data {
        words(UInt32(payload.count + 8)) + Data(type.utf8) + payload
    }
}
