import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing
import VideoToolbox

@Suite(.tags(.integration, .nativePatch), .serialized)
@MainActor
struct MPVNativeSampleDeliveryTests {

    @Test(
        .enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC)),
        arguments: ["text-subtitles-ass.ass", "subtitles-external.sup"],
        [false, true]
    )
    func `inline subtitles preserve Dolby Vision`(_ file: String, composite: Bool) async throws {
        let session = makeSession(composite: composite)
        defer { session.shutdownSynchronously() }
        try session.load(TestPaths.testMedia("dolby-vision-p5.mp4"), playAutomatically: false, startTime: .seconds(1.25), generation: 1)
        try await eventually("the decoder validates a Dolby Vision frame") {
            session.snapshot.isPlaybackReady && session.snapshot.dolbyVision.nativeValidation == .validated
        }
        let initial = session.queue.sync {
            session.getInt64("avfoundation-video-statistics/inline-osd-count")
        }
        try #require(initial == 0)
        _ = try await session.loadExternalTrack(.init(url: TestPaths.testMedia(file), type: .subtitle))
        try await eventually("a separate inline subtitle is submitted over the preserved frame") {
            session.queue.sync {
                session.getInt64("avfoundation-video-statistics/inline-osd-count") ?? 0 > 0 &&
                    session.getInt64("avfoundation-video-statistics/osd-mode") == 1
            }
        }
        session.queue.sync { session.refreshPlaybackDiagnostics() }
        let diagnostics = session.snapshot.diagnostics
        #expect(diagnostics.nativeOutputStatistics?.pixelBufferCopies == 0)
        #expect(diagnostics.firstVideoEnqueueSeconds != nil)
        #expect((diagnostics.nativeOutputStatistics?.enqueuedSamples ?? 0) > 0)
        #expect(session.snapshot.mediaInformation.tracks.contains { $0.type == .subtitle && $0.isSelected })
        #expect(await session.setNativePictureInPictureComposition(true) == false)
        #expect(await session.setNativePictureInPictureComposition(false))
    }

    @Test
    func `dynamic metadata is scoped to the enqueued sample`() async throws {
        let session = makeSession(composite: false)
        defer { session.shutdownSynchronously() }
        for (index, name) in ["color-hdr10plus-scenes.mkv", "color-hdr10.mkv"].enumerated() {
            let generation = UInt64(index + 1)
            try session.load(TestPaths.testMedia(name), playAutomatically: false, startTime: .seconds(1), generation: generation)
            try await eventually("the native renderer receives a video sample") {
                session.queue.sync {
                    session.currentGeneration == generation && session.hasPlaybackStarted &&
                        (session.getInt64("avfoundation-video-statistics/enqueue-count") ?? 0) > 0
                }
            }
            session.queue.sync { session.refreshPlaybackDiagnostics() }
            let statistics = try #require(session.snapshot.diagnostics.nativeOutputStatistics)
            #expect(statistics.hdr10PlusDelivery == (index == 0 ? .attached : .absent))
        }
    }

    private func makeSession(composite: Bool) -> MPVSession {
        let session = MPVSession(configuration: .init(
            additionalOptions: [
                "ao": "null",
                "osd-level": "0",
                "sub-auto": "no",
                "avfoundation-composite-osd": composite ? "yes" : "no",
            ],
            automaticallyPlays: false,
            hardwareDecoding: .videoToolbox,
            videoOutput: .sampleBuffer
        )) { _ in }
        let video = AVSampleBufferDisplayLayer()
        let overlay = AVSampleBufferDisplayLayer()
        session.attach(to: .init(
            layerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(video).toOpaque())),
            layerOwner: video,
            drawableWidth: 320,
            drawableHeight: 180,
            usesExtendedDynamicRange: false,
            displaySupportsExtendedDynamicRange: false,
            outputHeadroom: 1,
            osdLayerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(overlay).toOpaque())),
            osdLayerOwner: overlay
        ))
        session.setDiagnosticsEnabled(true)
        return session
    }
}
