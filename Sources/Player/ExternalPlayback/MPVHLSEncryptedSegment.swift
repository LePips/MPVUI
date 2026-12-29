import CommonCrypto
import CryptoKit
import Foundation

/// One HTTP response's CBC state, used exclusively on the media server's serial queue.
final class MPVHLSEncryptedSegment: @unchecked Sendable {

    private static let blockSize = Int(kCCBlockSizeAES128)
    private let file: FileHandle
    private let range: Range<Int>
    private var cryptor: CCCryptorRef?
    private var remaining: Int
    private var offset = 0

    init?(file: FileHandle, plaintextCount: Int, range: Range<Int>, key: SymmetricKey, iv: Data) {
        guard (0 ... 512 * 1024 * 1024).contains(plaintextCount),
              range.lowerBound >= 0, range.upperBound <= Self.ciphertextCount(for: plaintextCount),
              key.bitCount == 128, iv.count == Self.blockSize else { return nil }

        var cryptor: CCCryptorRef?
        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                CCCryptorCreate(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding),
                    keyBytes.baseAddress,
                    keyBytes.count,
                    ivBytes.baseAddress,
                    &cryptor
                )
            }
        }
        guard status == kCCSuccess, let cryptor else { return nil }

        self.file = file
        self.range = range
        self.cryptor = cryptor
        remaining = plaintextCount
    }

    deinit {
        releaseCryptor()
    }

    static func ciphertextCount(for plaintextCount: Int) -> Int {
        // PKCS#7 adds a full padding block when the input is already aligned.
        (plaintextCount / blockSize + 1) * blockSize
    }

    /// Returns an empty chunk while advancing to a range, or nil on completion or failure.
    func nextChunk() -> Data? {
        guard let cryptor, !range.isEmpty else { return nil }

        // CBC chains from the beginning of the file, even for a suffix request.
        // Limit work per turn and stop reading once the requested blocks are available.
        let input: Data?
        if remaining > 0 {
            let limit = min(remaining, 256 * 1024, range.upperBound - offset + Self.blockSize - 1)
            guard let bytes = try? file.read(upToCount: limit), !bytes.isEmpty else {
                releaseCryptor()
                return nil
            }

            remaining -= bytes.count
            input = bytes
        } else {
            input = nil
        }

        var output = Data(count: (input?.count ?? 0) + Self.blockSize)
        var written = 0
        let status = output.withUnsafeMutableBytes { destination in
            guard let input else {
                return CCCryptorFinal(cryptor, destination.baseAddress, destination.count, &written)
            }

            return input.withUnsafeBytes { source in
                CCCryptorUpdate(cryptor, source.baseAddress, source.count, destination.baseAddress, destination.count, &written)
            }
        }
        let start = offset
        offset += written
        if status != kCCSuccess || input == nil || offset >= range.upperBound {
            releaseCryptor()
        }
        guard status == kCCSuccess else { return nil }
        guard offset > range.lowerBound else { return Data() }

        return output[max(0, range.lowerBound - start) ..< min(written, range.upperBound - start)]
    }

    private func releaseCryptor() {
        if let cryptor {
            CCCryptorRelease(cryptor)
            self.cryptor = nil
        }
    }
}
