import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit), .serialized)
@MainActor
struct MPVDeferredPlaybackTests {

    @Test(arguments: ["no", "-2", "auto"])
    func `disabled video skips native track discovery for the surface check`(selection: String) {
        var reads = 0
        func tracks() -> MPVNodeValue {
            reads += 1
            return .array([.map(["type": .string("video")])])
        }
        let needed = MPVSession.requiresVideoSurface(tracks: tracks(), selection: selection)
        #expect(needed == (selection == "auto"))
        #expect(reads == (selection == "auto" ? 1 : 0))
    }

    @Test
    func `convenience initializer starts at the configured position and accepts seeks before the duration is known`() async throws {
        let player = MPVPlayer(url: TestPaths.baselineMedia, configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            startTime: .seconds(2)
        ))

        #expect(player.state == .loading)
        #expect(player.position == .seconds(2))
        #expect(player.mediaInformation.sourceURL == TestPaths.baselineMedia)
        #expect(player.videoTracks.isEmpty)
        #expect(player.duration == .zero)
        player.seek(to: .seconds(-3))
        try await eventually("the pending position clamps to the beginning") { player.position == .zero }
    }

    @Test
    func `relative seeks accumulate before client creation and clamp at zero`() async {
        let engine = MPVSession(configuration: .init()) { _ in }
        engine.queue.sync { engine.seeks.reset(startTime: .seconds(2)) }
        engine.seek(by: .seconds(3))
        engine.seek(by: .seconds(-1))
        _ = await engine.lifecycleSnapshot()

        #expect(engine.queue.sync { engine.seeks.startTime == .seconds(4) })
        engine.seek(by: .seconds(-10))
        _ = await engine.lifecycleSnapshot()

        #expect(engine.queue.sync { engine.seeks.startTime == .zero })
    }

    @Test
    func `absolute seek replaces the pending position used by the next relative seek`() async {
        let engine = MPVSession(configuration: .init()) { _ in }
        engine.queue.sync { engine.seeks.reset(startTime: .seconds(2)) }
        engine.seek(to: .seconds(7))
        engine.seek(by: .seconds(2))
        _ = await engine.lifecycleSnapshot()

        #expect(engine.queue.sync { engine.seeks.startTime == .seconds(9) })
    }

    @Test(arguments: [0.0, -1, .nan, .infinity, -.infinity])
    func `invalid playback rates preserve the last accepted rate`(rate: Double) {
        let player = MPVPlayer(configuration: .init(playbackRate: 1.5))
        player.setPlaybackRate(rate)

        #expect(player.playbackRate == 1.5)
        #expect(player.lastError == nil)
    }

    @Test(arguments: [(0.001, 0.01), (1000.0, 100.0)])
    func `valid out of range playback rates clamp to the supported limits`(requested: Double, expected: Double) {
        let player = MPVPlayer()
        player.setPlaybackRate(requested)

        #expect(player.playbackRate == expected)
    }

    @Test
    func `invalid subtitle identity does not change playback state`() {
        let player = MPVPlayer()
        let id = MPVMediaTrackIdentifier(type: .audio, mpvID: 1)
        player.selectSubtitle(id)

        #expect(player.lastError == .invalidSubtitleTrack(id))
        #expect(player.state == .idle)
        #expect(player.selectedSubtitle() == nil)
    }
}
