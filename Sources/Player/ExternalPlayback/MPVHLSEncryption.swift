import AVFoundation
import CryptoKit
import Foundation
import Synchronization

/// One content key per HLS window. Only AVFoundation receives the raw key.
final class MPVHLSEncryption: NSObject, AVContentKeySessionDelegate, Sendable {

    private let key = Mutex<SymmetricKey?>(SymmetricKey(size: .bits128))
    private let identifier = "mpv-key://session/\(UUID().uuidString)"
    private let session = AVContentKeySession(keySystem: .clearKey)
    private let ivKey = SymmetricKey(size: .bits256)

    override init() {
        super.init()
        session.setDelegate(self, queue: DispatchQueue(label: "com.lepips.MPVUI.content-keys"))
    }

    func asset(url: URL) -> AVURLAsset {
        let asset = AVURLAsset(url: url)
        // The recipient must be attached before AVPlayer loads any asset properties.
        session.addContentKeyRecipient(asset)
        return asset
    }

    func expire() {
        key.withLock { $0 = nil }
        session.setDelegate(nil, queue: nil)
        for recipient in session.contentKeyRecipients {
            session.removeContentKeyRecipient(recipient)
        }
        session.expire()
    }

    func accepts(_ identifier: Any?) -> Bool {
        // AVFoundation can deliver an HLS identifier as either NSString or NSURL.
        let value = (identifier as? URL)?.absoluteString ?? identifier as? String
        return value == self.identifier
    }

    func contentKeySession(_ session: AVContentKeySession, didProvide request: AVContentKeyRequest) {
        guard session === self.session, accepts(request.identifier),
              let bytes = key.withLock({ $0?.withUnsafeBytes { Data($0) } })
        else {
            request.processContentKeyResponseError(URLError(.userAuthenticationRequired))
            return
        }

        request.processContentKeyResponse(AVContentKeyResponse(clearKeyData: bytes, initializationVector: nil))
    }

    func playlist(_ data: Data) -> Data {
        guard data.range(of: Data("#EXTINF:".utf8)) != nil else { return data }

        var result = ""
        let digits = Array("0123456789abcdef".utf8)
        func tag(_ filename: String) -> String {
            var hex = [UInt8]()
            hex.reserveCapacity(32)
            for byte in iv(for: filename) {
                hex.append(digits[Int(byte >> 4)])
                hex.append(digits[Int(byte & 15)])
            }
            return "#EXT-X-KEY:METHOD=AES-128,URI=\"\(identifier)\",IV=0x\(String(decoding: hex, as: UTF8.self))\n"
        }

        String(decoding: data, as: UTF8.self).enumerateLines { line, _ in
            if line.hasPrefix("#EXT-X-MAP:") {
                result += tag("init.mp4")
            } else if line.hasSuffix(".m4s") || line.hasSuffix(".ts") {
                result += tag(line)
            }
            result += line + "\n"
        }
        return Data(result.utf8)
    }

    func segment(file: FileHandle, name: String, count: Int, range: Range<Int>) -> MPVHLSEncryptedSegment? {
        guard let key = key.withLock({ $0 }) else { return nil }

        return MPVHLSEncryptedSegment(file: file, plaintextCount: count, range: range, key: key, iv: iv(for: name))
    }

    // The packagers publish immutable files with unique names. Reproduce each IV
    // across playlist refreshes and byte ranges without retaining an unbounded history.
    private func iv(for filename: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(filename.utf8), using: ivKey).prefix(16))
    }
}
