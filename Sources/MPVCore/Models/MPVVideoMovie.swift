import Foundation

/// A QuickTime video track with one chunk of fixed-size, independently decodable DPX samples.
enum MPVVideoMovie {

    private enum InvalidMovie: LocalizedError {

        case format
        case length

        var errorDescription: String? {
            switch self {
            case .format: "The video dimensions, frame rate, or sample size cannot be represented by QuickTime."
            case .length: "The video must fit in a signed 64-bit stream with at most 4,294,967,295 frames."
            }
        }
    }

    static func header(width: Int, height: Int, rate: Int, scale: Int, frameCount: Int64, sampleBytes: Int) throws -> Data {
        guard let w = UInt16(exactly: width), w > 0, let h = UInt16(exactly: height), h > 0,
              (1 ... Int(Int32.max)).contains(rate), (1 ... Int(Int32.max)).contains(scale),
              let sampleSize = UInt32(exactly: sampleBytes), sampleSize > 0 else { throw InvalidMovie.format }
        guard let count = UInt32(exactly: frameCount) else { throw InvalidMovie.length }

        let (payload, overflow) = frameCount.multipliedReportingOverflow(by: Int64(sampleBytes))
        guard !overflow else { throw InvalidMovie.length }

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

        func prefix(chunkOffset: UInt32) -> Data {
            let stco = box("stco", count == 0 ? words(0, 0) : words(0, 1, chunkOffset))
            let minf = box("minf", vmhd + dinf + box("stbl", sampleTables + stco))
            let trak = box("trak", tkhd + box("mdia", mdhd + hdlr + minf))
            return ftyp + box("moov", mvhd + trak)
        }

        // The chunk starts immediately after the extended-size mdat header. Its offset
        // fits in 32 bits even when the samples following it span more than 4 GiB.
        let headerSize = prefix(chunkOffset: 0).count + 16
        guard payload <= Int64.max - Int64(headerSize) else { throw InvalidMovie.length }

        let mdat = words(1) + Data("mdat".utf8) + bytes(UInt64(payload) + 16)
        return prefix(chunkOffset: UInt32(headerSize)) + mdat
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
