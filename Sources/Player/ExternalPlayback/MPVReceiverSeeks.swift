import CoreMedia
import Foundation

/// Tracks seeks for one AVPlayer item. A paused receiver may update its clock
/// without delivering a completion, even when several seeks overlap.
struct MPVReceiverSeeks {

    struct Request {

        let id = UUID()
        let itemID: ObjectIdentifier
        let target: Double
        let pausedOrigin: Double?
        let toleranceBefore: CMTime
        let toleranceAfter: CMTime
        let started = ContinuousClock.now

        fileprivate var landingRange: ClosedRange<Double> {
            let lower = toleranceBefore == .zero ? target - MPVReceiverSeeks.tick : -.infinity
            let upper = toleranceAfter == .zero ? target + MPVReceiverSeeks.tick : .infinity
            return lower ... upper
        }
    }

    static let timescale: CMTimeScale = 600
    private static let tick = 1.0 / Double(timescale)

    private(set) var current: Request?
    private var supersededRanges: [UUID: ClosedRange<Double>] = [:]
    private var previous: Double?

    mutating func submit(_ request: Request) {
        if let current {
            supersededRanges[current.id] = current.landingRange
        }
        current = request
        previous = nil
    }

    /// Returns whether the acknowledgement belongs to the current request.
    mutating func complete(_ id: UUID, finished: Bool) -> Bool {
        guard current?.id == id else {
            if !finished {
                supersededRanges.removeValue(forKey: id)
            }
            return false
        }

        current = nil
        // A rejection rules out only that seek. An older one can still land.
        if finished {
            supersededRanges.removeAll()
        }
        return true
    }

    mutating func observesLanding(at time: Double?) -> Bool {
        // A playing clock may advance and then pause without ever seeking.
        guard let current, let origin = current.pausedOrigin, let time, time.isFinite, current.landingRange.contains(time) else {
            previous = nil
            return false
        }

        let exact = abs(time - current.target) <= Self.tick
        let moved = origin.isFinite && abs(time - origin) > Self.tick
        guard (exact && (supersededRanges.isEmpty || moved)) ||
            (moved && !supersededRanges.values.contains(where: { $0.contains(time) }))
        else {
            previous = nil
            return false
        }

        defer { previous = time }
        return previous.map { abs(time - $0) <= Self.tick } ?? false
    }
}
