import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

#if targetEnvironment(simulator)
private let hasSimulatorTestRoot = ProcessInfo.processInfo.environment["MPVUI_TEST_TLS_ROOT_INSTALLED"] == "1"
#endif

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVAppleTLSTrustTests {

    private let filename = "tls-ranges.mp4"

    #if targetEnvironment(simulator)
    @Test(.enabled(if: hasSimulatorTestRoot, "Requires the simulator test root"))
    func `default player checks the hostname and plays media trusted by the simulator`() async throws {
        let server = try makeServer(identity: "tls-simulator-server.p12")
        defer { server.stop() }
        let fixture = PlaybackFixture(player: MPVPlayer())
        defer { fixture.close() }

        let source = try await server.start().appendingPathComponent(filename)
        // The same listener answers on loopback, but the leaf only covers the IP address.
        var wrongHost = try #require(URLComponents(url: source, resolvingAgainstBaseURL: false))
        wrongHost.host = "localhost"
        try await expectRejected(#require(wrongHost.url), by: fixture.player, server: server)

        try await fixture.loadPaused(source)
        #expect(server.requested(filename))
        #expect(fixture.player.lastError == nil)
    }

    @Test(.enabled(if: hasSimulatorTestRoot, "Requires the simulator test root"), arguments: [false, true])
    func `external playback opens an HTTPS source trusted by the simulator`(rendering: Bool) async throws {
        let server = try makeServer(identity: "tls-simulator-server.p12")
        defer { server.stop() }
        let source = try await server.start().appendingPathComponent(filename)
        let stream = try MPVHLSStream(startTime: .zero)
        do {
            _ = try await stream.start(source: source, options: rendering ? ["audio-delay": "0.1"] : [:], advertisedHost: "127.0.0.1")
            #expect(server.requested(filename))
        } catch {
            await stream.stop()
            throw error
        }
        await stream.stop()
    }
    #endif

    @Test
    func `default player rejects an untrusted issuer before requesting media`() async throws {
        let server = try makeServer()
        defer { server.stop() }
        let fixture = PlaybackFixture(player: MPVPlayer())
        defer { fixture.close() }

        var logs: [String] = []
        fixture.player.logHandler = { logs.append("\($0.prefix): \($0.message)") }
        let source = try await markedSource(on: server)
        try await expectRejected(source, by: fixture.player, server: server)
        try await eventually("the native load diagnostic is delivered") {
            logs.contains { $0.contains("https://") }
        }
        #expect(logs.contains { $0.contains("https://[redacted]") })
        #expect(!logs.contains { $0.contains("synthetic") })
        #expect(fixture.player.state.error?.message.contains("synthetic") == false)
    }

    @Test
    func `external handoff replaces and clears live credentials for both input paths`() async throws {
        let fixture = PlaybackFixture(configuration: .init(additionalOptions: [
            "ao": "null",
            "http-header-fields": "Authorization: Bearer previous",
            "referrer": "https://previous.invalid/",
        ]))
        defer { fixture.close() }
        try await fixture.loadPaused()
        let player = fixture.player
        let fields = "Authorization: Bearer current,X-Values: one\\,two"
        player.setProperty("options/http-header-fields", to: fields)
        player.setProperty("options/referrer", to: "https://current.invalid/")
        let current = await player.externalPlaybackOptions()
        #expect(current.mpv["http-header-fields"] == fields)
        #expect(current.input["headers"] == "Authorization: Bearer current\r\nX-Values: one,two\r\n")
        #expect(current.input["referer"] == "https://current.invalid/")

        player.setProperty("options/http-header-fields", to: "")
        player.setProperty("options/referrer", to: "")
        let cleared = await player.externalPlaybackOptions()
        #expect(cleared.mpv["http-header-fields"] == nil)
        #expect(cleared.input["headers"] == nil)
        #expect(cleared.mpv["referrer"] == nil)
        #expect(cleared.input["referer"] == nil)
    }

    @Test
    func `external packaging and rendering follow live verification and CA changes`() async throws {
        let server = try makeServer()
        defer { server.stop() }
        let source = try await server.start().appendingPathComponent(filename)
        let fixture = PlaybackFixture(configuration: .init(additionalOptions: ["ao": "null", "tls-verify": "no"]))
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused()
        let initial = await player.externalPlaybackOptions()
        #expect(initial.input["tls_verify"] == "0")
        #expect(initial.mpv["tls-verify"] == "no")

        player.setProperty("options/tls-verify", to: "yes")
        let verified = await player.externalPlaybackOptions()
        #expect(verified.input["tls_verify"] == "1")
        #expect(verified.mpv["tls-verify"] == "yes")
        await #expect(throws: MPVPlayerError.self) {
            try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: verified)
        }
        #expect(!server.requested(filename))
        try await expectRejected(source, by: player, server: server)

        let trustFile = try TestPaths.testMedia("tls-loopback.pem").path
        player.setProperty("options/tls-ca-file", to: trustFile)
        try await fixture.loadPaused(source)
        #expect(server.requested(filename))
        let trusted = await player.externalPlaybackOptions()
        #expect(trusted.input["tls_verify"] == "1")
        #expect(trusted.input["ca_file"] == trustFile)
        #expect(trusted.mpv["tls-verify"] == "yes")
        #expect(trusted.mpv["tls-ca-file"] == trustFile)
        _ = try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: trusted)

        player.setProperty("options/tls-ca-file", to: "")
        let reset = await player.externalPlaybackOptions()
        #expect(reset.input["ca_file"] == nil)
        #expect(reset.mpv["tls-ca-file"] == nil)
        await #expect(throws: MPVPlayerError.self) {
            try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: reset)
        }

        player.setProperty("options/tls-verify", to: "no")
        let explicitlyDisabled = await player.externalPlaybackOptions()
        #expect(explicitlyDisabled.mpv["tls-verify"] == "no")
        #expect(explicitlyDisabled.input["tls_verify"] == "0")
    }

    @Test(arguments: [false, true])
    func `external packaging and rendering reject an untrusted issuer before requesting media`(rendering: Bool) async throws {
        let server = try makeServer()
        defer { server.stop() }
        let source = try await markedSource(on: server)
        let stream = try MPVHLSStream(startTime: .zero)
        // A nonzero audio delay selects the mpv transcoder. The default selects the FFmpeg packager.
        let options = rendering ? ["audio-delay": "0.1"] : [:]
        do {
            _ = try await stream.start(source: source, options: options, advertisedHost: "127.0.0.1")
            Issue.record("External playback accepted an untrusted issuer")
        } catch {
            #expect(error is MPVHTTPMediaServer.ServerError)
            #expect(stream.failure?.isEmpty == false)
            #expect(stream.failure?.contains("synthetic") == false)
        }

        await stream.stop()
        #expect(server.acceptedConnection)
        #expect(!server.requested(filename))
    }

    private func markedSource(on server: LoopbackMediaServer) async throws -> URL {
        let source = try await server.start().appendingPathComponent(filename)
        var components = try #require(URLComponents(url: source, resolvingAgainstBaseURL: false))
        components.user = "syntheticUser"
        components.password = "syntheticPassword"
        components.query = "signature=syntheticSignature"
        return try #require(components.url)
    }

    private func makeServer(identity: String = "tls-loopback.p12") throws -> LoopbackMediaServer {
        try LoopbackMediaServer(
            resources: [filename: Data(contentsOf: TestPaths.testMedia(filename))],
            identity: loopbackTLSIdentity(identity)
        )
    }

    private func expectRejected(_ url: URL, by player: MPVPlayer, server: LoopbackMediaServer) async throws {
        player.load(url, playAutomatically: false)
        try await eventually("the player reports the TLS load failure", timeout: .seconds(15)) {
            player.state.error != nil
        }

        #expect(server.acceptedConnection)
        #expect(!server.requested(filename))
    }
}
