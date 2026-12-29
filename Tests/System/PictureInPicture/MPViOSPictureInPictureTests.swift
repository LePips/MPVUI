#if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
import AVFoundation
import AVKit
@testable import MPVCore
@testable import MPVUI
import Testing
import VideoToolbox

@Suite(.tags(.system, .pictureInPicture), .serialized)
@MainActor
struct MPViOSPictureInPictureTests {

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["MPVUI_RUN_IOS_PIP_SYSTEM_TESTS"] == "1",
            "Opens system PiP on an unlocked iPhone."
        ),
        .enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC))
    )
    func `system PiP starts paused with Profile 5 subtitles and stays active across track changes`() async throws {
        try #require(AVPictureInPictureController.isPictureInPictureSupported())
        let audio = AVAudioSession.sharedInstance()
        let category = audio.category
        let mode = audio.mode
        let options = audio.categoryOptions
        try audio.setCategory(.playback, mode: .moviePlayback)
        defer {
            try? audio.setActive(false)
            try? audio.setCategory(category, mode: mode, options: options)
        }
        try audio.setActive(true)
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "osd-level": "0", "sid": "no"],
            automaticallyPlays: false,
            hardwareDecoding: .videoToolbox,
            videoOutput: .sampleBuffer
        ))
        let player = fixture.player
        let pip = player.pictureInPicture
        defer {
            pip.stop()
            fixture.close()
        }

        pip.allowsAutomaticStartFromInline = true
        try await fixture.loadPaused(TestPaths.testMedia("dolby-vision-p5.mp4"), at: .seconds(1.25))
        try player.loadExternalSubtitle(TestPaths.testMedia("text-subtitles-ass.ass"))
        let video = player.sampleBufferDisplayLayer
        func hasRPU() -> Bool {
            guard let buffer = video.sampleBufferRenderer.displayedPixelBuffer() else { return false }

            return CVBufferHasAttachment(buffer, "DolbyVisionRPUData" as CFString)
        }
        try await eventually("automatic PiP leaves the inline RPU intact") {
            player.selectedSubtitle() != nil && pip.isPossible && hasRPU()
        }
        let primary = try #require(player.selectedSubtitle()?.id)
        let before = await player.lifecycleDiagnostics()
        pip.start()
        try await eventually("AVKit replies to the PiP request", timeout: .seconds(12)) {
            pip.isActive || pip.lastError != nil
        }
        try #require(pip.lastError == nil && pip.isActive)
        #expect(player.isPaused)
        try player.loadExternalSubtitle(TestPaths.testMedia("subtitles-external.sup"), selecting: .secondary)
        try await eventually("secondary bitmap selected in active PiP") { player.selectedSubtitle(for: .secondary) != nil }
        player.selectSubtitle(nil)
        try await eventually("primary disabled during PiP") { player.selectedSubtitle() == nil }
        player.selectSubtitle(primary)
        try await eventually("primary restored during PiP") { player.selectedSubtitle()?.id == primary }
        #expect(pip.isActive && pip.lastError == nil && pip.allowsAutomaticStartFromInline)
        pip.stop()
        try await eventually("return to the native inline presentation") { !pip.isActive && !pip.isTransitioning && hasRPU() }
        #expect(player.isPaused && player.lastError == nil)
        #expect(await player.lifecycleDiagnostics().loadCommands == before.loadCommands)
    }
}
#endif
