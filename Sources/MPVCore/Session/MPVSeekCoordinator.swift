import Foundation

/// Owned by the session queue. A submitted command keeps its restart even when
/// its caller stops waiting. Only the newest unsent destination can follow it.
struct MPVSeekCoordinator {

    struct Destination: Equatable {

        var position: Duration
        let precision: MPVSeekPrecision
        // mpv only picks the following keyframe for positive relative seeks.
        var prefersFollowingKeyframe = false
    }

    struct NativeCommand {

        let generation: UInt64
        let destination: Destination
        let advanceFromPrecedingKeyframe: Bool
        var sawSeek = false
    }

    struct Waiter {

        let deadline: ContinuousClock.Instant
        let generation: UInt64
        var destination: Destination
        let cancellation: MPVOperationCancellation
        let continuation: CheckedContinuation<MPVSeekResult, any Error>
        var timeout: Task<Void, Never>?
    }

    private(set) var startTime: Duration?
    private(set) var queued: Destination?
    private(set) var inFlight: NativeCommand?
    private(set) var waiter: Waiter?

    // Relative seeks, track recovery and surface changes can arrive before
    // the queued timeout or cancellation callback withdraws an unsent target.
    mutating func pendingDestination() -> Destination? {
        discardExpired()
        return queued ?? waiter?.destination ?? inFlight?.destination
    }

    mutating func reset(startTime: Duration? = nil, throwing error: any Error = CancellationError()) {
        cancelWaiter(throwing: error)
        self.startTime = startTime
        queued = nil
        inFlight = nil
    }

    mutating func replace(with request: Waiter? = nil) {
        cancelWaiter()
        queued = nil
        waiter = request
    }

    // The start option cannot express keyframe precision. Preserve those
    // requests until the new source has produced its first frame.
    mutating func prepareLoad(at destination: Destination) {
        inFlight = nil
        startTime = destination.precision == .exact ? destination.position : nil
        queued = destination.precision == .keyframes ? destination : nil
    }

    mutating func didSubmitLoad() {
        startTime = nil
    }

    mutating func enqueue(_ destination: Destination) {
        queued = destination
    }

    mutating func clamp(to duration: Duration) {
        guard duration > .zero else { return }

        if let target = waiter?.destination.position {
            waiter?.destination.position = min(target, duration)
        }
        if let target = queued?.position {
            queued?.position = min(target, duration)
        }
    }

    mutating func consumeQueued() {
        queued = nil
    }

    mutating func didSubmit(_ destination: Destination, generation: UInt64 = 0, advanceFromPrecedingKeyframe: Bool = false) {
        queued = nil
        inFlight = NativeCommand(
            generation: generation,
            destination: destination,
            advanceFromPrecedingKeyframe: advanceFromPrecedingKeyframe
        )
    }

    mutating func didSeek() {
        inFlight?.sawSeek = true
    }

    // Startup can produce an unrelated restart before mpv starts our command.
    mutating func didRestart() -> NativeCommand? {
        guard inFlight?.sawSeek == true else { return nil }

        return retireNative()
    }

    @discardableResult
    mutating func retireNative() -> NativeCommand? {
        defer { inFlight = nil }
        return inFlight
    }

    mutating func settledDestination(at position: Duration) -> Destination? {
        discardExpired()
        guard inFlight == nil, queued == nil, let target = waiter?.destination,
              target.precision == .keyframes || abs((position - target.position).seconds) < 1 else { return nil }

        return target
    }

    // A seek past the final keyframe can retire the output without a restart.
    func reachedEnd(duration: Duration, terminal: NativeCommand?) -> Bool {
        guard duration > .zero, let target = waiter?.destination else { return false }

        if target.position >= duration - .milliseconds(1) {
            return true
        }

        return target.prefersFollowingKeyframe && terminal?.sawSeek == true
            && terminal?.destination == target && terminal?.advanceFromPrecedingKeyframe == false
    }

    // Cancellation and timeout delivery can be queued behind native events.
    mutating func discardExpired() {
        guard let waiter else { return }

        if waiter.cancellation.isCancelled {
            cancelWaiter()
        } else if ContinuousClock.now >= waiter.deadline {
            cancelWaiter(throwing: MPVPlayerError.seekTimedOut)
        }
    }

    mutating func cancelWaiter(throwing error: any Error = CancellationError()) {
        guard let request = takeWaiter() else { return }

        queued = nil
        request.continuation.resume(throwing: error)
    }

    mutating func takeWaiter() -> Waiter? {
        guard let request = waiter else { return nil }

        waiter = nil
        request.timeout?.cancel()
        return request
    }
}
