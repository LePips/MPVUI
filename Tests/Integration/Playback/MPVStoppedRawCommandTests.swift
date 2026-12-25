import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVStoppedRawCommandTests {

    @Test(arguments: [[], ["keep-playlist"]])
    func `raw stop retires the current generation and keeps the source replayable`(flags: [String]) async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        try player.load(TestPaths.testMedia("audio-pcm-stereo.mka"))
        try await eventually("audio is playing") { player.isPlaybackReady && player.position > .zero }
        let generation = player.generation
        player.executeCommand("no-osd", arguments: ["stop"] + flags)
        #expect(player.generation == generation + 1)
        #expect(player.state == .stopped && !player.isPlaybackReady && player.isPaused)
        #expect(await player.lifecycleDiagnostics().handlesDestroyed == 1)
        player.play()
        try await eventually("replay advances") { player.isPlaybackReady && player.state == .playing && player.position > .zero }
        #expect(await player.lifecycleDiagnostics().loadCommands == 2)
        #expect(player.lastError == nil)
    }

    @Test(arguments: [MPVSessionCommand.stop, .executeCommand("stop", arguments: ["keep-playlist"])])
    func `every snapshot in the stop generation describes a stopped player`(command: MPVSessionCommand) async throws {
        let session = MPVSession(configuration: .init(additionalOptions: ["ao": "null"])) { _ in }
        defer { session.close() }
        let load = try session.send(.load(TestPaths.testMedia("audio-pcm-stereo.mka")))
        try await eventually("audio has advanced") { session.snapshot.isPlaybackReady && session.snapshot.position > .zero }
        let events = session.makeEventStream()
        let stop = try session.send(command)
        #expect(stop.generation == load.generation + 1)
        #expect(session.snapshot.state == .stopped)
        session.close()

        var count = 0
        for await event in events {
            guard case let .snapshot(snapshot) = event, snapshot.generation == stop.generation else { continue }

            count += 1
            #expect(snapshot.state == .stopped && snapshot.isPaused && !snapshot.isPlaybackReady)
            #expect(snapshot.position == .zero && snapshot.buffer == .empty)
        }
        #expect(count > 0)
    }

    @Test(arguments: MPVPlayerConfiguration.VideoOutput.allCases)
    func `explicit raw commands while stopped preserve native ordering without starting media`(
        output: MPVPlayerConfiguration.VideoOutput
    ) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            videoOutput: output
        ))
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        player.stop()
        try await eventually("stopped native client") { player.state == .stopped }

        let stopped = await player.lifecycleDiagnostics()

        player.setVolume(25)
        player.executeCommand("add", arguments: ["volume", "12"])
        player.setMuted(true)
        player.executeCommand("cycle", arguments: ["mute"])

        let idle = await player.lifecycleDiagnostics()

        #expect(idle.handlesCreated == stopped.handlesCreated + 1)
        #expect(idle.loadCommands == stopped.loadCommands)
        #expect(player.state == .stopped && player.position == .zero && player.isPaused)
        #expect(player.lastError == nil)
        player.play()

        try await eventually("replayed native client with ordered settings") {
            player.state == .playing && player.volume == 37 && !player.isMuted
        }

        let replayed = await player.lifecycleDiagnostics()

        #expect(replayed.handlesCreated == idle.handlesCreated)
        #expect(replayed.loadCommands == idle.loadCommands + 1)
        #expect(player.lastError == nil)
    }

    @Test
    func `rendering commands while stopped stay unloaded and another stop releases the idle client`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            logLevel: .info,
            videoOutput: .metal
        ))
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        player.stop()
        try await eventually("stopped before rendering command") { player.state == .stopped }

        let stopped = await player.lifecycleDiagnostics()

        player.executeCommand("set", arguments: ["video-rotate", "90"])
        player.executeCommand("add", arguments: ["video-zoom", "0.25"])
        player.setProperty("video-zoom", to: "0.5")
        player.executeCommand("add", arguments: ["video-zoom", "0.25"])

        let idle = await player.lifecycleDiagnostics()

        #expect(idle.handlesCreated == stopped.handlesCreated + 1)
        #expect(idle.loadCommands == stopped.loadCommands)
        #expect(player.state == .stopped && player.position == .zero && player.isPaused)
        player.stop()

        let released = await player.lifecycleDiagnostics()

        #expect(released.handlesDestroyed == idle.handlesDestroyed + 1)
        #expect(released.handlesCreated == idle.handlesCreated)
        fixture.surface.activateRenderingSurface()

        #expect(await player.lifecycleDiagnostics().handlesCreated == released.handlesCreated)
        player.play()
        try await eventually("replayed rendering configuration") { player.state == .playing }

        var observed: String?

        player.logHandler = { message in
            if let marker = message.message.range(of: "STOPPED_RENDER ") {
                observed = String(message.message[marker.upperBound...])
            }
        }

        player.executeCommand("expand-properties", arguments: [
            "print-text",
            "STOPPED_RENDER rotation=${=video-rotate} zoom=${=video-zoom}",
        ])

        try await eventually("restored rendering settings") { observed != nil }

        #expect(observed?.contains("rotation=90") == true)
        #expect(observed?.contains("zoom=0.750000") == true)
        #expect(player.lastError == nil)
    }
}
