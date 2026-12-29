import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing
import VideoToolbox

private let subtitleLayerReadbackUnavailable: Bool = {
    #if targetEnvironment(simulator)
    true
    #else
    false
    #endif
}()

@Suite(.tags(.integration, .nativePatch), .serialized)
@MainActor
struct MPVNativeSubtitleLayerTests {

    private enum ReadbackError: Error {

        case unavailable
    }

    @Test(
        .disabled(if: subtitleLayerReadbackUnavailable, "Displayed subtitle pixels require macOS or a physical Apple device."),
        arguments: ["mkv", "lavf"],
        ["subtitles-none.mkv", "subtitles-zlib.mkv"]
    )
    func `Matroska PGS compression preserves visible pixels and cue clearing`(demuxer: String, file: String) async throws {
        try await expectNativeBitmapCue(file, demuxer: demuxer, id: "2", codec: "hdmv_pgs_subtitle")
    }

    @Test(
        .disabled(if: subtitleLayerReadbackUnavailable, "Displayed subtitle pixels require macOS or a physical Apple device."),
        arguments: ["mkv", "lavf"],
        [("3", "dvd_subtitle"), ("4", "dvb_subtitle")]
    )
    func `DVD and DVB cues clear on the native presenter`(demuxer: String, track: (id: String, codec: String)) async throws {
        try await expectNativeBitmapCue("subtitles.mkv", demuxer: demuxer, id: track.id, codec: track.codec)
    }

    @Test(.disabled(if: subtitleLayerReadbackUnavailable, "Displayed subtitle pixels require macOS or a physical Apple device."))
    func `inline subtitles preserve video pixels and switch to composited PiP frames`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: [
                "ao": "null",
                "vf": "format=fmt=nv12",
                "sid": "1",
                "sub-visibility": "no",
                "osd-level": "0",
                "avfoundation-osd-max-height": "90",
            ],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.testMedia("subtitles.mkv"))
        let video = player.sampleBufferDisplayLayer
        let overlay = player.sampleBufferOSDLayer
        try await eventually("separate native subtitle layers ready") {
            video.sampleBufferRenderer.displayedPixelBuffer() != nil && overlay.sampleBufferRenderer.displayedPixelBuffer() != nil
        }
        let original = try luma(video)
        #expect(try alpha(overlay).visible == 0)
        #expect(overlay.superlayer === video.superlayer)
        #expect(overlay.bounds == video.bounds)
        #expect(overlay.videoGravity == video.videoGravity)
        #expect(!overlay.isOpaque)
        let videoClock = try #require(video.controlTimebase)
        let subtitleClock = try #require(overlay.controlTimebase)
        #expect(CFEqual(videoClock, subtitleClock))

        player.setProperty("sub-visibility", to: "yes")
        try await eventually("visible pixels in separate subtitle layer") { ((try? alpha(overlay).visible) ?? 0) > 0 }
        let subtitle = try alpha(overlay)
        #expect(subtitle.height == 90)
        #expect(subtitle.visible < subtitle.width * subtitle.height)
        #expect(try luma(video) == original)

        // AVKit only consumes the video layer. A paused source must redraw.
        player.setNativePictureInPictureComposition(true)
        try await eventually("PiP source contains subtitle pixels") { (try? luma(video)).map { $0 != original } ?? false }
        // Removal is asynchronous even after the new video sample is enqueued.
        try await eventually("composited mode retires separate subtitle pixels") { subtitleIsClear(overlay) }

        player.setNativePictureInPictureComposition(false)
        try await eventually("inline source restored without baked pixels") {
            (try? luma(video)) == original && ((try? alpha(overlay).visible) ?? 0) > 0
        }

        // Full video resolution and host display resolution are both live
        // choices. The fixed height cap remains independent of either policy.
        player.setProperty("avfoundation-osd-video-res", to: "yes")
        player.setProperty("avfoundation-osd-max-height", to: "0")
        let sourceHeight = try #require(player.mediaInformation.dimensions?.height)
        try await eventually("video resolution subtitle raster") { (try? alpha(overlay).height) == sourceHeight }
        player.setProperty("avfoundation-osd-max-height", to: "90")
        try await eventually("capped subtitle raster restored") { (try? alpha(overlay).height) == 90 }

        player.setProperty("sub-visibility", to: "no")
        try await eventually("timed clear removes subtitle alpha") { (try? alpha(overlay).visible) == 0 }
        let clear = try alpha(overlay)
        #expect(clear.width == 2 && clear.height == 2)
        player.setProperty("sub-visibility", to: "yes")
        try await eventually("visible cue restores the capped raster after the clear") {
            guard let cue = try? alpha(overlay) else { return false }

            return cue.height == 90 && cue.visible > 0
        }
        #expect(try luma(video) == original)
        #expect(player.isPaused)
        #expect(player.lastError == nil)
    }

    @Test(.disabled(if: subtitleLayerReadbackUnavailable, "Displayed subtitle pixels require macOS or a physical Apple device."))
    func `seeking and replacing media cannot retain a previous subtitle`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "sid": "no", "sub-auto": "no", "osd-level": "0"],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let subtitle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ass")
        try """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180
        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica,24,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:02.00,Default,,0,0,0,,Timed subtitle
        """.write(to: subtitle, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: subtitle) }
        try await fixture.loadPaused(TestPaths.testMedia("subtitles.mkv"))
        let player = fixture.player
        let overlay = player.sampleBufferOSDLayer
        player.loadExternalTrack(subtitle, type: .subtitle, select: true)
        try await eventually("first cue in separate layer") { ((try? alpha(overlay).visible) ?? 0) > 0 }

        player.seek(to: .seconds(3))
        try await eventually("seek clears elapsed cue") {
            abs(player.position.seconds - 3) < 0.1 && (try? alpha(overlay).visible) == 0
        }
        player.seek(to: .seconds(1))
        try await eventually("backward seek restores cue") {
            abs(player.position.seconds - 1) < 0.1 && ((try? alpha(overlay).visible) ?? 0) > 0
        }
        try await fixture.loadPaused(TestPaths.baselineMedia)
        try #require(player.subtitleTracks.isEmpty, "Replacement source must have no embedded, external, or auto-loaded subtitle tracks.")
        // A removed image and a timed transparent sample both represent a
        // cleared layer. Neither may retain any visible pixels from the cue.
        try await eventually("source replacement removes old cue") { subtitleIsClear(overlay) }
        #expect(player.lastError == nil)
    }

    @Test(.disabled(if: subtitleLayerReadbackUnavailable, "Displayed subtitle pixels require macOS or a physical Apple device."))
    func `text images are reused only while the same static cues are visible`() async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "sid": "no", "sub-auto": "no", "osd-level": "0"],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let subtitle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ass")
        try """
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 320
        PlayResY: 180
        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Helvetica,24,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,1,0,1,10,10,10,1
        [Events]
        Format: Layer, Start, End, Style, Text
        Dialogue: 0,0:00:00.00,0:00:02.00,Default,I
        Dialogue: 0,0:00:02.00,0:00:04.00,Default,A much longer line
        Dialogue: 0,0:00:04.00,0:00:06.00,Default,{\\an5\\move(40,90,280,90)}I
        """.write(to: subtitle, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: subtitle) }
        try await fixture.loadPaused(TestPaths.baselineMedia)
        let player = fixture.player
        let overlay = player.sampleBufferOSDLayer
        player.loadExternalTrack(subtitle, type: .subtitle, select: true)
        try await eventually("first cue is visible") { (try? visibleColumns(overlay)) != nil }

        func expectColumns(at seconds: Double, _ description: String, where matches: (ClosedRange<Double>) -> Bool) async throws {
            player.seek(to: .seconds(seconds))
            try await eventually(description) {
                abs(player.position.seconds - seconds) < 0.1 && (try? visibleColumns(overlay)).map(matches) == true
            }
        }

        try await expectColumns(at: 0.5, "short cue") { $0.upperBound < 0.4 }
        try await expectColumns(at: 1.5, "later frame of the short cue") { $0.upperBound < 0.4 }
        try await expectColumns(at: 2.5, "next cue replaces the short cue") { $0.lowerBound < 0.2 && $0.upperBound > 0.5 }
        try await expectColumns(at: 4.4, "animated cue near its start") { $0.upperBound < 0.5 }
        try await expectColumns(at: 5.6, "animated cue near its end") { $0.lowerBound > 0.5 }
        try await expectColumns(at: 0.5, "short cue after a backward seek") { $0.upperBound < 0.4 }
        #expect(player.lastError == nil)
    }

    @Test(
        .disabled(if: subtitleLayerReadbackUnavailable, "Displayed subtitle pixels require macOS or a physical Apple device."),
        .enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC), "Requires a hardware Dolby Vision HEVC decoder."),
        arguments: ["srt", "ass", "sup"],
        ["p5", "p81", "p84", "p7"]
    )
    func `Dolby Vision PiP composites subtitles and restores the original paused frame`(format: String, profile: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "osd-level": "0"],
            automaticallyPlays: false,
            dolbyVisionPolicy: profile == "p7" ? .profile7Compatibility : .strict,
            hardwareDecoding: .videoToolbox,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let subtitle: URL
        switch format {
        case "ass": subtitle = try TestPaths.testMedia("text-subtitles-ass.ass")
        case "sup": subtitle = try TestPaths.testMedia("subtitles-external.sup")
        default:
            subtitle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".srt")
            try "1\n00:00:00,000 --> 00:00:05,000\nPreserved Dolby Vision subtitle\n".write(to: subtitle, atomically: true, encoding: .utf8)
        }
        defer {
            if format == "srt" {
                try? FileManager.default.removeItem(at: subtitle)
            }
        }
        try await fixture.loadPaused(TestPaths.testMedia("dolby-vision-\(profile).mp4"), at: .seconds(1.25))
        let player = fixture.player
        let video = player.sampleBufferDisplayLayer
        let overlay = player.sampleBufferOSDLayer
        try await eventually("validated Dolby Vision source") {
            player.dolbyVisionStatus.nativeValidation == .validated && video.sampleBufferRenderer.displayedPixelBuffer() != nil
        }
        let original = try dolbyVisionPixels(video)
        #expect(player.videoFeatureCapabilities.inlineSubtitles.availability == .available)
        #expect(player.videoFeatureCapabilities.nativeSubtitles.availability == .unavailable)
        player.loadExternalTrack(subtitle, type: .subtitle, select: true)
        try await eventually("Dolby Vision inline subtitle") { ((try? alpha(overlay).visible) ?? 0) > 0 }
        #expect(try dolbyVisionPixels(video) == original)

        let selected = player.selectedSubtitle()?.id
        let before = await player.lifecycleDiagnostics()
        let expectedTransfer = profile == "p84" ? kCVImageBufferTransferFunction_ITU_R_2100_HLG :
            kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        for _ in 0 ..< 2 {
            player.setNativePictureInPictureComposition(true)
            try await eventually("PiP contains a new 10-bit HDR sample") {
                guard let buffer = video.sampleBufferRenderer.displayedPixelBuffer(),
                      let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil),
                      CFEqual(transfer, expectedTransfer),
                      CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                      self.subtitleIsClear(overlay),
                      (try? self.luma(video)) != original[1]
                else { return false }

                let rpu = CVBufferCopyAttachment(buffer, "DolbyVisionRPUData" as CFString, nil) as? Data
                return rpu == nil || (profile == "p84" && rpu != original[0])
            }
            let composited = try luma(video)
            player.setSubtitlesVisible(false)
            try await eventually("hiding the cue removes its pixels") {
                (try? self.luma(video)).map { $0 != composited } == true
            }
            player.setSubtitlesVisible(true)
            try await eventually("restoring the cue restores its pixels") { (try? self.luma(video)) == composited }
            player.setNativePictureInPictureComposition(false)
            try await eventually("the untouched frame and separate subtitle return") {
                (try? self.dolbyVisionPixels(video)) == original && ((try? self.alpha(overlay).visible) ?? 0) > 0
            }
        }
        #expect(player.selectedSubtitle()?.id == selected)
        #expect(await player.lifecycleDiagnostics().loadCommands == before.loadCommands)
        #expect(abs(player.position.seconds - 1.25) < 0.1)
        #expect(player.isPaused)
        #expect(player.lastError == nil)
    }

    @Test(
        .disabled(if: subtitleLayerReadbackUnavailable, "Requires displayed video pixels."),
        arguments: MPVSubtitleRole.allCases
    )
    func `intercepted PiP text stays client owned with and without an overlay`(role: MPVSubtitleRole) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "sid": "no", "sub-auto": "no", "osd-level": "0"],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let player = fixture.player
        let video = player.sampleBufferDisplayLayer
        player.setTextSubtitleInterceptionEnabled(true)
        var latest = TextSubtitleSnapshot()
        let stream = player.makeTextSubtitleStream()
        let observation = Task { @MainActor in
            for await snapshot in stream {
                latest = snapshot
            }
        }
        defer { observation.cancel() }

        try await fixture.loadPaused(TestPaths.testMedia("subtitles.mkv"))
        try await eventually("uncomposited frame") { (try? luma(video)) != nil }
        let original = try luma(video)
        let styled = try #require(player.subtitleTracks.first { $0.codec == "ass" })
        let bitmap = try #require(player.subtitleTracks.first { $0.codec == "dvd_subtitle" })
        let text = try TestPaths.testMedia("baseline.en.srt")

        // A visible ASS cue confirms that the native PiP redraw completed
        // before we measure the overlay in video coordinates.
        player.selectSubtitle(styled.id)
        player.setNativePictureInPictureComposition(true)
        try await eventually("styled subtitles render during text interception") {
            (try? luma(video)).map { $0 != original } == true
        }
        player.selectSubtitle(nil)
        try await eventually("clearing ASS restores the source") { (try? luma(video)) == original }

        // Capture a reference with just an unrelated badge. Most of the
        // frame is transparent so an unwanted native caption remains visible.
        var storage = Data()
        let badge = try #require(MPVVideoOverlayBitmap(size: CGSize(width: 36, height: 64), scale: 1, storage: &storage) { context in
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 30, width: 4, height: 4))
        })
        try #require(await player.setPictureInPictureOverlay(badge))
        try await eventually("the badge changes the frame") {
            (try? luma(video)).map { $0 != original } == true
        }
        let badgeOnly = try luma(video)
        try #require(await player.setPictureInPictureOverlay(nil))
        try await eventually("removing the badge restores the source") { (try? luma(video)) == original }

        player.loadExternalSubtitle(text, selecting: role)
        try await eventually("the client receives the intercepted cue") {
            player.selectedSubtitle(for: role) != nil && latest.regions.first?.role == role && !latest.text.isEmpty
        }
        let track = try #require(player.selectedSubtitle(for: role)?.id)
        player.setPlaybackRate(1.25)
        player.setSubtitleDelay(.milliseconds(100), for: role)
        player.seek(to: .seconds(1.25))
        try await eventually("the seek leaves intercepted text off the PiP frame") {
            abs(player.position.seconds - 1.25) < 0.1 && !latest.isEmpty && (try? luma(video)) == original
        }
        try #require(await player.setPictureInPictureOverlay(badge))
        try await eventually("only the badge is drawn over the video") { (try? luma(video)) == badgeOnly }
        try #require(await player.setPictureInPictureOverlay(nil))
        try await eventually("removing the overlay does not enable native text") {
            !latest.isEmpty && (try? luma(video)) == original
        }

        player.selectSubtitle(bitmap.id, for: role.other)
        try await eventually("a native bitmap still draws alongside intercepted text") {
            player.selectedSubtitle(for: role.other)?.id == bitmap.id && !latest.isEmpty &&
                (try? luma(video)).map { $0 != original } == true
        }
        player.selectSubtitle(nil, for: role.other)
        try await eventually("clearing the bitmap leaves the source pixels intact") {
            player.selectedSubtitle(for: role.other) == nil && (try? luma(video)) == original
        }
        #expect(player.selectedSubtitle(for: role)?.id == track)
        #expect(player.isPaused && player.playbackRate == 1.25)

        try await fixture.loadPaused(TestPaths.baselineMedia, at: .zero)
        try await eventually("the replacement video has reached the display layer") {
            player.subtitleTracks.isEmpty && latest.isEmpty && (try? luma(video)).map { $0 != original } == true
        }
        let clean = try luma(video)
        player.loadExternalSubtitle(text, selecting: role)
        try await eventually("the replacement item sends the cue to the client") { latest.regions.first?.role == role }
        #expect(try luma(video) == clean)
        player.setTextSubtitleInterceptionEnabled(false)
        try await eventually("disabling interception allows mpv to draw the cue") {
            (try? luma(video)).map { $0 != clean } == true
        }
        player.setTextSubtitleInterceptionEnabled(true)
        try await eventually("enabling interception removes native text while paused") {
            !latest.isEmpty && (try? luma(video)) == clean
        }
        player.setNativePictureInPictureComposition(false)
        try await eventually("inline playback remains free of intercepted text") {
            (try? luma(video)) == clean && subtitleIsClear(player.sampleBufferOSDLayer)
        }
        #expect(await player.textSubtitleInterceptionForTesting() == true)
        #expect(player.lastError == nil)
    }

    private func expectNativeBitmapCue(_ file: String, demuxer: String, id: String, codec: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "demuxer": demuxer, "sid": id, "osd-level": "0"],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        // Start before the sparse cue. A late initial seek also depends on
        // each demuxer's subtitle preroll policy, independently of decompression.
        try await fixture.loadPaused(TestPaths.testMedia(file), at: .zero)
        #expect(fixture.player.selectedSubtitle()?.codec == codec)
        let overlay = fixture.player.sampleBufferOSDLayer
        try await eventually("\(codec) pixels from \(file) using \(demuxer)") {
            ((try? alpha(overlay).visible) ?? 0) > 0
        }
        let cue = try alpha(overlay)
        #expect(cue.visible < cue.width * cue.height)
        fixture.player.seek(to: .seconds(5))
        try await eventually("\(codec) cue clears") {
            fixture.player.position > .seconds(4) && subtitleIsClear(overlay)
        }
    }

    private func dolbyVisionPixels(_ layer: AVSampleBufferDisplayLayer) throws -> [Data] {
        guard let buffer = layer.sampleBufferRenderer.displayedPixelBuffer(),
              [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange]
                  .contains(CVPixelBufferGetPixelFormatType(buffer)),
                  CVPixelBufferGetPlaneCount(buffer) == 2,
                  let rpu = CVBufferCopyAttachment(buffer, "DolbyVisionRPUData" as CFString, nil) as? Data,
                  !rpu.isEmpty,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else {
            throw ReadbackError.unavailable
        }

        defer {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        var result = [rpu]
        for plane in 0 ..< 2 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else {
                throw ReadbackError.unavailable
            }

            let rowBytes = CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane == 0 ? 2 : 4)
            let height = CVPixelBufferGetHeightOfPlane(buffer, plane)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            var bytes = Data()
            for y in 0 ..< height {
                bytes.append(base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: rowBytes)
            }
            result.append(bytes)
        }
        return result
    }

    private func luma(_ layer: AVSampleBufferDisplayLayer) throws -> Data {
        guard let buffer = layer.sampleBufferRenderer.displayedPixelBuffer(),
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw ReadbackError.unavailable }

        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { throw ReadbackError.unavailable }

        let format = CVPixelBufferGetPixelFormatType(buffer)
        let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0) * (tenBit ? 2 : 1)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        var result = Data()
        for y in 0 ..< height {
            result.append(base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: width)
        }
        return result
    }

    private func subtitleIsClear(_ layer: AVSampleBufferDisplayLayer) -> Bool {
        if layer.sampleBufferRenderer.displayedPixelBuffer() == nil {
            return true
        }
        return (try? alpha(layer).visible) == 0
    }

    /// Horizontal extent of the visible pixels, as fractions of the layer's width.
    private func visibleColumns(_ layer: AVSampleBufferDisplayLayer) throws -> ClosedRange<Double> {
        guard let buffer = layer.sampleBufferRenderer.displayedPixelBuffer(),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw ReadbackError.unavailable }

        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { throw ReadbackError.unavailable }

        let width = CVPixelBufferGetWidth(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let columns = (0 ..< width).filter { x in
            (0 ..< CVPixelBufferGetHeight(buffer)).contains { base[$0 * stride + x * 4 + 3] > 0 }
        }
        guard let first = columns.first, let last = columns.last else { throw ReadbackError.unavailable }

        return Double(first) / Double(width) ... Double(last) / Double(width)
    }

    private func alpha(_ layer: AVSampleBufferDisplayLayer) throws -> (width: Int, height: Int, visible: Int) {
        guard let buffer = layer.sampleBufferRenderer.displayedPixelBuffer(),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw ReadbackError.unavailable }

        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { throw ReadbackError.unavailable }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var visible = 0
        for y in 0 ..< height {
            for x in 0 ..< width where base[y * stride + x * 4 + 3] > 0 {
                visible += 1
            }
        }
        return (width, height, visible)
    }
}
