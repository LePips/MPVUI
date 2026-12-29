import Foundation
@testable import MPVUI
import Testing

@Suite(.tags(.unit))
struct MPVHLSEncryptionTests {

    private struct Key: Equatable {

        let uri: String
        let iv: String
    }

    private struct Server {

        let directory: URL
        let protection = MPVHLSEncryption()

        func request(_ name: String, head: Bool = false, range: String? = nil) throws -> (headers: String, body: Data) {
            let method = head ? "HEAD" : "GET"
            let header = range.map { "Range: \($0)\r\n" } ?? ""
            let response = MPVHTTPMediaServer.response(
                to: Data("\(method) /session/\(name) HTTP/1.1\r\n\(header)\r\n".utf8),
                directory: directory,
                token: "session",
                encryption: protection
            )
            let end = try #require(response.range(of: Data("\r\n\r\n".utf8))?.upperBound)
            return (String(decoding: response[..<end], as: UTF8.self), Data(response[end...]))
        }

        func keys(_ name: String) throws -> [String: Key] {
            let playlist = try String(decoding: request(name).body, as: UTF8.self)
            var keys: [String: Key] = [:]
            var pending: Key?
            for line in playlist.split(separator: "\n") {
                if line.hasPrefix("#EXT-X-KEY:") {
                    let fields = line.dropFirst("#EXT-X-KEY:".count).split(separator: ",")
                    #expect(fields.contains("METHOD=AES-128"))
                    let uri = try #require(fields.first { $0.hasPrefix("URI=\"") && $0.hasSuffix("\"") })
                    let iv = try #require(fields.first { $0.hasPrefix("IV=0x") }).dropFirst(5)
                    #expect(iv.count == 32 && iv.allSatisfy(\.isHexDigit))
                    pending = Key(uri: String(uri.dropFirst(5).dropLast()), iv: iv.lowercased())
                } else if line.hasPrefix("#EXT-X-MAP:") || !line.hasPrefix("#") {
                    if line.hasPrefix("#") {
                        #expect(line.contains("URI=\"init.mp4\""))
                    }
                    let entry = try #require(pending)
                    keys[line.hasPrefix("#") ? "init.mp4" : String(line)] = entry
                    pending = nil
                }
            }
            return keys
        }
    }

    @Test
    func `a sliding playlist keeps one key URI and a stable distinct IV per file`() throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let server = Server(directory: files.url)
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=6000000\nmedia.m3u8\n"
        _ = try files.write("stream.m3u8", contents: master)
        #expect(try server.request("stream.m3u8").body == Data(master.utf8))

        func window(_ first: Int) throws -> [String: Key] {
            let header = "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:\(first)\n#EXT-X-MAP:URI=\"init.mp4\"\n"
            let segments = "#EXTINF:2,\nmedia\(first).m4s\n#EXTINF:2,\nmedia\(first + 1).m4s\n"
            _ = try files.write("media.m3u8", contents: header + segments)
            return try server.keys("media.m3u8")
        }

        let first = try window(0)
        #expect(try server.keys("media.m3u8") == first)
        let playlist = try server.request("media.m3u8").body
        let head = try server.request("media.m3u8", head: true)
        #expect(head.headers.contains("Content-Length: \(playlist.count)\r\n") && head.body.isEmpty)
        #expect(try server.request("media.m3u8", range: "bytes=-64").body == playlist.suffix(64))
        let next = try window(1)
        #expect(next["init.mp4"] == first["init.mp4"])
        #expect(next["media1.m4s"] == first["media1.m4s"])
        #expect(try window(0) == first)

        let rendered = "#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:2,\nstream0.ts\n#EXTINF:2,\nstream1.ts\n"
        _ = try files.write("stream.m3u8", contents: rendered)
        let transport = try server.keys("stream.m3u8")
        let keys = first.merging(next) { old, _ in old }.merging(transport) { old, _ in old }
        #expect(Set(keys.keys) == ["init.mp4", "media0.m4s", "media1.m4s", "media2.m4s", "stream0.ts", "stream1.ts"])
        #expect(Set(keys.values.map(\.iv)).count == keys.count)
        #expect(Set(keys.values.map(\.uri)).count == 1)

        let uri = try #require(first["init.mp4"]?.uri)
        let url = try #require(URL(string: uri))
        let scheme = try #require(url.scheme?.lowercased())
        #expect(!["http", "https", "data"].contains(scheme))
        #expect(server.protection.accepts(url))
        #expect(server.protection.accepts(uri))
        #expect(!server.protection.accepts(nil))
        #expect(!server.protection.accepts(Data(uri.utf8)))
        #expect(!server.protection.accepts(uri + "?other"))
        #expect(!server.protection.accepts(URL(string: uri + "/other")))
        for name in ["key", "key.bin", url.lastPathComponent] {
            #expect(try server.request(name).headers.hasPrefix("HTTP/1.1 404 "))
        }

        let other = Server(directory: files.url)
        let otherURI = try #require(try other.keys("media.m3u8")["init.mp4"]?.uri)
        #expect(otherURI != uri)
        #expect(!server.protection.accepts(otherURI))
        #expect(!other.protection.accepts(url))
    }

    @Test(arguments: ["init.mp4", "media12.m4s", "stream12.ts"])
    func `HEAD and byte ranges address the padded ciphertext`(_ name: String) throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let server = Server(directory: files.url)
        // A block-aligned input needs a whole extra block of padding.
        let plain = Data(repeating: 0x53, count: name == "init.mp4" ? 32 : 37)
        try plain.write(to: files.url.appendingPathComponent(name))
        let full = try server.request(name)
        #expect(full.headers.hasPrefix("HTTP/1.1 200 "))
        #expect(full.headers.contains("Content-Length: 48\r\n"))
        try #require(full.body.count == 48)
        #expect(full.body.prefix(plain.count) != plain)
        let head = try server.request(name, head: true)
        #expect(head.headers == full.headers && head.body.isEmpty)

        let range = "bytes=13-42"
        let part = try server.request(name, range: range)
        #expect(part.headers.hasPrefix("HTTP/1.1 206 "))
        #expect(part.headers.contains("Content-Range: bytes 13-42/48\r\n"))
        #expect(part.headers.contains("Content-Length: 30\r\n"))
        #expect(part.body == full.body[13 ... 42])
        let partialHead = try server.request(name, head: true, range: range)
        #expect(partialHead.headers == part.headers && partialHead.body.isEmpty)
        #expect(try server.request(name, range: "bytes=47-").body == full.body.suffix(1))
        let invalid = try server.request(name, range: "bytes=48-")
        #expect(invalid.headers.hasPrefix("HTTP/1.1 416 "))
        #expect(invalid.headers.contains("Content-Range: bytes */48\r\n") && invalid.body.isEmpty)
        #expect(try server.request(name).body == full.body)
        #expect(try Server(directory: files.url).request(name).body != full.body)
    }

    @Test
    func `expired keys never fall back to plaintext`() throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let server = Server(directory: files.url)
        _ = try files.write("media0.m4s", contents: "private video data")
        server.protection.expire()
        let response = try server.request("media0.m4s")
        #expect(response.headers.hasPrefix("HTTP/1.1 500 "))
        #expect(response.body.isEmpty)
    }
}
