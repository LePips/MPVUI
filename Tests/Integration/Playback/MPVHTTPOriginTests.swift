import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVHTTPOriginTests {

    enum Destination: CaseIterable, Sendable {

        case sameOrigin
        case otherHTTPS
        case cleartext
    }

    @Test(arguments: [false, true])
    func `cookie files respect secure transport and domain and path boundaries`(secure: Bool) async throws {
        let name = "tls-ranges.mp4"
        let server = try LoopbackMediaServer(
            resources: [name: Data(contentsOf: TestPaths.testMedia(name))],
            recordHeaders: true,
            identity: secure ? loopbackTLSIdentity() : nil
        )
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(name)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cookies = [
            "127.0.0.1\tFALSE\t/\tFALSE\t0\tallow\tyes",
            "127.0.0.1\tFALSE\t/\tTRUE\t0\tsession\tprivate",
            "127.0.0.1\tFALSE\t/tls-ranges\tFALSE\t0\tprefix\tno",
            "127.0.0.1\tFALSE\t/TLS-RANGES.MP4\tFALSE\t0\tcase\tno",
            "0.0.1\tTRUE\t/\tFALSE\t0\tsuffix\tno",
        ]
        try (cookies.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let session = try NativePlaybackSession(options: [
            "cookies": "yes",
            "cookies-file": file.path,
            "tls-verify": "yes",
            "tls-ca-file": TestPaths.testMedia("tls-loopback.pem").path,
        ])
        defer { session.close() }
        try await session.load(url)
        let expected: Set<String> = secure ? ["allow=yes", "session=private"] : ["allow=yes"]
        let received = server.headerValues("Cookie", for: name)
        #expect(!received.isEmpty)
        for field in received {
            #expect(Set(field.components(separatedBy: "; ")) == expected)
        }
    }

    @Test(arguments: Destination.allCases, [false, true])
    func `HTTPS redirects respect the original credential scope and transport`(destination: Destination, packaging: Bool) async throws {
        try await verify(destination, packaging: packaging, stream: nil)
    }

    @Test(arguments: [false, true])
    func `redirects verify the destination hostname independently of the original override`(packaging: Bool) async throws {
        let identity = try loopbackTLSIdentity()
        let name = "tls-ranges.mp4"
        let target = try LoopbackMediaServer(resources: [name: Data(contentsOf: TestPaths.testMedia(name))], identity: identity)
        defer { target.stop() }
        let destination = try await target.start().appendingPathComponent(name)
        var components = try #require(URLComponents(url: destination, resolvingAgainstBaseURL: false))
        components.host = "localhost"
        let redirect = try #require(components.url)
        let origin = try LoopbackMediaServer(identity: identity, redirects: [name: redirect.absoluteString])
        defer { origin.stop() }
        let url = try await origin.start().appendingPathComponent(name)
        try await open(url, packaging: packaging, blocked: true, verificationHost: "127.0.0.1")

        #expect(origin.requested(name))
        #expect(target.acceptedConnection)
        #expect(!target.requested(name))
    }

    @Test(arguments: Destination.allCases, try LocalMediaFormatTests.Catalog.load().networkStreams)
    func `HTTPS playlists scope segment requests to their origin`(
        destination: Destination,
        stream: LocalMediaFormatTests.Stream
    ) async throws {
        for packaging in [false, true] {
            try await verify(destination, packaging: packaging, stream: stream)
        }
    }

    private func verify(_ destination: Destination, packaging: Bool, stream: LocalMediaFormatTests.Stream?) async throws {
        let entry = stream?.file ?? "redirect.mp4"
        let parts = stream?.parts ?? ["tls-ranges.mp4"]
        let media = try Dictionary(uniqueKeysWithValues: parts.map { try ($0, Data(contentsOf: TestPaths.testMedia($0))) })
        let identity = try loopbackTLSIdentity()
        let other = try destination == .sameOrigin ? nil : LoopbackMediaServer(
            resources: media,
            recordHeaders: true,
            identity: destination == .otherHTTPS ? identity : nil
        )
        defer { other?.stop() }
        let base = try await other?.start().absoluteString ?? ""

        var resources = destination == .sameOrigin ? media : [:]
        var redirects: [String: String] = [:]
        if let stream {
            // The prefix also covers DASH's representation and segment number templates.
            let manifest = try String(contentsOf: TestPaths.testMedia(entry), encoding: .utf8)
            let prefix = "codecs-http-\(stream.format)-"
            resources[entry] = Data(manifest.replacingOccurrences(of: prefix, with: base + prefix).utf8)
        } else {
            redirects[entry] = base + parts[0]
        }

        let origin = try LoopbackMediaServer(resources: resources, recordHeaders: true, identity: identity, redirects: redirects)
        defer { origin.stop() }
        let url = try await origin.start().appendingPathComponent(entry)
        try await open(url, packaging: packaging, blocked: destination == .cleartext)

        let target = other ?? origin
        #expect(origin.requested(entry))
        if destination == .cleartext {
            #expect(!target.acceptedConnection)
        } else {
            #expect(parts.contains { target.requested($0) })
        }

        for field in ["Authorization", "Cookie", "X-Playback", "Referer"] {
            let original = try #require(origin.headerValues(field, for: entry).first)
            for part in parts where target.requested(part) {
                let received = target.headerValues(field, for: part)
                if destination == .sameOrigin {
                    #expect(received.first == original)
                } else {
                    #expect(received.isEmpty)
                }
            }
        }
    }

    private func open(_ url: URL, packaging: Bool, blocked: Bool, verificationHost: String? = nil) async throws {
        let headers = ["Authorization: Bearer fixture", "Cookie: fixture=private", "X-Playback: fixture"]
        var options = try [
            "http-header-fields": headers.joined(separator: ","),
            "referrer": "https://example.invalid/private",
            "tls-verify": "yes",
            "tls-ca-file": TestPaths.testMedia("tls-loopback.pem").path,
            "network-timeout": "4",
        ]

        if packaging {
            var settings = MPVMediaPackagingOptions(mpv: options, httpHeaders: headers)
            settings.input["verifyhost"] = verificationHost
            let packager = MPVMediaPackager()
            if blocked {
                await #expect(throws: MPVPlayerError.self) {
                    try await packager.inspect(source: url, startTime: .zero, options: settings)
                }
            } else {
                _ = try await packager.inspect(source: url, startTime: .zero, options: settings)
            }
        } else {
            options["stream-lavf-o"] = verificationHost.map { "verifyhost=\($0)" }
            let session = try NativePlaybackSession(options: options)
            defer { session.close() }
            if blocked {
                try session.command(["loadfile", url.absoluteString])
                try await eventually("libmpv rejects the unsafe destination", timeout: .seconds(12)) {
                    guard let status = session.consumeEndFileStatus() else { return false }

                    #expect(status < 0)
                    return true
                }
            } else {
                try await session.load(url)
            }
        }
    }
}
