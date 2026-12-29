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
        session.setNativePictureInPictureComposition(true)
        try await eventually("a reshaped Profile 5 PiP sample is enqueued") {
            session.queue.sync {
                session.getInt64("avfoundation-video-statistics/pip-presentation")
                    == MPVPlaybackDiagnostics.PictureInPicturePresentation.convertedHDR.rawValue
            }
        }
        session.queue.sync { session.refreshPlaybackDiagnostics() }
        #expect(session.snapshot.diagnostics.nativeOutputStatistics?.pictureInPicturePresentation == .convertedHDR)
        session.setNativePictureInPictureComposition(false)
        try await eventually("inline Dolby Vision is restored") {
            session.queue.sync {
                session.getInt64("avfoundation-video-statistics/osd-mode") == 1
                    && session.getInt64("avfoundation-video-statistics/pip-presentation") == nil
            }
        }
    }

    @Test(.enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC)))
    func `interception alone preserves original Dolby Vision samples in PiP`() async throws {
        let session = makeSession(composite: false)
        defer { session.shutdownSynchronously() }
        session.setTextSubtitleInterceptionEnabled(true)
        try session.load(TestPaths.testMedia("dolby-vision-p5.mp4"), playAutomatically: false, startTime: .seconds(1.25), generation: 1)
        try await eventually("native Profile 5 playback") {
            session.snapshot.isPlaybackReady && session.snapshot.dolbyVision.nativeValidation == .validated
        }
        _ = try await session.loadExternalTrack(.init(url: TestPaths.testMedia("baseline.en.srt"), type: .subtitle))
        try await eventually("intercepted text is available") { session.queue.sync { !session.lastTextSubtitleSnapshot.isEmpty } }

        func presentation() -> MPVPlaybackDiagnostics.PictureInPicturePresentation? {
            session.queue.sync {
                session.getInt64("avfoundation-video-statistics/pip-presentation")
                    .flatMap(MPVPlaybackDiagnostics.PictureInPicturePresentation.init(rawValue:))
            }
        }

        session.setNativePictureInPictureComposition(true)
        try await eventually("no conversion for intercepted text") { presentation() == .original }
        let overlay = MPVVideoOverlayBitmap(width: 2, height: 2, bytes: Data(repeating: 255, count: 16))
        try #require(await session.setPictureInPictureOverlay(overlay))
        try await eventually("the client overlay requests color conversion") { presentation() == .convertedHDR }
        try #require(await session.setPictureInPictureOverlay(nil))
        try await eventually("removing artwork restores Dolby Vision despite the selected text track") {
            presentation() == .original
        }
        #expect(session.queue.sync { !session.lastTextSubtitleSnapshot.isEmpty })
    }

    @Test(arguments: ["color-hdr10.mkv", "color-hdr10plus-scenes.mkv", "color-hlg.mkv"])
    func `PiP retains HDR and suppresses invalidated scene data`(_ name: String) async throws {
        let session = makeSession(composite: false)
        defer { session.shutdownSynchronously() }
        session.setNativePictureInPictureComposition(true)
        try session.load(TestPaths.testMedia(name), playAutomatically: false, startTime: .seconds(1), generation: 1)
        try await eventually("video starts without a subtitle") {
            session.queue.sync { session.getInt64("avfoundation-video-statistics/pip-presentation") == 1 }
        }
        _ = try await session.loadExternalTrack(.init(url: TestPaths.testMedia("text-subtitles-ass.ass"), type: .subtitle))
        let dynamic = name.contains("plus")
        try await eventually("a subtitle is included in the HDR sample") {
            session.queue.sync {
                session.getInt64("avfoundation-video-statistics/pip-presentation") == (dynamic ? 3 : 2)
            }
        }
        session.queue.sync { session.refreshPlaybackDiagnostics() }
        #expect(session.snapshot.diagnostics.nativeOutputStatistics?.hdr10PlusDelivery == (dynamic ? .pixelsTransformed : .absent))
        session.setNativePictureInPictureComposition(false)
        try await eventually("inline metadata returns") {
            session.queue.sync {
                session.getInt64("avfoundation-video-statistics/osd-mode") == 1 &&
                    session.getInt64("avfoundation-video-statistics/hdr10plus-state") == (dynamic ? 1 : 0)
            }
        }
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
