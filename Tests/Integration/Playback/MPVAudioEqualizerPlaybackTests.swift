import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVAudioEqualizerPlaybackTests {

    private final class Signal: MPVPCMReader {

        let sampleRate: Int
        let channelCount = 2
        var frameCount: Int64 {
            Int64(sampleRate)
        }

        init(rate: Int) {
            sampleRate = rate
        }

        func readFrames(at frame: Int64, into buffer: UnsafeMutableBufferPointer<Float>) -> Int {
            let count = buffer.count / channelCount
            for i in 0 ..< count {
                let time = Double(frame + Int64(i)) / Double(sampleRate)
                // Start with silence so added buffering is visible in the capture.
                buffer[i * 2] = time < 0.1 ? 0 : Float(0.94 * sin(2 * .pi * 1000 * time))
                buffer[i * 2 + 1] = time < 0.1 ? 0 : Float(0.25 * sin(2 * .pi * 50 * time))
            }
            return count
        }
    }

    @Test(arguments: [8000, 44100, 96000])
    func `native biquads have the requested gain without buffering or clipping`(rate: Int) async throws {
        let original = try await render(.init(), rate: rate)
        let flat = try await render(.init(isEnabled: true), rate: rate)
        #expect(flat.elementsEqual(original, by: { $0.bitPattern == $1.bitPattern }))
        let band = MPVAudioEqualizer.Band(frequency: 1000, gain: 6)
        var eq = MPVAudioEqualizer(isEnabled: true, bands: [band], preamp: -3, automaticHeadroom: false)
        let boosted = try await render(eq, rate: rate)

        // After the startup transient, measure whole cycles on each channel independently.
        func gain(_ samples: [Float], channel: Int) -> Double {
            var input = 0.0
            var output = 0.0
            for i in stride(from: rate + channel, to: rate * 2, by: 2) {
                input += Double(original[i]) * Double(original[i])
                output += Double(samples[i]) * Double(samples[i])
            }
            return 10 * log10(output / input)
        }
        #expect(abs(gain(boosted, channel: 0) - 3) < 0.02)
        #expect(abs(gain(boosted, channel: 1) + 3) < 0.03)
        #expect(boosted.firstIndex { abs($0) > 0.0001 } == original.firstIndex { abs($0) > 0.0001 })
        #expect(boosted.contains { abs($0) > 1 })

        eq.preamp = 0
        eq.automaticHeadroom = true
        let safe = try await render(eq, rate: rate)
        #expect(safe.allSatisfy { $0.isFinite && abs($0) <= 1 })
        #expect(abs(gain(safe, channel: 0)) < 0.05)
        #expect(abs(gain(safe, channel: 1) + 6) < 0.05)
    }

    @Test(arguments: [
        ("audio-pcm-mono.mka", 1),
        ("audio-adts.aac", 2),
        ("audio-flac.flac", 2),
        ("audio-ac3-5.1.mka", 6),
        ("audio-eac3-5.1.mka", 6),
        ("audio-pcm-7.1.mka", 8),
    ])
    func `decoding for equalization preserves the channel layout without metering`(filename: String, channels: Int) async throws {
        let eq = MPVAudioEqualizer(isEnabled: true, bands: [.init(frequency: 220, gain: -6)])
        let session = MPVSession(configuration: .init(
            // Only AVFoundation negotiates automatic Dolby recovery. Use PCM with the null sink.
            additionalOptions: ["ao": "null", "audio-channels": "auto"],
            audio: .init(dolbyDecoding: .software, equalizer: eq)
        )) { _ in }
        defer { session.shutdownSynchronously() }
        try session.load(TestPaths.testMedia(filename), playAutomatically: true, startTime: nil, generation: 1)
        try await eventually("filtered PCM advances") {
            if let error = session.snapshot.error {
                throw error
            }
            return session.snapshot.position > .milliseconds(100) && session.snapshot.audioEqualizerStatus == .active
        }
        #expect(await session.audioLevel() == nil)
        session.queue.sync {
            #expect(session.getInt64("audio-out-params/channel-count") == Int64(channels))
            #expect(session.getString("audio-out-params/channels") == session.getString("audio-params/channels"))
            #expect(session.getString("audio-out-params/format")?.contains("spdif") == false)
            #expect(session.getString("af")?.contains("mpvui_eq") == true)
        }
    }

    @Test
    func `unsupported boosts cannot attenuate supported content or poison the next load`() async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        let eq = MPVAudioEqualizer(isEnabled: true, bands: [.init(frequency: 16000, gain: 9)])
        player.setAudioEqualizer(eq)
        player.load(.pcmFloat32 { Signal(rate: 8000) }, playAutomatically: false)
        try await eventually("the selected band exceeds Nyquist") {
            player.isPlaybackReady && player.audioEqualizerStatus == .limitedBySampleRate
        }
        #expect(player.audioEqualizer == eq)
        let limited = try await render(eq, rate: 8000)
        let original = try await render(.init(), rate: 8000)
        #expect(limited.elementsEqual(original, by: { $0.bitPattern == $1.bitPattern }))
        player.load(.pcmFloat32 { Signal(rate: 48000) }, playAutomatically: false)
        try await eventually("the band is available on replacement") {
            player.isPlaybackReady && player.audioEqualizerStatus == .active
        }
        #expect(player.audioEqualizer == eq)
    }

    @Test
    func `live adjustments survive seek track switch replacement and native recreation without owning other filters`() async throws {
        let session = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "audio-buffer": "0.05", "af": "@client:lavfi=[volume=0.5]"],
            audio: .init(isLevelMeteringEnabled: true)
        )) { _ in }
        defer { session.shutdownSynchronously() }
        let media = try TestPaths.testMedia("audio-multitrack.m4a")
        var eq = MPVAudioEqualizer(isEnabled: true, bands: [.init(frequency: 660, gain: -1)], automaticHeadroom: false)
        session.setAudioEqualizer(eq)
        session.load(media, playAutomatically: true, startTime: nil, generation: 1)
        try await eventually("the two tracks load with the requested processing") {
            session.snapshot.audioEqualizerStatus == .active && session.snapshot.mediaInformation.tracks.count == 2
        }
        let mono = try #require(session.snapshot.mediaInformation.tracks.first { !$0.isSelected })
        session.selectTrack(mono.id)

        func verify(_ db: Double) async throws {
            // The French track is a 0.05-amplitude mono 660 Hz tone. The caller's filter halves its amplitude.
            let expected = 0.025 / sqrt(2.0) * pow(10.0, db / 20)
            try await eventually("the measured 660 Hz tone includes \(db) dB of processing") {
                if let error = session.snapshot.error {
                    throw error
                }
                guard let level = await session.audioLevel() else { return false }

                return abs(level / expected - 1) < 0.03
            }
        }
        try await verify(-1)
        let installed = try #require(session.queue.sync { session.getString("af") })
        for step in 1 ... 120 {
            eq.bands[0].gain = -Double(step) / 20
            eq.preamp = -Double(step) / 40
            session.setAudioEqualizer(eq)
        }
        try await verify(-9)
        #expect(session.snapshot.audioEqualizer == eq)
        // af-command mutates running FFmpeg instances, leaving the graph description untouched.
        #expect(session.queue.sync { session.getString("af") } == installed)
        _ = try await session.seekAndWait(to: .seconds(1))
        try await verify(-9)
        let first = try #require(session.snapshot.mediaInformation.tracks.first { $0.id != mono.id })
        session.selectTrack(first.id)
        try await eventually("the default track plays again") {
            session.snapshot.mediaInformation.tracks.contains { $0.id == first.id && $0.isSelected }
        }
        session.selectTrack(mono.id)
        try await verify(-9)

        session.stop()
        try await eventually("the native client retires") { session.queue.sync { session.handle == nil } }
        session.play()
        try await eventually("replay restores the graph") {
            session.snapshot.isPlaybackReady && session.snapshot.audioEqualizerStatus == .active
        }
        session.selectTrack(mono.id)
        try await verify(-9)

        session.load(media, playAutomatically: true, startTime: nil, generation: 2)
        try await eventually("a fresh load has two tracks") {
            session.snapshot.generation == 2 && session.snapshot.isPlaybackReady && session.snapshot.mediaInformation.tracks.count == 2
        }
        session.selectTrack(mono.id)
        try await verify(-9)
        eq.isEnabled = false
        session.setAudioEqualizer(eq)
        try await verify(0)
        #expect(session.snapshot.audioEqualizerStatus == .disabled)
        let remaining = session.queue.sync { session.getString("af") }
        #expect(remaining?.contains("client") == true)
        #expect(remaining?.contains("mpvui_eq") == false)
    }

    /// Capture the actual native output, independent of metering or physical speakers.
    private func render(_ equalizer: MPVAudioEqualizer, rate: Int) async throws -> [Float] {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let raw = files.url.appendingPathComponent("output.f32")
        let player = MPVPlayer(configuration: .init(
            additionalOptions: [
                "ao": "pcm",
                "ao-pcm-file": raw.path,
                "ao-pcm-waveheader": "no",
                "audio-format": "float",
                "audio-channels": "stereo",
            ],
            audio: .init(equalizer: equalizer)
        ))
        player.load(.pcmFloat32 { Signal(rate: rate) })
        try await eventually("PCM capture finishes") { player.state == .ended }
        player.stop()
        try await eventually("the PCM file closes") { await player.lifecycleDiagnostics().handlesDestroyed == 1 }
        let bytes = try Data(contentsOf: raw)
        try #require(bytes.count == rate * 2 * MemoryLayout<Float>.stride)
        return bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}
