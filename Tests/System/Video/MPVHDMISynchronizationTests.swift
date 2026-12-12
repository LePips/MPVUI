#if os(tvOS) && !targetEnvironment(simulator)
import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

/// Plays audible flash/click markers on a physical HDMI route. The timing
/// samples below come from mpv. A recording is required to measure the panel and speakers.
@Suite(.tags(.system), .serialized, .enabled(if: ProcessInfo.processInfo.environment["MPVUI_RUN_HDMI_SYNC_TESTS"] == "1"))
@MainActor
struct MPVHDMISynchronizationTests {

    @Test(arguments: ["video-hdmi-sync-pcm.mov", "video-hdmi-sync-eac3.mp4"])
    func `flash and click`(file: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(automaticallyPlays: false, videoOutput: .sampleBuffer))
        defer { fixture.close() }
        let player = fixture.player
        let route = AVAudioSession.sharedInstance()
        let expectedPath = file.hasSuffix(".mov") ? "sample-buffer" : "avplayer"
        player.setDiagnosticsEnabled(true)
        try await fixture.loadPaused(TestPaths.testMedia(file), at: .zero)
        try #require(route.currentRoute.outputs.contains { $0.portType == .HDMI }, "Select HDMI output on the Apple TV")
        player.setAudioDelay(.zero)
        player.play()

        var previousSnapshot: Int64 = 0
        for second in [2, 3, 4, 8, 9, 10] {
            if second == 8 {
                let seek = try await player.seekAndWait(to: .seconds(7))
                #expect(abs(seek.position.seconds - 7) < 0.2)
            }
            try await eventually("fresh playback diagnostics after \(second)s", timeout: .seconds(8)) {
                let diagnostics = player.playbackDiagnostics
                return player.position >= .seconds(second) && player.hasVideoFrame && player.state == .playing
                    && diagnostics.engineActivity.diagnosticsSnapshots > previousSnapshot
                    && diagnostics.audioVideoDriftSeconds != nil
            }
            let diagnostics = player.playbackDiagnostics
            previousSnapshot = diagnostics.engineActivity.diagnosticsSnapshots
            let drift = try #require(diagnostics.audioVideoDriftSeconds)
            #expect(diagnostics.audio.nativePath == expectedPath)
            #expect(route.currentRoute.outputs.contains { $0.portType == .HDMI })
            #expect(abs(drift) < 0.15)
            print("HDMI_SYNC \(file) media=\(player.position.seconds)s outputLatency=\(route.outputLatency)s mpvAVSync=\(drift)s")
        }
        try await eventually("natural EOF after the final flash and click") { player.state == .ended }
        #expect(player.lastError == nil)
    }
}
#endif
