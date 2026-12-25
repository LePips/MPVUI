#if os(iOS)
import AVFoundation
@testable import MPVCore
@testable import MPVUI
import Testing
import UIKit

@Suite(.tags(.system), .serialized, .enabled(if: ProcessInfo.processInfo.environment["MPVUI_RUN_AIRPLAY_VIDEO_TESTS"] == "1"))
@MainActor
struct MPVAirPlayVideoSeekTests {

    @Test(arguments: [false, true])
    func `external video retains seek direction and returns the paused position`(_ remux: Bool) async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let external = player.externalPlayback
        let url = try remux ? TestPaths.multitrackMedia : TestPaths.testMedia("video-h264-long-gop.mp4")
        try await fixture.loadPaused(url, at: .seconds(remux ? 8 : 1))
        player.disableTrack(.subtitle)

        let layer = AVPlayerLayer(player: external.systemPlayer)
        layer.frame = fixture.window.bounds
        fixture.window.layer.addSublayer(layer)
        defer { layer.removeFromSuperlayer() }

        external.allowsUnencryptedLocalStreaming = remux
        try await external.start()
        #expect(external.preparationPlan?.method == (remux ? .remuxing : .directPlayback))
        player.play()
        try await eventually("video plays on the chosen AirPlay receiver", timeout: .seconds(90)) {
            try #require(external.lastError == nil)
            return external.systemPlayer.isExternalPlaybackActive && player.state == .playing
        }
        player.pause()

        // For remuxed media this precedes the first HLS window and rebuilds it.
        let exact = try await player.seekAndWait(to: .seconds(2), timeout: .seconds(30))
        #expect(abs(exact.position.seconds - 2) < 0.2)
        player.seek(to: .seconds(3))
        let forward = try await player.seekAndWait(by: .seconds(1), precision: .keyframes, timeout: .seconds(30))
        #expect(abs(forward.target.seconds - 4) < 0.2)
        #expect(forward.position >= forward.target - .milliseconds(100))
        let back = try await player.seekAndWait(by: .seconds(-1), precision: .keyframes, timeout: .seconds(30))
        #expect(abs((back.target - forward.position).seconds + 1) < 0.2)
        #expect(back.position <= back.target + .milliseconds(100))
        #expect(player.isPaused)
        #expect(external.systemPlayer.isExternalPlaybackActive)
        print(
            "AirPlay video",
            remux ? "remuxed HLS" : "direct MP4",
            "external",
            external.systemPlayer.isExternalPlaybackActive,
            "exact",
            exact.position.seconds,
            "forward target/position",
            forward.target.seconds,
            forward.position.seconds,
            "backward target/position",
            back.target.seconds,
            back.position.seconds
        )

        external.stop()
        try await eventually("local playback restores the final AirPlay position") {
            !external.isPrepared && player.state == .paused && abs((player.position - back.position).seconds) < 0.2
        }
    }
}
#endif
