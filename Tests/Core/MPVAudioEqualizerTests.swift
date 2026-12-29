import Foundation
import MPVCore
import Testing

@Suite(.tags(.unit))
struct MPVAudioEqualizerTests {

    @Test
    func `custom bands clamp on edit range change and decoding`() throws {
        var curve = MPVAudioEqualizer(
            isEnabled: true,
            bands: [.init(frequency: 330.5, gain: 32, q: 3), .init(frequency: 17800, gain: -30)],
            gainRange: -18 ... 24,
            preamp: 32,
            automaticHeadroom: false
        )
        #expect(curve.bands.map(\.gain) == [24, -18])
        #expect(curve.preamp == 24)
        curve.gainRange = -8 ... 9
        curve.bands[0].gain = 11
        #expect(curve.bands.map(\.gain) == [9, -8])
        #expect(curve.preamp == 9)
        let encoded = try JSONEncoder().encode(curve)
        #expect(try JSONDecoder().decode(MPVAudioEqualizer.self, from: encoded) == curve)

        curve.bands += [.init(frequency: -.infinity), .init(frequency: 1000, q: .nan), .init(frequency: 0)]
        #expect(curve.bands.count == 2)
        curve.bands[0].gain = .nan
        curve.preamp = .infinity
        #expect(curve.bands[0].gain == 0 && curve.preamp == 0)
        curve.reset()
        #expect(curve.isEnabled && !curve.requiresProcessing)
        #expect(curve.bands[0] == .init(frequency: 330.5, q: 3))
        #expect(curve.filterChain(sampleRate: nil) == nil)
    }

    @Test
    func `disabled flat and inaudible curves bypass all filters`() {
        var curve = MPVAudioEqualizer()
        curve.apply(.bassBoost)
        #expect(curve.initialStatus == .disabled && curve.filterChain(sampleRate: nil) == nil)
        curve.isEnabled = true
        #expect(curve.requiresProcessing && curve.initialStatus == .pending)
        curve.apply(.flat)
        #expect(curve.initialStatus == .flat && curve.filterChain(sampleRate: 44100) == nil)
        curve.bands = [.init(frequency: 8000, gain: 6)]
        #expect(!curve.requiresProcessing(sampleRate: 16000))
        #expect(curve.filterChain(sampleRate: 16000) == nil)
        curve.bands.append(.init(frequency: 1400, gain: -4))
        let reduced = curve.filterChain(sampleRate: 16000)
        #expect(reduced?.contains("1400.0") == true && reduced?.contains("8000.0") == false)
        #expect(curve.filterChain(sampleRate: 44100)?.hasPrefix("volume@pre=-6.0dB,") == true)
        #expect(curve.bands.count == 2)
    }

    @Test
    func `headroom accounts for overlapping boosts without adding unrelated peaks`() throws {
        let boost = MPVAudioEqualizer.Band(frequency: 500, gain: 4)
        var curve = MPVAudioEqualizer(isEnabled: true, bands: [boost, boost], preamp: 4)
        func inputGain(_ value: MPVAudioEqualizer) throws -> Double {
            let chain = try #require(value.filterChain(sampleRate: 48000))
            let level = try #require(chain.split(separator: ",").first)
            return try #require(Double(level.dropFirst("volume@pre=".count).dropLast(2)))
        }

        #expect(try abs(inputGain(curve) + 8) < 0.001)
        curve.bands[1].frequency = 8000
        let level = try inputGain(curve)
        #expect((-4.1 ... -4).contains(level))
        curve.preamp = -9
        #expect(try inputGain(curve) == -9)
        curve.bands = []
        curve.preamp = 2
        #expect(!curve.requiresProcessing)
        curve.automaticHeadroom = false
        #expect(curve.filterChain(sampleRate: nil) == "volume@pre=2.0dB")
    }

    @Test
    func `typed commands persist through stop without creating a native client`() throws {
        let curve = MPVAudioEqualizer(isEnabled: true, bands: MPVAudioEqualizer.Preset.vocal.bands)
        let session = MPVSession(settings: .init(audio: .init(equalizer: curve)), platform: .init())
        defer { session.close() }
        #expect(session.snapshot.audioEqualizer == curve && session.snapshot.audioEqualizerStatus == .pending)
        var next = curve
        next.apply(.trebleBoost)
        try session.send(.setAudioEqualizer(next))
        try session.send(.stop)
        #expect(session.snapshot.audioEqualizer == next)
        #expect(session.queue.sync { session.handle == nil })
        session.close()
        session.setAudioEqualizer(.init())
        #expect(session.snapshot.audioEqualizer == next)
    }
}
