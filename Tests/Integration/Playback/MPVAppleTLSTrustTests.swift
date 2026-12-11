import Foundation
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

        let source = try await server.start().appendingPathComponent(filename)
        try await expectRejected(source, by: fixture.player, server: server)
    }

    @Test(arguments: [false, true])
    func `external packaging and rendering reject an untrusted issuer before requesting media`(rendering: Bool) async throws {
        let server = try makeServer()
        defer { server.stop() }
        let source = try await server.start().appendingPathComponent(filename)
        let stream = try MPVHLSStream(startTime: .zero)
        // A nonzero audio delay selects the mpv transcoder. The default selects the FFmpeg packager.
        let options = rendering ? ["audio-delay": "0.1"] : [:]
        do {
            _ = try await stream.start(source: source, options: options, advertisedHost: "127.0.0.1")
            Issue.record("External playback accepted an untrusted issuer")
        } catch {
            #expect(error is MPVHTTPMediaServer.ServerError)
            #expect(stream.failure?.isEmpty == false)
        }

        await stream.stop()
        #expect(server.acceptedConnection)
        #expect(!server.requested(filename))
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
