import CoreMedia
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit))
struct MPVPlaybackDiagnosticsParsingTests {

    @Test
    func `codec probe does not override actual software session`() {
        let result = MPVPlaybackDiagnosticsParser.decoder(
            codec: "hevc",
            hardwareDecoder: "no",
            interop: nil,
            pixelFormat: "yuv420p10",
            requested: .automatic,
            codecSupportsHardware: MPVAppleHardwareProbe.supports("hevc", probe: { _ in true })
        )

        #expect(result.videoToolboxSupportsCodec == true)
        #expect(result.session == .software)
        #expect(result.fallbackReason != nil)

        let unknown = MPVPlaybackDiagnosticsParser.decoder(
            codec: "not-a-codec",
            hardwareDecoder: nil,
            interop: nil,
            pixelFormat: nil,
            requested: .automatic,
            codecSupportsHardware: MPVAppleHardwareProbe.supports("not-a-codec", probe: { _ in false })
        )

        #expect(unknown.videoToolboxSupportsCodec == nil)
        #expect(unknown.session == .unknown)

        let selectedOnly = MPVPlaybackDiagnosticsParser.decoder(
            codec: "hevc",
            hardwareDecoder: "videotoolbox",
            interop: "videotoolbox",
            pixelFormat: "videotoolbox",
            requested: .automatic,
            codecSupportsHardware: MPVAppleHardwareProbe.supports("hevc", probe: { _ in true })
        )

        #expect(selectedOnly.selectedDecoder == "videotoolbox")
        #expect(selectedOnly.session == .unknown)

        let observedSession = MPVPlaybackDiagnosticsParser.decoder(
            codec: "hevc",
            hardwareDecoder: "videotoolbox",
            interop: "videotoolbox",
            pixelFormat: "videotoolbox",
            requested: .automatic,
            sessionUsesHardware: true,
            codecSupportsHardware: MPVAppleHardwareProbe.supports("hevc", probe: { _ in true })
        )

        #expect(observedSession.session == .hardware("videotoolbox"))
    }

    @Test
    func `native statistics and session logs keep unknowns explicit`() {
        typealias Node = NativeNodeFixture
        let statistics = Node.withList(
            [2, 1, 1, 5, 8, 3, 4000, 19000, 123].map(Node.integer),
            keys: [
                "enqueue-count",
                "inline-osd-count",
                "hdr10plus-state",
                "pip-presentation",
                "pixel-buffer-copies",
                "sample-build-count",
                "last-sample-build-ns",
                "total-sample-build-ns",
                "first-enqueue-ns",
            ],
            MPVPlaybackDiagnosticsParser.nativeStatistics
        )
        let native = statistics.output
        #expect(statistics.firstEnqueue == 123)
        #expect(native?.enqueuedSamples == 2)
        #expect(native?.inlineOverlaySamples == 1)
        #expect(native?.hdr10PlusDelivery == .attached)
        #expect(native?.pictureInPicturePresentation == .convertedHDR)
        #expect(native?.pixelBufferCopies == 8)
        #expect(native?.sampleBuildCount == 3)
        #expect(native?.lastSampleBuildNanoseconds == 4000)
        #expect(native?.totalSampleBuildNanoseconds == 19000)

        let invalid = Node.withList(
            [Node.integer(99), Node.integer(-1), Node.integer(99)],
            keys: ["hdr10plus-state", "sample-build-count", "pip-presentation"],
            MPVPlaybackDiagnosticsParser.nativeStatistics
        )
        #expect(invalid.output?.hdr10PlusDelivery == nil)
        #expect(invalid.output?.sampleBuildCount == nil)
        #expect(invalid.output?.pictureInPicturePresentation == nil)
        #expect(invalid.firstEnqueue == nil)
        #expect(MPVPlaybackDiagnosticsParser.nativeStatistics(Node.integer(0)).output == nil)

        let valid = MPVLogMessage(
            prefix: "ffmpeg/video",
            level: .info,
            message: "MPVUI_VIDEOTOOLBOX_SESSION: hardware=yes native-dovi=no\n"
        )

        #expect(MPVPlaybackDiagnosticsParser.videoToolboxSession(valid) == .hardware)

        let unsupported = MPVLogMessage(
            prefix: "ffmpeg/video",
            level: .info,
            message: "MPVUI_VIDEOTOOLBOX_SESSION: hardware=unknown native-dovi=no\n"
        )

        #expect(MPVPlaybackDiagnosticsParser.videoToolboxSession(unsupported) == .unknown)
    }

    @Test
    func `absent and invalid timing is unknown`() {
        typealias Node = NativeNodeFixture
        let keys = ["desc", "last", "avg", "peak"]
        let result = Node.withString("scale") { name in
            Node.withList([name, Node.integer(300), Node.integer(-1), Node.double(.infinity)], keys: keys) { pass in
                Node.withList([Node.integer(42), pass]) { passes in
                    Node.withList([passes], keys: ["fresh"], MPVPlaybackDiagnosticsParser.renderPasses)
                }
            }
        }
        #expect(result.redraw == nil)
        #expect(result.fresh?.count == 1)
        #expect(result.fresh?.first?.name == "scale")
        #expect(result.fresh?.first?.lastNanoseconds == 300)
        #expect(result.fresh?.first?.averageNanoseconds == nil)
        #expect(result.fresh?.first?.peakNanoseconds == nil)
        let empty = Node.withList([]) { passes in
            Node.withList([passes, Node.integer(1)], keys: ["redraw", "fresh"], MPVPlaybackDiagnosticsParser.renderPasses)
        }
        #expect(empty.redraw == [])
        #expect(empty.fresh == nil)
        #expect(MPVPlaybackDiagnosticsParser.finite(.nan) == nil)
    }
}
