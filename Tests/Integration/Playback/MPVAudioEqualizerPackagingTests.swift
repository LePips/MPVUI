import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVAudioEqualizerPackagingTests {

    @Test
    func `upsampling never triggers AAC encoding for an unsupported source band`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        fixture.player.setAudioEqualizer(.init(isEnabled: true, bands: [.init(frequency: 16000, gain: 8)]))
        try await fixture.loadPaused()
        let options = await fixture.player.externalPlaybackOptions()
        #expect(options.equalizerSampleRate == 24000)
        let plan = try await MPVMediaPackager().inspect(source: TestPaths.baselineMedia, startTime: .zero, options: options)
        #expect(plan.method == .remuxing)
    }

    @Test(arguments: ["baseline.mp4", "audio-ac3-5.1.mka", "audio-eac3-4k-video.mkv", "audio-adts.aac"])
    func `only effective equalization prevents audio copy`(name: String) async throws {
        let source = try TestPaths.testMedia(name)
        var options = MPVMediaPackagingOptions()
        // Older native builds already transcode raw ADTS. Bypass must retain the source's original plan.
        let baseline = try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: options)
        for curve in [
            MPVAudioEqualizer(isEnabled: false, preamp: -6),
            MPVAudioEqualizer(isEnabled: true),
            MPVAudioEqualizer(isEnabled: true, bands: [.init(frequency: 24000, gain: 6)]),
        ] {
            options.equalizer = curve
            let plan = try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: options)
            #expect(plan.method == baseline.method)
        }

        options.equalizer = .init(isEnabled: true, bands: [], preamp: -6)
        guard MPVMediaPackager.supportsEqualization else {
            await #expect(throws: MPVMediaPackager.equalizerUnavailable) {
                try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: options)
            }
            return
        }

        #expect(baseline.method == .remuxing)
        let plan = try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: options)
        #expect(plan.method == .audioTranscoding)
    }

    @Test(.enabled(if: MPVMediaPackager.supportsEqualization), arguments: [
        ("audio-pcm-mono.mka", 1),
        ("audio-flac.flac", 2),
        ("audio-pcm-float-44100.wav", 2),
        ("audio-eac3-256k-5.1.mka", 6),
        ("audio-pcm-7.1.mka", 8),
    ])
    func `AAC fragments contain the requested gain and preserve channel count`(name: String, channels: Int) async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let playlist = files.url.appendingPathComponent("media.m3u8")
        let packager = MPVMediaPackager()
        var options = MPVMediaPackagingOptions()
        // Put the audible peak beyond the native packager's fixed-size graph description.
        var bands = (1 ... 32).map { MPVAudioEqualizer.Band(frequency: 1000 + 100 * Double($0), gain: -0.1, q: 10) }
        bands.append(.init(frequency: 220, gain: 6, q: 10))
        options.equalizer = .init(isEnabled: true, bands: bands, preamp: -3, automaticHeadroom: false)
        let start = ContinuousClock.now
        try packager.start(source: TestPaths.testMedia(name), playlist: playlist, startTime: .zero, options: options)

        var finished = false
        for await update in packager.updates {
            switch update {
            case let .prepared(info):
                #expect(info.preparationPlan.method == .audioTranscoding)
                #expect(info.audioChannels == String(channels))
                #expect(info.audioCodec == "mp4a.40.2")
                packager.setPaused(false)

            case let .failed(message):
                Issue.record("AAC packaging failed: \(message)")

            case .finished:
                finished = true
            }
        }
        try #require(finished)
        print("Native HLS packaging of \(name) with \(bands.count) bands took \(ContinuousClock.now - start)")

        let media = try String(contentsOf: playlist, encoding: .utf8)
        let segment = try #require(media.split(separator: "\n").first { $0.hasSuffix(".m4s") })
        var bytes = try Data(contentsOf: files.url.appendingPathComponent("init.mp4"))
        try bytes.append(Data(contentsOf: files.url.appendingPathComponent(String(segment))))
        let fragment = files.url.appendingPathComponent("fragment.mp4")
        try bytes.write(to: fragment)

        let raw = files.url.appendingPathComponent("decoded.f32")
        do {
            let session = try NativePlaybackSession(options: [
                "audio": "auto",
                "ao": "pcm",
                "ao-pcm-file": raw.path,
                "ao-pcm-waveheader": "no",
                "audio-format": "float",
                "audio-channels": "auto",
                "pause": "no",
            ])
            defer { session.close() }
            try session.command(["loadfile", fragment.path])
            try await eventually("AAC fragment decodes") {
                session.property("eof-reached")?.boolValue == true
            }
            #expect(session.property("audio-out-params/channel-count")?.integerValue == Int64(channels))
            #expect(session.property("audio-out-params/samplerate")?.integerValue == 48000)
        }

        // Each input channel is a 0.05-amplitude sinusoid. Check 220 Hz at the peak and 330 Hz outside it.
        let samples = try Data(contentsOf: raw).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        try #require(samples.count >= 36000 * channels)
        for channel in 0 ..< min(channels, 2) {
            var power = 0.0
            for frame in 12000 ..< 36000 {
                let value = Double(samples[frame * channels + channel])
                power += value * value
            }
            let gain = 10 * log10(power / 24000 / (0.05 * 0.05 / 2))
            #expect(abs(gain - (channel == 0 ? 3 : -3)) < 0.8)
        }
    }

    @Test(.enabled(if: MPVMediaPackager.supportsEqualization))
    func `equalization preserves video copy through local HLS startup`() async throws {
        for enabled in [false, true] {
            var packaging = MPVMediaPackagingOptions()
            packaging.equalizer = .init(isEnabled: enabled, bands: MPVAudioEqualizer.Preset.bassBoost.bands)
            let stream = try MPVHLSStream(startTime: .zero)
            do {
                let start = ContinuousClock.now
                _ = try await stream.start(source: TestPaths.baselineMedia, packaging: packaging, advertisedHost: "127.0.0.1")
                let elapsed = ContinuousClock.now - start
                #expect(stream.preparationPlan?.method == (enabled ? .audioTranscoding : .remuxing))
                #expect(stream.packagingInfo?.videoCopied == true)
                #expect(stream.packagingInfo?.frameRate == 15)
                print("Local HLS preparation with equalization \(enabled ? "enabled" : "disabled") took \(elapsed)")
            } catch {
                await stream.stop()
                throw error
            }
            await stream.stop()
        }
    }
}
