import Foundation
import MPVCore
import Synchronization

/// How a finite, validated HTTP source fills its rolling cache.
public enum MPVHTTPConcurrency: Sendable {

    /// Issue at most one request at a time.
    case sequential
    /// Use a fixed window of 1...8 requests until a transient failure.
    case fixed(Int)
    /// Start with one request and grow up to the specified maximum (1...8) when playback falls behind.
    /// By default expensive, constrained and unavailable paths stay sequential. Supply a policy to manage path changes yourself.
    case adaptive(maximum: Int = 4, network: MPVHTTPNetworkPolicy? = nil)

    static let maximumRequests = 8

    var maximum: Int {
        switch self {
        case .sequential: 1
        case let .fixed(limit), let .adaptive(limit, _): min(Self.maximumRequests, max(1, limit))
        }
    }
}

/// A host-managed network limit for one or more adaptive sources. Changes also reset throughput estimates.
public final class MPVHTTPNetworkPolicy: @unchecked Sendable {

    private let lock = NSLock()
    private let readers = NSHashTable<MPVHTTPRangeReader>.weakObjects()
    private var maximum: Int

    /// Replaces automatic path monitoring. Use one request for Low Data Mode or expensive paths.
    public init(maximumConcurrentRequests: Int) {
        maximum = min(MPVHTTPConcurrency.maximumRequests, max(1, maximumConcurrentRequests))
    }

    /// Reports a new path or limit, clamped to 1...8. Call even when a new interface has the same limit.
    public func update(maximumConcurrentRequests: Int) {
        lock.withLock {
            maximum = min(MPVHTTPConcurrency.maximumRequests, max(1, maximumConcurrentRequests))
            for reader in readers.allObjects {
                reader.networkChanged(maximum: maximum)
            }
        }
    }

    func register(_ reader: MPVHTTPRangeReader) {
        lock.withLock {
            readers.add(reader)
            reader.networkChanged(maximum: maximum, initial: true)
        }
    }
}

/// Count overlapping transfers once in the time denominator. Exclude idle demux time and disk hits.
final class MPVHTTPTransferMeter: Sendable {

    struct Reading: Sendable {

        var bytes: Int64 = 0
        var active: Duration = .zero
    }

    private struct State {

        var reading = Reading()
        var requests = 0
        var start = ContinuousClock.now
    }

    private let state = Mutex(State())

    var isIdle: Bool {
        state.withLock { $0.requests == 0 }
    }

    func start() {
        state.withLock {
            if $0.requests == 0 {
                $0.start = .now
            }
            $0.requests += 1
        }
    }

    func receive(_ count: Int) {
        state.withLock { $0.reading.bytes += Int64(count) }
    }

    func finish() {
        state.withLock {
            $0.requests -= 1
            if $0.requests == 0 {
                $0.reading.active += .now - $0.start
            }
        }
    }

    func snapshot() -> Reading {
        state.withLock {
            var result = $0.reading
            if $0.requests > 0 {
                result.active += .now - $0.start
            }
            return result
        }
    }
}

/// One controller per native open. Decisions use active transfer time so full caches cannot look like slow downloads.
struct MPVHTTPAdaptation {

    private struct Window {

        let start: MPVHTTPTransferMeter.Reading
        let position: Duration
        let ahead: Double
        var stalled = false
    }

    let adaptive: Bool
    private(set) var status: MPVHTTPRangeStatus
    private let maximum: Int
    private var networkMaximum = 1
    private var window: Window?
    private var trial: (previous: Int, baseline: Double)?
    private var mediaRate: Double?
    private var stableSince: ContinuousClock.Instant?
    private var cooldown: ContinuousClock.Instant?

    init(_ policy: MPVHTTPConcurrency) {
        maximum = policy.maximum
        if case .adaptive = policy {
            adaptive = true
            status = .init(requestLimit: 1)
        } else {
            adaptive = false
            status = .init(requestLimit: maximum)
        }
    }

    mutating func reset(_ reason: MPVHTTPRangeStatus.Reason, networkLimit: Int? = nil, at now: ContinuousClock.Instant = .now) {
        if let networkLimit {
            networkMaximum = networkLimit
        }
        if reason == .sequentialFallback {
            networkMaximum = 1
        }
        status = .init(requestLimit: 1)
        status.reason = reason
        cooldown = reason == .backpressure ? now + .seconds(10) : nil
        resetSamples()
    }

    mutating func resetSamples() {
        window = nil
        stableSince = nil
        trial = nil
        mediaRate = nil
        status.downloadBytesPerSecond = 0
        status.consumptionBytesPerSecond = 0
    }

    mutating func update(
        _ sample: MPVStreamPlayback,
        reading: MPVHTTPTransferMeter.Reading,
        byteCount: Int64,
        at now: ContinuousClock.Instant = .now
    ) {
        guard sample.isActive || sample.isFillingInitialBuffer, sample.rate > 0, sample.rate.isFinite else {
            window = nil
            stableSince = nil
            return
        }

        let seconds = sample.buffer.bufferedDurationAhead.seconds
        let ahead = seconds / sample.rate
        let stalled = sample.buffer.waitReasons.contains(.cache)
        let limit = status.requestLimit
        if adaptive, limit > 1, !stalled, ahead >= 5 || sample.isIdle {
            if let stableSince, now - stableSince >= .seconds(20) {
                status.requestLimit = max(1, limit / 2)
                status.reason = .stable
                cooldown = now + .seconds(4)
                resetSamples()
                return
            }
            if stableSince == nil {
                stableSince = now
            }
        } else {
            stableSince = nil
        }
        guard !sample.isIdle else {
            window = nil
            return
        }

        let next = Window(start: reading, position: sample.position, ahead: ahead, stalled: stalled)
        if window == nil {
            window = next
        }
        if stalled {
            window?.stalled = true
        }
        // Count download time during initial buffering, but do not compete
        // with the first playable range until playback can actually start.
        guard sample.isActive, let previous = window else { return }

        // A complete observation spans several demux bursts. A cache pause is evidence even if
        // playback refilled before the end of this interval. A stopped decoder clock alone isn't.
        let elapsed = (reading.active - previous.start.active).seconds
        guard elapsed >= (trial == nil ? 1.5 : 2) else { return }

        window = next

        if seconds >= 0.25, sample.buffer.bytesAhead > 0 {
            let rate = Double(sample.buffer.bytesAhead) / seconds
            mediaRate = mediaRate.map { 0.7 * $0 + 0.3 * rate } ?? rate
        }
        let average = sample.duration > .zero ? Double(byteCount) / sample.duration.seconds : 0
        let demand = (mediaRate ?? average) * sample.rate
        let speed = Double(reading.bytes - previous.start.bytes) / elapsed
        let old = status.downloadBytesPerSecond
        status.downloadBytesPerSecond = old == 0 || trial != nil ? speed : 0.5 * (old + speed)
        status.consumptionBytesPerSecond = demand
        guard adaptive, demand > 0, speed > 0, cooldown.map({ now >= $0 }) ?? true else { return }

        if let trial {
            self.trial = nil
            if speed < trial.baseline * 1.15 {
                status.requestLimit = trial.previous
                status.reason = .noImprovement
                cooldown = now + .seconds(30)
                return
            }
        }
        let cap = min(maximum, networkMaximum)
        let shrinking = sample.position > previous.position && ahead < previous.ahead - 0.1
        guard limit < cap, ahead < 5, shrinking || previous.stalled,
              speed < demand * 0.95, status.downloadBytesPerSecond < demand * 0.95 else { return }

        trial = (limit, speed)
        status.requestLimit = min(cap, limit * 2)
        status.reason = .starvation
        stableSince = nil
    }
}
