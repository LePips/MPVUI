/// Interruptions after playback starts or resumes, excluding startup, pauses and seeks.
public struct MPVPlaybackStalls: Equatable, Sendable {

    /// Counts and elapsed wall time for one class of interruption.
    public struct Intervals: Equatable, Sendable {

        /// Number of intervals that have started.
        public fileprivate(set) var count = 0
        /// Time spent waiting, including an ongoing wait up to the latest observation.
        public fileprivate(set) var duration: Duration = .zero
    }

    /// All uninterrupted waits, counting overlapping causes only once.
    public fileprivate(set) var total = Intervals()
    /// Waits for demuxed input.
    public fileprivate(set) var cache = Intervals()
    /// Waits for the audio output clock.
    public fileprivate(set) var audioOutput = Intervals()
    /// Interruptions that ended by returning directly to playing.
    public fileprivate(set) var resumedCount = 0
    /// Interruptions that ended with a fatal playback error.
    public fileprivate(set) var failedCount = 0
}

/// Updated on the session queue. Observing a wait during startup or a seek does
/// not count as an interruption until playback has run again.
package struct MPVStallTracker {

    private var armed = false
    private var active: MPVBufferStatus.WaitReasons = []
    private var changedAt: ContinuousClock.Instant?
    private var completed = MPVPlaybackStalls()

    package init() {}

    package func snapshot(at now: ContinuousClock.Instant = .now) -> MPVPlaybackStalls {
        guard let changedAt else { return completed }

        let elapsed = now - changedAt
        var result = completed
        result.total.duration += elapsed
        if active.contains(.cache) {
            result.cache.duration += elapsed
        }
        if active.contains(.audioOutput) {
            result.audioOutput.duration += elapsed
        }
        return result
    }

    @discardableResult
    package mutating func update(
        state: MPVPlaybackState,
        reasons: MPVBufferStatus.WaitReasons,
        at now: ContinuousClock.Instant = .now
    ) -> Bool {
        if state != .buffering {
            armed = state == .playing
        }
        let next: MPVBufferStatus.WaitReasons = armed && state == .buffering ? reasons : []
        guard next != active else { return false }

        completed = snapshot(at: now)
        if active.isEmpty {
            completed.total.count += 1
        }
        if next.isEmpty {
            if state == .playing {
                completed.resumedCount += 1
            }
            if state.error != nil {
                completed.failedCount += 1
            }
        }
        let added = next.subtracting(active)
        if added.contains(.cache) {
            completed.cache.count += 1
        }
        if added.contains(.audioOutput) {
            completed.audioOutput.count += 1
        }
        active = next
        changedAt = next.isEmpty ? nil : now
        return true
    }
}
