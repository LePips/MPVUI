import MPVCore
import Testing

@Suite(.tags(.unit))
struct MPVAdaptiveReadAheadTests {

    @Test
    func `pressure respects bitrate and decays only after uninterrupted playback`() {
        var policy = MPVAdaptiveReadAhead()
        let start = ContinuousClock.now
        let sample = MPVBufferStatus(bufferedDurationAhead: .seconds(2), bytesAhead: 2000, inputRate: 50000)
        func step(_ state: MPVPlaybackState, _ time: Int, stall: Bool = false) -> Double? {
            policy.update(
                state: state,
                newCacheStall: stall,
                buffer: sample,
                base: .seconds(10),
                maximum: .seconds(30),
                byteLimit: 18000,
                at: start + .seconds(time)
            )
        }
        #expect(step(.playing, 0) == nil)
        #expect(step(.buffering, 1, stall: true) == 15)
        #expect(step(.playing, 2) == nil)
        #expect(step(.buffering, 3, stall: true) == 18)
        #expect(step(.playing, 4) == nil)
        #expect(step(.paused, 30) == nil)
        #expect(step(.playing, 70) == nil)
        #expect(step(.playing, 100) == 12)
        #expect(step(.playing, 130) == 10)
        #expect(step(.playing, 160) == nil)
    }

    @Test
    func `no growth without a positive target and budget`() {
        for (base, maximum, bytes, expected) in [
            (0, 20, 1000, nil as Double?),
            (5, 4, 1000, nil),
            (5, 15, 0, nil),
            (5, 6, 1000, 6.0)
        ] {
            var policy = MPVAdaptiveReadAhead()
            let result = policy.update(
                state: .buffering,
                newCacheStall: true,
                buffer: .empty,
                base: .seconds(base),
                maximum: .seconds(maximum),
                byteLimit: Int64(bytes)
            )
            #expect(result == expected)
        }
    }
}
