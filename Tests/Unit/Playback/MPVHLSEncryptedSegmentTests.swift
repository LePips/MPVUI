import CommonCrypto
import CryptoKit
import Foundation
@testable import MPVUI
import Testing

@Suite(.tags(.unit))
struct MPVHLSEncryptedSegmentTests {

    private let key = SymmetricKey(size: .bits128)
    private let iv = Data(repeating: 0xA5, count: 16)

    @Test(arguments: [0, 1, 15, 16, 17, 262_143, 262_144, 262_145, 524_288])
    func `CBC segments round trip at block and chunk boundaries`(count: Int) throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let url = files.url.appendingPathComponent("media0.m4s")
        var plaintext = Data(repeating: 0x73, count: count)
        if count > 0 {
            plaintext[count - 1] = 0xFF
        }
        try plaintext.write(to: url)

        let size = MPVHLSEncryptedSegment.ciphertextCount(for: count)
        #expect(size == count + (16 - count % 16))
        let ciphertext = try encrypt(url, count: count, range: 0 ..< size)
        #expect(ciphertext.count == size)
        #expect(try decrypt(ciphertext) == plaintext)
    }

    @Test
    func `ranges match slices of the same encrypted segment including its padding`() throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let url = files.url.appendingPathComponent("media7.m4s")
        let chunk = 256 * 1024
        let count = chunk * 2 + 32
        try Data(repeating: 0x42, count: count).write(to: url)
        let size = MPVHLSEncryptedSegment.ciphertextCount(for: count)
        let full = try encrypt(url, count: count, range: 0 ..< size)
        try #require(full.count == size)

        for range in [
            0 ..< 1,
            5 ..< 21,
            16 ..< 32,
            (chunk - 1) ..< (chunk + 1),
            (chunk + 1) ..< (count - 1),
            count ..< size,
            (size - 1) ..< size,
        ] {
            #expect(try encrypt(url, count: count, range: range) == full[range])
        }
    }

    @Test
    func `invalid inputs and truncated files never produce a padded replacement`() throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let file = try FileHandle(forReadingFrom: files.write("init.mp4", contents: ""))
        let range = 0 ..< 16
        #expect(MPVHLSEncryptedSegment(file: file, plaintextCount: 0, range: range, key: .init(size: .bits256), iv: iv) == nil)
        #expect(MPVHLSEncryptedSegment(file: file, plaintextCount: 0, range: range, key: key, iv: Data()) == nil)
        #expect(MPVHLSEncryptedSegment(file: file, plaintextCount: 0, range: 0 ..< 17, key: key, iv: iv) == nil)
        #expect(MPVHLSEncryptedSegment(file: file, plaintextCount: -1, range: range, key: key, iv: iv) == nil)
        let truncated = try #require(MPVHLSEncryptedSegment(file: file, plaintextCount: 1, range: range, key: key, iv: iv))
        #expect(truncated.nextChunk() == nil)
        #expect(truncated.nextChunk() == nil)
    }

    private func encrypt(_ url: URL, count: Int, range: Range<Int>) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        let segment = try #require(MPVHLSEncryptedSegment(file: file, plaintextCount: count, range: range, key: key, iv: iv))
        var ciphertext = Data()
        var previous: UInt64 = 0
        while let bytes = segment.nextChunk() {
            let offset = try file.offset()
            try #require(offset - previous <= 256 * 1024)
            try #require(!bytes.isEmpty || offset > previous)
            ciphertext.append(bytes)
            previous = offset
        }
        #expect(segment.nextChunk() == nil)
        return ciphertext
    }

    private func decrypt(_ ciphertext: Data) throws -> Data {
        var plaintext = Data(count: ciphertext.count)
        var written = 0
        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                ciphertext.withUnsafeBytes { source in
                    plaintext.withUnsafeMutableBytes { destination in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            keyBytes.count,
                            ivBytes.baseAddress,
                            source.baseAddress,
                            source.count,
                            destination.baseAddress,
                            destination.count,
                            &written
                        )
                    }
                }
            }
        }
        try #require(status == kCCSuccess)
        return plaintext.prefix(written)
    }
}
