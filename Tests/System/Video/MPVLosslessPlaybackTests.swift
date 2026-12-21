#if os(tvOS) && !targetEnvironment(simulator)
import AVFoundation
import AVKit
import Darwin
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing
import UIKit

/// Complements the gated audio tests by playing the same references through
/// the real video renderer. Clock offsets are internal, before HDMI presentation.
@Suite(.tags(.system), .serialized, .enabled(if: ProcessInfo.processInfo.environment["MPVUI_RUN_NATIVE_AUDIO_TESTS"] == "1"))
@MainActor
struct MPVLosslessPlaybackTests {

    @MainActor
    private final class DisplayProbe: NSObject {

        var refreshRate: Double?

        @objc
        func observe(_ link: CADisplayLink) {
            guard link.duration > 0 else { return }

            refreshRate = 1 / link.duration
            link.invalidate()
        }
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["MPVUI_TRUEHD_REFERENCE"] != nil),
        arguments: [MPVDisplayMatching.disabled, .automatic]
    )
    func `TrueHD 7.1 playback and seeking`(matching: MPVDisplayMatching) async throws {
        try await measure(TestPaths.audioReference("MPVUI_TRUEHD_REFERENCE"), codec: "truehd", matching: matching)
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["MPVUI_DTSHD_MA_REFERENCE"] != nil),
        arguments: [MPVDisplayMatching.automatic, .disabled]
    )
    func `DTS-HD MA 7.1 playback and seeking`(matching: MPVDisplayMatching) async throws {
        try await measure(TestPaths.audioReference("MPVUI_DTSHD_MA_REFERENCE"), codec: "dts", matching: matching)
    }

    private func measure(_ url: URL, codec: String, matching: MPVDisplayMatching) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            audio: .init(dolbyDecoding: .software),
            automaticallyPlays: false,
            displayMatching: matching,
            hardwareDecoding: .videoToolbox,
            logLevel: .verbose,
            videoOutput: .sampleBuffer,
            volume: 0
        ))
        defer { fixture.close() }
        let scene = try #require(fixture.window.windowScene)
        fixture.window.frame = scene.coordinateSpace.bounds
        fixture.window.layoutIfNeeded()
        let player = fixture.player
        let renderer = player.sampleBufferDisplayLayer.sampleBufferRenderer
        player.setMuted(true)
        player.setDiagnosticsEnabled(true)
        let marker = "LOSSLESS_CLOCK="
        var observation: [String] = []
        player.logHandler = { message in
            let line = message.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix(marker) {
                observation = line.dropFirst(marker.count).components(separatedBy: "/")
            } else if line.contains("Presentation phase at") || line.contains("Presentation pacing over") {
                print(line)
            }
        }
        func sample() async throws -> [String] {
            observation = []
            player.executeCommand("expand-properties", arguments: [
                "print-text",
                marker + "${ao-mute}/${audio-params/channel-count}/${=audio-pts}/${=time-pos}/${current-tracks/audio/codec-profile}/${=avsync}/${frame-drop-count}"
            ])
            try await eventually("read native audio and video properties") { observation.count == 7 }
            try #require(observation[0] == "yes" && observation[1] == "8", "Expected muted 7.1 audio, got \(observation)")
            return observation
        }
        try await fixture.loadPaused(url, at: .zero)
        try #require(player.mediaInformation.dimensions?.width == 3840 && player.mediaInformation.dimensions?.height == 2160)
        try #require(player.duration >= .seconds(10))
        let track = try #require(player.audioTracks.first { $0.codec == codec })
        if !track.isSelected {
            player.selectTrack(track.id)
        }
        try await eventually("lossless PCM output is ready while paused") {
            let audio = player.playbackDiagnostics.audio
            return player.isPaused && audio.codec == codec && audio.output == "avfoundation" && audio.nativePath == "sample-buffer"
        }
        player.setProperty("ao-mute", to: "yes")
        let preparationStart = ContinuousClock.now
        let preparation = await player.prepareDisplayMatching(timeout: .seconds(15))
        let manager = fixture.window.avDisplayManager
        if matching == .disabled {
            // The previous surface can still be restoring the default HDMI mode.
            var settledSince = ContinuousClock.now
            try await eventually("display returned to its default mode", timeout: .seconds(15)) {
                if manager.isDisplayModeSwitchInProgress || manager.preferredDisplayCriteria != nil {
                    settledSince = .now
                }
                return settledSince.duration(to: .now) >= .milliseconds(500)
            }
        }
        try #require(!manager.isDisplayModeSwitchInProgress)
        if matching == .automatic, manager.isDisplayCriteriaMatchingEnabled {
            try #require(preparation == .switchCompleted || preparation == .noSwitchObserved)
        }
        let probe = DisplayProbe()
        let link = CADisplayLink(target: probe, selector: #selector(DisplayProbe.observe(_:)))
        defer { link.invalidate() }
        link.add(to: .main, forMode: .common)
        try await eventually("display refresh interval") { probe.refreshRate != nil }
        print(
            "Lossless display",
            codec,
            matching,
            preparation,
            "wait",
            preparationStart.duration(to: .now).seconds,
            "requested Hz",
            fixture.surface.displayMatchingContent?.refreshRate ?? 0,
            "display link Hz",
            probe.refreshRate ?? 0
        )
        let initial = try await sample()
        if codec == "dts" {
            try #require(initial[4].hasPrefix("DTS-HD MA"))
        }
        let session = AVAudioSession.sharedInstance()
        let output = player.playbackDiagnostics
        print(
            "Lossless setup",
            codec,
            "route",
            session.currentRoute.outputs.map(\.portType.rawValue),
            "latency",
            session.outputLatency,
            "channels",
            output.audio.outputChannels ?? "unknown",
            "first enqueue",
            output.firstVideoEnqueueSeconds ?? -1,
            "restart",
            output.startLatencySeconds ?? -1
        )
        for target in [0.0, player.duration.seconds * 0.6, 1.0] {
            let request = ContinuousClock.now
            if target == 0 {
                player.play()
            } else {
                _ = try await player.seekAndWait(to: .seconds(target))
            }
            let completion = request.duration(to: .now).seconds
            try await eventually("sustained 4K playback after \(target)", timeout: .seconds(15)) {
                player.state == .playing && player.hasVideoFrame && player.position.seconds >= target + 0.6
            }
            let ready = request.duration(to: .now).seconds
            let startClocks = try await sample()
            let outputDropsAtStart = try #require(Int(startClocks[6]))
            let first = try #require(await renderer.videoPerformanceMetrics)
            print(
                "Lossless renderer at window start",
                codec,
                target,
                "frames",
                first.totalNumberOfFrames,
                "drops",
                first.numberOfDroppedFrames
            )
            let begin = ContinuousClock.now
            let cpu = clock()
            let position = player.position.seconds
            var peakOffset = 0.0
            var peakAVSync = 0.0
            var outputDrops = outputDropsAtStart
            let sustained = player.duration >= .seconds(35)
            let samples = target == 0 ? (sustained ? 64 : 16) : (sustained ? 16 : 8)
            for _ in 0 ..< samples {
                try await Task.sleep(for: .milliseconds(250))
                let clocks = try await sample()
                let audioPTS = try #require(Double(clocks[2]))
                let videoPTS = try #require(Double(clocks[3]))
                let avsync = try #require(Double(clocks[5]))
                outputDrops = try #require(Int(clocks[6]))
                try #require(audioPTS.isFinite && videoPTS.isFinite && avsync.isFinite)
                peakAVSync = max(peakAVSync, abs(avsync))
                peakOffset = max(peakOffset, abs(audioPTS - videoPTS))
            }
            let elapsed = begin.duration(to: .now).seconds
            let load = Double(clock() - cpu) / Double(CLOCKS_PER_SEC) / elapsed
            let progress = player.position.seconds - position
            let last = try #require(await renderer.videoPerformanceMetrics)
            let frames = last.totalNumberOfFrames - first.totalNumberOfFrames
            let drops = last.numberOfDroppedFrames - first.numberOfDroppedFrames
            let corrupt = last.numberOfCorruptedFrames - first.numberOfCorruptedFrames
            let delay = last.totalAccumulatedFrameDelay - first.totalAccumulatedFrameDelay
            let optimized = last.numberOfFramesDisplayedUsingOptimizedCompositing - first.numberOfFramesDisplayedUsingOptimizedCompositing
            let stats = player.playbackDiagnostics
            let stallCount = stats.stalls.total.count
            print(
                "Lossless playback",
                codec,
                "target",
                target,
                "seek wait",
                target == 0 ? -1 : completion,
                "ready at +0.6",
                ready,
                "wall",
                elapsed,
                "media",
                progress,
                "CPU cores",
                load,
                "frames",
                frames,
                "drops",
                drops,
                "corrupt",
                corrupt,
                "mean display delay ms",
                delay * 1000 / Double(max(1, frames - drops)),
                "optimized",
                optimized,
                "peak audio-pts vs time-pos",
                peakOffset,
                "peak avsync",
                peakAVSync,
                "mpv output drops since reset",
                outputDrops,
                "during playback window",
                outputDrops - outputDropsAtStart,
                "decoder drops since reset",
                stats.decoderDroppedFrames ?? -1,
                "stalls since load",
                stallCount,
                "hardware",
                String(describing: stats.decoder.videoToolboxSessionUsesHardware)
            )
            #expect(frames > 0)
            #expect(drops == 0)
            #expect(outputDrops == outputDropsAtStart)
            #expect(corrupt == 0)
            #expect(abs(progress - elapsed) < 0.25)
            #expect(peakOffset < 0.5)
            #expect(peakAVSync < 0.01)
            #expect(stats.decoderDroppedFrames == 0)
            #expect(stats.decoder.videoToolboxSessionUsesHardware == true)
            #expect(stallCount == 0)
            #expect(player.lastError == nil)
            #expect(player.audioTracks.first(where: \.isSelected)?.id == track.id)
        }
    }
}
#endif
