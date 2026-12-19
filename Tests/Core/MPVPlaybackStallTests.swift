import MPVCore
import Testing

@Suite(.tags(.unit))
struct MPVPlaybackStallTests {

    @Test
    func `overlapping causes are timed individually without double counting`() {
        var tracker = MPVStallTracker()
        let start = ContinuousClock.now
        tracker.update(state: .playing, reasons: [], at: start)
        tracker.update(state: .buffering, reasons: .cache, at: start)
        tracker.update(state: .buffering, reasons: [.cache, .audioOutput], at: start + .seconds(2))
        let changed = tracker.update(state: .buffering, reasons: [.cache, .audioOutput], at: start + .seconds(3))
        #expect(!changed)
        #expect(tracker.snapshot(at: start + .seconds(4)).total.duration == .seconds(4))
        tracker.update(state: .buffering, reasons: .audioOutput, at: start + .seconds(5))
        tracker.update(state: .playing, reasons: [], at: start + .seconds(6))
        let stats = tracker.snapshot(at: start + .seconds(30))
        #expect(stats.total.count == 1)
        #expect(stats.resumedCount == 1)
        #expect(stats.failedCount == 0)
        #expect(stats.total.duration == .seconds(6))
        #expect(stats.cache.duration == .seconds(5))
        #expect(stats.audioOutput.duration == .seconds(4))
    }

    @Test(arguments: [MPVPlaybackState.paused, .seeking, .stopped, .ended, .failed(.clientUnavailable)])
    func `startup and waits before resuming do not extend stalls`(boundary: MPVPlaybackState) {
        var tracker = MPVStallTracker()
        let start = ContinuousClock.now
        tracker.update(state: .buffering, reasons: .cache, at: start)
        tracker.update(state: .playing, reasons: [], at: start + .seconds(1))
        tracker.update(state: .buffering, reasons: .audioOutput, at: start + .seconds(2))
        tracker.update(state: boundary, reasons: [], at: start + .seconds(3))
        tracker.update(state: .buffering, reasons: .cache, at: start + .seconds(4))
        tracker.update(state: .playing, reasons: [], at: start + .seconds(10))
        let stats = tracker.snapshot(at: start + .seconds(20))
        #expect(stats.total.count == 1)
        #expect(stats.resumedCount == 0)
        #expect(stats.failedCount == (boundary.error == nil ? 0 : 1))
        let cacheStalls = stats.cache.count
        #expect(cacheStalls == 0)
        #expect(stats.cache.duration == .zero)
        #expect(stats.audioOutput.duration == .seconds(1))
    }
}
