import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVAudioEqualizerExternalTests {

    @Test(.enabled(if: MPVMediaPackager.supportsEqualization))
    func `direct playback rebuilds only the audio window after live changes and restores bypass`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()
        let player = fixture.player
        let playback = player.externalPlayback
        player.disableTrack(.subtitle)
        player.setMuted(true)
        playback.allowsUnencryptedLocalStreaming = true
        try await playback.start()
        #expect(playback.preparationPlan?.method == .directPlayback)
        let start = player.position

        var curve = MPVAudioEqualizer(isEnabled: true, bands: [.init(frequency: 220, gain: -2)])
        player.setAudioEqualizer(curve)
        #expect(player.audioEqualizerStatus == .pending)
        try await eventually("the original video is remuxed with equalized AAC", timeout: .seconds(15)) {
            if let error = playback.lastError {
                throw error
            }
            return playback.isPrepared && playback.preparationPlan?.method == .audioTranscoding && player.audioEqualizerStatus == .external
        }
        #expect(abs((player.position - start).seconds) < 0.25 && player.isPaused)
        let item = try #require(playback.systemPlayer.currentItem)
        for index in 1 ... 40 {
            curve.bands[0].gain = -Double(index) / 10
            player.setAudioEqualizer(curve)
        }
        #expect(playback.systemPlayer.currentItem === item)
        try await eventually("new buffered audio replaces the old window", timeout: .seconds(15)) {
            if let error = playback.lastError {
                throw error
            }
            return playback.systemPlayer.currentItem !== item && playback.isPrepared && player.audioEqualizerStatus == .external
        }
        #expect(playback.allowsUnencryptedLocalStreaming)
        #expect(abs((player.position - start).seconds) < 0.25 && player.isPaused)
        curve.reset()
        player.setAudioEqualizer(curve)
        try await eventually("the flat curve returns to direct playback", timeout: .seconds(15)) {
            if let error = playback.lastError {
                throw error
            }
            return playback.isPrepared && playback.preparationPlan?.method == .directPlayback && player.audioEqualizerStatus == .flat
        }
        playback.stop()
        #expect(!playback.allowsUnencryptedLocalStreaming)
        #expect(player.audioEqualizer == curve)
    }

    @Test
    func `alternate receiver URL reports the limitation and keeps the requested local curve`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let curve = MPVAudioEqualizer(isEnabled: true, bands: [], preamp: -6)
        player.setAudioEqualizer(curve)
        try await fixture.loadPaused()
        let playback = player.externalPlayback
        #expect(player.audioEqualizerStatus == .active)
        try await playback.start(using: TestPaths.baselineMedia)
        #expect(player.audioEqualizerStatus == .externalUnavailable)
        #expect(playback.preparationPlan?.method == .directPlayback)
        #expect(!playback.allowsUnencryptedLocalStreaming)
        player.setAudioEqualizer(.init())
        #expect(player.audioEqualizerStatus == .disabled)
        player.setAudioEqualizer(curve)
        #expect(player.audioEqualizerStatus == .externalUnavailable)
        playback.stop()
        try await eventually("local playback resumes") { player.isPlaybackReady }
        #expect(player.audioEqualizerStatus == .active)
    }

    @Test
    func `mpv rendering fallback writes equalized AAC into HLS`() async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let converter = MPVMediaTranscoder()
        let playlist = files.url.appendingPathComponent("stream.m3u8")
        converter.start(.init(
            source: TestPaths.baselineMedia,
            playlist: playlist,
            startTime: .zero,
            options: ["sid": "no"],
            equalizer: .init(isEnabled: true, bands: [.init(frequency: 440, gain: -9)])
        ))

        var finished = false
        for await update in converter.updates {
            switch update {
            case .finished: finished = true
            case let .failed(error): Issue.record("mpv rendering failed: \(error)")
            case .progress: break
            }
        }
        try #require(finished)
        let media = try String(contentsOf: playlist, encoding: .utf8)
        let first = try #require(media.split(separator: "\n").first { $0.hasSuffix(".ts") })
        let output = files.url.appendingPathComponent("output.f32")
        let session = try NativePlaybackSession(options: [
            "audio": "auto",
            "ao": "pcm",
            "ao-pcm-file": output.path,
            "ao-pcm-waveheader": "no",
            "audio-format": "float",
            "pause": "no",
        ])
        defer { session.close() }
        try session.command(["loadfile", files.url.appendingPathComponent(String(first)).path])
        try await eventually("the rendered HLS audio decodes") { session.property("eof-reached")?.boolValue == true }
        let samples = try Data(contentsOf: output).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        try #require(samples.count > 72000)
        let power = samples[24000 ..< 72000].reduce(0.0) { $0 + Double($1) * Double($1) } / 48000
        // The 440 Hz baseline fixture is a mono 1/8 scale sine. Energy is split across stereo.
        let gain = 10 * log10(power / (0.125 * 0.125 / 4))
        #expect(abs(gain + 9) < 0.8)
    }

    @Test
    func `renderer fallback appends the curve without changing user filters or video settings`() {
        var request = MPVMediaTranscoder.Request(
            source: URL(fileURLWithPath: "/input.mp4"),
            playlist: URL(fileURLWithPath: "/playlist.m3u8"),
            startTime: .zero,
            options: ["af": "@user:lavfi=[volume=0.75]"]
        )
        let before = MPVMediaTranscoder.options(for: request)
        request.equalizer = .init(isEnabled: true, bands: [.init(frequency: 60, gain: -2)])
        let after = MPVMediaTranscoder.options(for: request)
        #expect(after["af"]?.hasPrefix("@user:lavfi=[volume=0.75],@mpvui_eq_") == true)
        #expect(after["af"]?.contains("equalizer@b0=f=60.0") == true)
        #expect(after["vf"] == before["vf"])
        #expect(after["ovc"] == before["ovc"])
    }
}
