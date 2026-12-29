import CMPV
import Dispatch
import Foundation

public extension MPVSession {

    /// Seeks and waits for playback to restart at the destination, preserving playback intent.
    /// Requests during loading wait for readiness. Seeking after EOF reopens the same source.
    /// A newer seek, source replacement, stop, or task cancellation cancels the wait.
    /// Cancellation does not undo an already accepted native seek.
    ///
    /// - Throws: `MPVPlayerError` if seeking is unavailable, fails, or times out,
    ///   or `CancellationError` if the request is canceled or superseded.
    func seekAndWait(to position: Duration, timeout: Duration = .seconds(8)) async throws -> MPVSeekResult {
        try await seekAndWait(to: position, precision: .exact, timeout: timeout)
    }

    /// Seeks with the requested precision and returns the resolved playback position.
    func seekAndWait(
        to position: Duration,
        precision: MPVSeekPrecision,
        timeout: Duration = .seconds(8)
    ) async throws -> MPVSeekResult {
        try await performSeek(.absolute(position), precision: precision, timeout: timeout, pausesAfterEnd: false)
    }
}

package extension MPVSession {

    func seek(to time: Duration, precision: MPVSeekPrecision = .exact) {
        seek(.absolute(time), precision: precision)
    }

    func seek(by offset: Duration, precision: MPVSeekPrecision = .exact) {
        seek(.relative(offset), precision: precision)
    }

    func seek(_ position: MPVSeekPosition, precision: MPVSeekPrecision) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }

            self.requestSeek(position, precision: precision)
        }
    }

    @discardableResult
    func requestSeek(_ position: MPVSeekPosition, precision: MPVSeekPrecision) -> Bool {
        // Resolve relative offsets against the previous intent before superseding it.
        let destination = seekDestination(position, precision: precision)
        guard !isFileLoaded || canScheduleSeek(to: destination.position) else { return false }

        scheduleSeek(to: destination)
        return true
    }

    // During discovery an exact seek can set the startup position without
    // first starting and then resetting the audio and video clocks.
    func applyStartupSeek() {
        seeks.discardExpired()
        guard let seek = seeks.queued, seek.precision == .exact, getFlag("seekable") == true else { return }

        let status = setPropertyImmediately("file-local-options/start", to: Self.format(seek.position))
        if status >= 0 {
            seeks.consumeQueued()
        } else {
            publishCommandError(status, context: "Set startup position")
        }
    }

    func prepareSeeksAfterLoad() {
        if lastSeekable {
            seeks.clamp(to: lastDuration)
        }
        applyDeferredSeek()
    }

    @discardableResult
    func applyDeferredSeek(validatedForImmediateDispatch: Bool = false) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        seeks.discardExpired()
        guard isFileLoaded, seeks.inFlight == nil, let seek = seeks.queued else { return false }

        // FILE_LOADED precedes the initial restart and the first cache window.
        if !hasPlaybackStarted, seek.precision == .keyframes || !lastSeekable {
            return false
        }
        guard validatedForImmediateDispatch || canSeek(to: seek.position) else {
            seeks.reset(throwing: MPVPlayerError.seekUnavailable)
            return false
        }

        if seek.prefersFollowingKeyframe,
           let nativePosition = getDouble("time-pos").flatMap(Duration.init(mpvSeconds:)), nativePosition < seek.position
        {
            return submitSeek(.relative(seek.position - nativePosition), destination: seek)
        }
        // If the new playhead is already beyond a forward request, approach
        // its timestamp from the preceding keyframe before advancing.
        return submitSeek(.absolute(seek.position), destination: seek, advanceFromPrecedingKeyframe: seek.prefersFollowingKeyframe)
    }

    func advanceSeekOnRestart() -> Bool {
        let restarted = seeks.didRestart()
        if seeks.queued != nil {
            return applyDeferredSeek() || seeks.inFlight != nil
        }
        guard let restarted, restarted.advanceFromPrecedingKeyframe,
              lastPosition < restarted.destination.position else { return false }

        return submitSeek(.relative(restarted.destination.position - lastPosition), destination: restarted.destination)
    }

    func performSeek(
        _ position: MPVSeekPosition,
        precision: MPVSeekPrecision = .exact,
        timeout: Duration,
        pausesAfterEnd: Bool
    ) async throws -> MPVSeekResult {
        let cancellation = MPVOperationCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !cancellation.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard !isClosed, sourceURL != nil, isFileLoaded || isLoading || didReachEnd else {
                        continuation.resume(throwing: MPVPlayerError.seekUnavailable)
                        return
                    }
                    guard timeout > .zero else {
                        continuation.resume(throwing: MPVPlayerError.seekTimedOut)
                        return
                    }

                    // Drain older restarts before this operation can claim one.
                    drainEvents()
                    let destination = seekDestination(position, precision: precision)
                    guard isLoading || ((isFileLoaded || didReachEnd) && canScheduleSeek(to: destination.position)) else {
                        continuation.resume(throwing: MPVPlayerError.seekUnavailable)
                        return
                    }

                    let target = destination.position
                    if didReachEnd, lastDuration > .zero, target >= lastDuration {
                        seeks.reset()
                        let result = MPVSeekResult(generation: currentGeneration, target: target, position: lastDuration)
                        publish(.seekCompleted(result))
                        continuation.resume(returning: result)
                        return
                    }

                    let deadline = ContinuousClock.now + timeout
                    var request = MPVSeekCoordinator.Waiter(
                        deadline: deadline,
                        generation: currentGeneration,
                        destination: destination,
                        cancellation: cancellation,
                        continuation: continuation
                    )
                    request.timeout = Task { [weak self] in
                        do {
                            try await Task.sleep(until: deadline, clock: .continuous)
                        } catch {
                            return
                        }
                        self?.queue.async { [weak self] in
                            guard let self, self.seeks.waiter?.cancellation === cancellation else {
                                return
                            }

                            self.seeks.cancelWaiter(throwing: MPVPlayerError.seekTimedOut)
                        }
                    }

                    if didReachEnd, sourceURL != nil {
                        seeks.replace(with: request)
                        if pausesAfterEnd {
                            shouldAutoPlay = false
                        }
                        isPaused = !shouldAutoPlay
                        reloadCurrentSource(at: destination)
                    } else {
                        scheduleSeek(to: destination, waiter: request)
                    }
                }
            }
        } onCancel: { [weak self] in
            cancellation.cancel()
            self?.queue.async { [weak self] in
                guard let self, self.seeks.waiter?.cancellation === cancellation else {
                    return
                }

                self.seeks.cancelWaiter()
            }
        }
    }

    func completePendingSeek(at position: Duration) {
        guard let request = seeks.takeWaiter() else { return }
        guard !request.cancellation.isCancelled, request.generation == currentGeneration else {
            request.continuation.resume(throwing: CancellationError())
            return
        }

        let result = MPVSeekResult(generation: currentGeneration, target: request.destination.position, position: position)
        publish(.seekCompleted(result))
        request.continuation.resume(returning: result)
    }

    private func normalizedSeekTarget(_ position: Duration) -> Duration {
        // Clamping to a stream's reported duration could turn an out-of-cache request into a seek to EOF.
        lastSeekable && lastDuration > .zero ? clamped(position, to: .zero ... lastDuration) : position.clampPositiveOrZero
    }

    private func scheduleSeek(to destination: MPVSeekCoordinator.Destination, waiter: MPVSeekCoordinator.Waiter? = nil) {
        // Supersede the caller even when the existing command can supply its
        // restart. A queued realignment after video attachment must still run.
        let reuse = !didReachEnd && seeks.queued == nil && seeks.inFlight?.generation == currentGeneration
            && seeks.inFlight?.destination == destination
        seeks.replace(with: waiter)
        if isFileLoaded {
            guard !reuse else { return }

            // mpv can merge commands and change their precision. Wait for the earlier restart.
            seeks.enqueue(destination)
            // Once playback starts, admission just checked the live cache window.
            // A later restart or load must check again before sending a deferred seek.
            applyDeferredSeek(validatedForImmediateDispatch: hasPlaybackStarted)
            return
        }

        // An unsent wait can be withdrawn without moving the load's original start time.
        if seeks.waiter != nil || (handle != nil && isLoading && !needsSourceLoad) {
            seeks.enqueue(destination)
        } else {
            seeks.prepareLoad(at: destination)
        }
        guard seeks.waiter == nil else { return }

        lastPosition = destination.position
        publishTiming()
    }

    private func canScheduleSeek(to target: Duration) -> Bool {
        (isFileLoaded && !hasPlaybackStarted) || canSeek(to: target)
    }

    // A non-seekable input can still seek within the demuxer's retained packets.
    // Read the live window because the last published cache snapshot may be stale.
    private func canSeek(to target: Duration) -> Bool {
        if lastSeekable {
            return true
        }
        guard isFileLoaded else { return false }

        return withNode("demuxer-cache-state") { MPVDemuxCache.contains(target, in: $0) } ?? false
    }

    private func seekDestination(_ position: MPVSeekPosition, precision: MPVSeekPrecision) -> MPVSeekCoordinator.Destination {
        let pending = seeks.pendingDestination()
        switch position {
        case let .absolute(time):
            return .init(position: normalizedSeekTarget(time), precision: precision)
        case let .relative(offset):
            let current = pending?.position ?? seeks.startTime
                ?? (isFileLoaded && !didReachEnd ? getDouble("time-pos").flatMap(Duration.init(mpvSeconds:)) : nil)
                ?? lastPosition
            return .init(
                position: normalizedSeekTarget(current + offset),
                precision: precision,
                prefersFollowingKeyframe: precision == .keyframes && offset > .zero
            )
        }
    }

    private func submitSeek(
        _ position: MPVSeekPosition,
        destination: MPVSeekCoordinator.Destination,
        advanceFromPrecedingKeyframe: Bool = false
    ) -> Bool {
        let arguments = switch position {
        case .absolute: ["seek", Self.format(destination.position), destination.precision.absoluteFlag]
        case let .relative(offset): ["seek", Self.format(offset), destination.precision.relativeFlag]
        }
        let previousPhase = bufferingPhase
        if hasPlaybackStarted, configuration.cache.seekBufferDuration != nil {
            applyBufferingPolicy(.seek)
        }
        persistEqualizerAdjustments()
        let status = runCommand(arguments)
        guard status >= 0 else {
            if previousPhase != bufferingPhase {
                applyBufferingPolicy(previousPhase)
            }
            seeks.consumeQueued()
            if seeks.waiter != nil {
                let error = MPVPlayerError.seekFailed(code: status, message: mpvErrorMessage(status))
                seeks.cancelWaiter(throwing: error)
                publish(.error(error, fatal: false))
            } else {
                publishCommandError(status, context: "Seek")
            }
            return false
        }

        streams.primaryFeedback?.prepareForSeek()
        seeks.didSubmit(destination, generation: currentGeneration, advanceFromPrecedingKeyframe: advanceFromPrecedingKeyframe)
        return true
    }
}
