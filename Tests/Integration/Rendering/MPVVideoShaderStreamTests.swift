import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Synchronization
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVVideoShaderStreamTests {

    private final class GrayFrames: MPVVideoFrameReader {

        let width = 64
        let height = 36
        let frameRateNumerator = 24
        let frameCount: Int64 = 192
        let requests = Mutex<[Int64]>([])

        func readFrame(at frame: Int64, into buffer: UnsafeMutableBufferPointer<UInt8>) throws {
            requests.withLock { $0.append(frame) }
            buffer.update(repeating: frame < frameCount / 2 ? 24 : 224)
        }
    }

    private enum Color {

        case red
        case blue
    }

    @Test(arguments: [false, true])
    func `generated video bounds paused frames and restores ordinary playback settings`(override: Bool) async throws {
        var options = ["ao": "null"]
        if override {
            options["vd-lavc-threads"] = "3"
            options["demuxer-readahead-secs"] = "2"
        }
        let engine = MPVSession(configuration: .init(additionalOptions: options, automaticallyPlays: false)) { _ in }
        defer { engine.shutdownSynchronously() }
        let layer = AVSampleBufferDisplayLayer()
        engine.attach(to: .init(
            layerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque())),
            layerOwner: layer,
            drawableWidth: 64,
            drawableHeight: 36,
            usesExtendedDynamicRange: false,
            displaySupportsExtendedDynamicRange: false,
            outputHeadroom: 1
        ))
        let frames = GrayFrames()
        engine.load(.rgb24 { frames }, playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("the first generated frame is visible") {
            engine.queue.sync { engine.hasPlaybackStarted && engine.lastSeekable }
        }
        engine.queue.sync {
            #expect(engine.getDouble("demuxer-readahead-secs") == (override ? 2 : 0))
            #expect(engine.getInt64("vd-lavc-threads") == (override ? 3 : 1))
        }
        let initial = frames.requests.withLock { $0 }
        let result = try await engine.seekAndWait(to: .seconds(6))
        #expect(abs(result.position.seconds - 6) < 0.1)
        let afterSeek = frames.requests.withLock { $0 }
        #expect(afterSeek.contains(144))
        if !override {
            #expect(initial.count < 12)
            #expect(afterSeek.count - initial.count < 12)
        }

        engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 2)
        try await eventually("ordinary video restores its buffering settings") {
            engine.queue.sync { engine.currentGeneration == 2 && engine.hasPlaybackStarted }
        }
        engine.queue.sync {
            #expect(engine.getDouble("demuxer-readahead-secs") == (override ? 2 : 1))
            #expect(engine.getInt64("vd-lavc-threads") == (override ? 3 : 0))
        }
    }

    @Test
    func `subscriptions replay shader changes before the first load`() async throws {
        let player = MPVPlayer(configuration: .init(videoOutput: .metal))
        let shader = MPVRenderingQuality.ShaderSource.glsl("//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook() { return HOOKED_tex(HOOKED_pos); }")
        for chain in [[shader], []] {
            player.setVideoShaders(chain)
            try await eventually("shader chain accepted") { player.videoShaders == chain }
            var events = player.makeEventStream().makeAsyncIterator()
            guard case let .snapshot(snapshot) = await events.next()?.change else {
                Issue.record("Missing initial snapshot")
                return
            }

            #expect(snapshot.videoShaders == chain)
            #expect(snapshot.generation == player.generation)
        }
    }

    @Test
    func `live shaders color the paused file in place and persist across loads`() async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            hdrPolicy: .disabled,
            videoOutput: .metal
        ))
        defer { fixture.close() }
        let player = fixture.player
        let file = TestPaths.multitrackMedia
        try await fixture.loadPaused(file, at: .seconds(4))
        #expect(player.videoShaders.isEmpty)
        let otherAudio = try #require(player.audioTracks.first { !$0.isSelected })
        player.selectTrack(otherAudio.id)
        try await eventually("the alternate embedded audio track is selected") {
            player.audioTracks.first(where: \.isSelected)?.id == otherAudio.id
        }
        let selected = player.mediaInformation.tracks.filter(\.isSelected).map(\.id)
        let dimensions = try #require(player.mediaInformation.presentationDimensions)
        let position = player.position
        let before = await player.lifecycleDiagnostics()
        try await eventually("the unfiltered video is visible") { await centerPixel(player) != nil }
        let original = try #require(await centerPixel(player))

        func expectSamePlayback(with shaders: [MPVRenderingQuality.ShaderSource]) async {
            let after = await player.lifecycleDiagnostics()
            #expect(player.videoShaders == shaders)
            #expect(after.handlesCreated == before.handlesCreated && after.handlesDestroyed == before.handlesDestroyed)
            #expect(after.loadCommands == before.loadCommands)
            #expect(player.mediaInformation.sourceURL == file)
            #expect(player.mediaInformation.presentationDimensions == dimensions)
            #expect(player.mediaInformation.tracks.filter(\.isSelected).map(\.id) == selected)
            #expect(player.state == .paused && player.isPaused)
            #expect(abs(player.position.seconds - position.seconds) < 0.02)
            #expect(player.lastError == nil)
        }

        // Choose a color visibly different from the paused frame, independent of its color conversion.
        let target: Color = original.x >= original.z ? .blue : .red
        let shader = MPVRenderingQuality.ShaderSource.glsl("""
        //!HOOK MAIN
        //!BIND HOOKED
        vec4 hook() { return \(target == .blue ? "vec4(0, 0, 1, 1)" : "vec4(1, 0, 0, 1)"); }
        """)
        player.setVideoShaders([shader])
        try await eventually("the live shader colors the paused video") { await centerColor(player) == target }
        await expectSamePlayback(with: [shader])

        let missing = files.url.appendingPathComponent("missing.glsl")
        player.setVideoShaders([.file(missing)])
        try await eventually("an unreadable replacement reports a command error") {
            player.lastError?.message.contains(missing.lastPathComponent) == true
        }
        #expect(await centerColor(player) == target)
        player.clearLastError()
        await expectSamePlayback(with: [shader])

        player.setVideoShaders([])
        try await eventually("clearing the shader restores the original pixel") {
            guard let pixel = await centerPixel(player) else { return false }

            return abs(pixel.x - original.x) <= 3 && abs(pixel.y - original.y) <= 3 && abs(pixel.z - original.z) <= 3
        }
        await expectSamePlayback(with: [])

        player.setVideoShaders([shader])
        try await eventually("the shader is active before closing the file") { await centerColor(player) == target }
        player.stop()
        try await eventually("the native renderer retires") {
            await player.lifecycleDiagnostics().handlesDestroyed > before.handlesDestroyed
        }
        let next = files.url.appendingPathComponent("next.mkv")
        // Identical content under a new URL gives the next source the same unfiltered reference pixel.
        try FileManager.default.copyItem(at: file, to: next)
        try await fixture.loadPaused(next, at: .seconds(4))
        #expect(player.mediaInformation.sourceURL == next)
        try await eventually("the next file uses the live shader after renderer recreation") { await centerColor(player) == target }
        #expect(player.videoShaders == [shader])
    }

    @Test
    func `sample buffer output reports an unsupported live shader and keeps its renderer`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()
        let player = fixture.player
        let before = await player.lifecycleDiagnostics()
        player.setVideoShaders([.glsl("//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook() { return HOOKED_tex(HOOKED_pos); }")])
        try await eventually("the native renderer rejects GPU shaders") { player.lastError?.message.contains("GPU output") == true }
        let after = await player.lifecycleDiagnostics()
        #expect(player.videoOutput == .sampleBuffer && player.videoShaders.isEmpty)
        #expect(player.state == .paused && player.mediaInformation.sourceURL == TestPaths.baselineMedia)
        #expect(after.handlesCreated == before.handlesCreated && after.handlesDestroyed == before.handlesDestroyed)
        #expect(after.loadCommands == before.loadCommands)
    }

    @Test
    func `ordered shaders color generated frames after seeking and reopening the stream`() async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let invert = try files.write("invert:input.glsl", contents: """
        //!HOOK MAIN
        //!BIND HOOKED
        vec4 hook() {
            return vec4(1.0 - HOOKED_tex(HOOKED_pos).rgb, 1.0);
        }
        """)
        let shader = """
        //!HOOK MAIN
        //!BIND HOOKED
        vec4 hook() {
            float inputLevel = HOOKED_tex(HOOKED_pos).r;
            return inputLevel < 0.5 ? vec4(1, 0, 0, 1) : vec4(0, 0, 1, 1);
        }
        """
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            hdrPolicy: .disabled,
            renderingQuality: .init(shaderSources: [.file(invert), .glsl(shader)]),
            videoOutput: .metal
        ))
        defer { fixture.close() }
        let player = fixture.player
        player.load(.rgb24 { GrayFrames() })
        try await eventually("the generated video becomes seekable") {
            if let error = player.lastError {
                throw error
            }
            return player.isPlaybackReady && player.isSeekable
        }
        #expect(player.mediaInformation.dimensions?.width == 64)
        #expect(player.mediaInformation.dimensions?.height == 36)
        #expect(abs(player.duration.seconds - 8) < 0.05)

        try await eventually("the shader chain maps dark frames to blue") { await centerColor(player) == .blue }
        _ = try await player.seekAndWait(to: .seconds(6))
        try await eventually("the shader chain maps bright frames to red") { await centerColor(player) == .red }

        player.stop()
        try await eventually("stop retires the video session") { player.state == .stopped }
        player.play()
        try await eventually("the generated video reopens") { player.isPlaybackReady && player.state == .playing }
        player.pause()
        _ = try await player.seekAndWait(to: .seconds(1))
        try await eventually("the recreated renderer applies both shaders") { await centerColor(player) == .blue }
    }

    @Test
    func `generated frames can replace the selected video on the native output`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()
        let player = fixture.player
        let selected = player.videoTracks.first(where: \.isSelected)
        let original = try #require(selected)
        let generated = MPVExternalTrack(source: .rgb24 { GrayFrames() }, type: .video, clientID: "generated")
        let result = try await player.loadExternalTrack(generated)
        #expect(result.tracks.first?.isSelected == true)
        try await eventually("the generated track supplies the displayed dimensions") {
            player.mediaInformation.dimensions?.width == 64 && player.videoTracks.first(where: \.isSelected)?.clientID == "generated"
        }
        player.selectTrack(original.id)
        try await eventually("the original video is restored") { player.videoTracks.first(where: \.isSelected)?.id == original.id }
    }

    @Test
    func `reapplying a file shader reloads edited contents with or without an intervening shader`() async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            hdrPolicy: .disabled,
            videoOutput: .metal
        ))
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(4))
        let blue = "//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook() { return vec4(0, 0, 1, 1); }"
        let path = try files.write("custom.glsl", contents: blue)
        player.setVideoShaders([.file(path)])
        try await eventually("blue hook") { await centerColor(player) == .blue }
        let temporary = MPVRenderingQuality.ShaderSource.glsl("//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook() { return vec4(0, 1, 0, 1); }")
        player.setVideoShaders([temporary])
        try await eventually("green hook") {
            guard let pixel = await centerPixel(player) else { return false }

            return pixel.y > max(pixel.x, pixel.z) + 100 && player.videoShaders == [temporary]
        }
        try "//!HOOK MAIN\n//!BIND HOOKED\nvec4 hook() { return vec4(1, 0, 0, 1); }".write(to: path, atomically: true, encoding: .utf8)
        player.setVideoShaders([.file(path)])
        try await eventually("the edited file turns the paused frame red") { await centerColor(player) == .red }
        #expect(player.videoShaders == [.file(path)])

        try blue.write(to: path, atomically: true, encoding: .utf8)
        player.setVideoShaders([.file(path)])
        try await eventually("assigning the same path again picks up the blue edit") { await centerColor(player) == .blue }
    }

    private func centerColor(_ player: MPVPlayer) async -> Color? {
        guard let pixel = await centerPixel(player) else { return nil }

        if pixel.x > max(pixel.y, pixel.z) + 100 {
            return .red
        }
        if pixel.z > max(pixel.x, pixel.y) + 100 {
            return .blue
        }
        return nil
    }

    private func centerPixel(_ player: MPVPlayer) async -> SIMD3<Int>? {
        guard let frame = await player.renderedScreenshotForTesting()?.mapValue,
              frame["format"]?.stringValue == "bgr0",
              let width = frame["w"]?.integerValue, width > 0,
              let height = frame["h"]?.integerValue, height > 0,
              let stride = frame["stride"]?.integerValue, stride >= width * 4,
              case let .data(data) = frame["data"], data.count >= height * stride
        else { return nil }

        let center = data.startIndex + Int((height / 2) * stride + (width / 2) * 4)
        return SIMD3(Int(data[center + 2]), Int(data[center + 1]), Int(data[center]))
    }
}
