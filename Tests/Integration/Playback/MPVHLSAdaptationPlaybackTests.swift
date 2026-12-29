import AVFoundation
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVHLSAdaptationPlaybackTests {

    @Test(arguments: [
        "automatic",
        "manual",
        "fixed",
        "native",
        "pinnedAudio",
        "localVideo",
        "reattach",
        "audioRejected",
        "rollbackRejected"
    ])
    func `variant selection`(policy: String) async throws {
        let list = try LocalMediaFormatTests.Catalog.load().hlsRenditions
        let resources = try Dictionary(uniqueKeysWithValues: ([list.file] + list.parts).map {
            try ($0, Data(contentsOf: TestPaths.testMedia($0)))
        })
        let server = try LoopbackMediaServer(resources: resources)
        defer { server.stop() }
        let url = try await server.start().appendingPathComponent(list.file)
        var options = ["ao": "null", "sub-auto": "no"]
        if policy == "native" {
            options["hls-bitrate"] = "max"
        }
        let engine = MPVSession(configuration: .init(
            additionalOptions: options,
            cache: .init(adaptsHLSBitrate: policy != "fixed"),
            playbackRate: 0.5
        )) { _ in }
        defer { engine.shutdownSynchronously() }
        let layer = AVSampleBufferDisplayLayer()
        let target = MPVRenderTarget(
            layerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque())),
            layerOwner: layer,
            drawableWidth: 352,
            drawableHeight: 288,
            usesExtendedDynamicRange: false,
            displaySupportsExtendedDynamicRange: false,
            outputHeadroom: 1
        )
        engine.attach(to: target)
        engine.load(url, playAutomatically: true, startTime: nil, generation: 1)
        try await eventually("HLS starts at the highest available rendition") {
            engine.snapshot.state == .playing && engine.snapshot.mediaInformation.tracks.contains {
                $0.isSelected && $0.type == .video && $0.hlsBitrate == 500_000
            }
        }
        if policy == "reattach" {
            engine.detach(fromLayerAddress: target.layerAddress)
            try await eventually("surface detached") { engine.queue.sync { engine.renderTarget == nil } }
            engine.attach(to: target)
            try await eventually("video reattached without pinning the track") {
                engine.queue.sync {
                    engine.renderTarget != nil && engine.requestedVideoSelection == "auto" &&
                        engine.getInt64("current-tracks/video/hls-bitrate") == 500_000 &&
                        engine.lastState == .playing && engine.seeks.inFlight == nil
                }
            }
        }
        let before = engine.snapshot.position
        try engine.queue.sync {
            let high = try #require(engine.getInt64("current-tracks/video/id"))
            if policy == "manual" {
                engine.setPropertyImmediatelyOrDefer("vid", to: String(high))
            }
            if policy == "localVideo" {
                engine.setPropertyImmediatelyOrDefer("file-local-options/vid", to: String(high))
            }
            if policy == "pinnedAudio" {
                let selected = try #require(engine.getInt64("current-tracks/audio/id"))
                engine.setPropertyImmediatelyOrDefer("aid", to: String(selected))
            }
            if policy == "audioRejected" || policy == "rollbackRejected" {
                engine.native.setProperty = { handle, name, value in
                    if let name, let value {
                        let key = String(cString: name)
                        if key == "file-local-options/aid" ||
                            (policy == "rollbackRejected" && key == "file-local-options/vid" && String(cString: value) == String(high))
                        {
                            return MPV_ERROR_PROPERTY_ERROR.rawValue
                        }
                    }
                    return mpv_set_property_string(handle, name, value)
                }
            }
            engine.isPausedForCache = true
            engine.refreshState()
            #expect(engine.playbackDiagnostics.stalls.cache.count == 1)
            engine.native.setProperty = mpv_set_property_string
            engine.isPausedForCache = false
            engine.refreshState()
        }
        if policy == "rollbackRejected" {
            #expect(engine.snapshot.state.error != nil)
            #expect(engine.queue.sync { engine.handle == nil })
            engine.load(url, playAutomatically: true, startTime: nil, generation: 2)
            try await eventually("a fresh load recovers the paired HLS selection") {
                engine.queue.sync {
                    engine.currentGeneration == 2 && engine.lastState == .playing &&
                        engine.getInt64("current-tracks/video/hls-bitrate") == 500_000 &&
                        engine.getInt64("current-tracks/audio/hls-bitrate") == 500_000 &&
                        engine.lastPosition > .milliseconds(150)
                }
            }
            return
        }
        if policy == "audioRejected" {
            #expect(engine.snapshot.error != nil)
        }
        let adapts = policy == "automatic" || policy == "reattach"
        let packaging = await engine.externalPlaybackOptions()
        #expect(packaging.allowsAutomaticHLSVideo == !["manual", "native", "localVideo"].contains(policy))
        let expected: Int64 = adapts ? 150_000 : 500_000
        try await eventually("selected rendition presents video with audio still advancing") {
            engine.queue.sync {
                engine.getInt64("current-tracks/video/hls-bitrate") == expected &&
                    engine.getInt64("video-out-params/w") == (adapts ? 176 : 352) &&
                    engine.getInt64("current-tracks/audio/hls-bitrate") == expected &&
                    engine.getString("audio-codec-name") == "aac" && engine.lastPosition > before + .milliseconds(150)
            }
        }
        if policy == "automatic" {
            engine.load(url, playAutomatically: true, startTime: nil, generation: 2)
            try await eventually("the next item restores automatic audio and video") {
                engine.queue.sync {
                    engine.currentGeneration == 2 && engine.hasPlaybackStarted &&
                        engine.getInt64("current-tracks/video/hls-bitrate") == 500_000 &&
                        engine.getInt64("current-tracks/audio/hls-bitrate") == 500_000
                }
            }
        }
    }
}
