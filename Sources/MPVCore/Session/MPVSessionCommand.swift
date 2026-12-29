import Foundation

/// Typed playback operations shared by platform players.
public enum MPVSessionCommand: Sendable {

    /// Replaces the source. Omitted options use the session defaults.
    /// Audio-only media starts without a surface. Enabled video waits for one.
    case load(URL, playAutomatically: Bool? = nil, startTime: Duration? = nil)
    /// Replaces the current item with a reopenable media source.
    case loadSource(MPVMediaSource, playAutomatically: Bool? = nil, startTime: Duration? = nil)
    /// Starts or resumes playback, including replay after stop.
    case play
    /// Pauses without discarding the user's source.
    case pause
    /// Toggles the current playback intention.
    case togglePlayback
    /// Stops playback and releases native decode and rendering resources.
    case stop
    /// Seeks to an absolute position.
    case seek(to: Duration)
    /// Seeks relative to the current or pending position.
    case seekByOffset(Duration)
    /// Steps one video frame forward and pauses playback.
    case stepForward
    /// Steps one video frame backward and pauses playback.
    case stepBackward
    /// Changes volume, clamped to the supported range.
    case setVolume(Double)
    /// Changes the mute setting.
    case setMuted(Bool)
    /// Toggles mute against the latest serialized session state.
    case toggleMute
    /// Changes the playback speed.
    case setPlaybackRate(Double)
    /// Selects a video, audio, or primary subtitle track.
    case selectTrack(MPVMediaTrackIdentifier)
    /// Selects or disables the specified subtitle role.
    case selectSubtitle(MPVMediaTrackIdentifier?, for: MPVSubtitleRole = .primary)
    /// Disables one track type.
    case disableTrack(MPVTrackType)
    /// Enables or disables text subtitle interception and delivery.
    case setTextSubtitleInterceptionEnabled(Bool)
    /// Replaces the audio curve for this and subsequent loads.
    case setAudioEqualizer(MPVAudioEqualizer)
    /// Replaces the ordered GPU shader chain during playback. Pass an empty array to clear it.
    case setVideoShaders([MPVRenderingQuality.ShaderSource])
    /// Enables or disables detailed diagnostics sampling.
    case setDiagnosticsEnabled(Bool)
    /// Sets a caller-owned native property.
    case setProperty(String, to: String)
    /// Executes a validated native command.
    case executeCommand(String, arguments: [String] = [])
    /// Adds an external track, optionally selecting it in a subtitle role.
    case loadExternalTrack(URL, type: MPVTrackType, select: Bool = true, subtitleRole: MPVSubtitleRole? = nil)
    /// Clears the last recoverable error without changing a failed lifecycle.
    case clearLastError
}

/// Identifies one accepted operation and the load generation it addresses.
public struct MPVSessionOperation: Equatable, Sendable {

    /// Monotonically increasing operation identity within this session.
    public let id: UInt64
    /// The load identity after this operation is submitted.
    public let generation: UInt64
}

public extension MPVSession {

    /// The most recent copied playback state.
    ///
    /// Access waits for previously enqueued session work to finish.
    var snapshot: MPVSessionSnapshot {
        queue.sync { latestSnapshot }
    }

    /// Waits until the presentation sink has applied all previously enqueued updates.
    package func synchronizeUpdates() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if case .observersOnly = updateDelivery {
                    continuation.resume()
                } else {
                    // The session queue submits emissions and this barrier in FIFO order,
                    // including updates already accepted when the session closed.
                    DispatchQueue.main.async { continuation.resume() }
                }
            }
        }
    }

    package func closeImmediately() {
        guard !isClosed else { return }

        isClosed = true
        latestSnapshot.requestedVideoFeatures = nil
        // Teardown can publish a pause or subtitle clear before the state
        // transition. A closed snapshot must already describe stopped playback.
        latestSnapshot.apply(.state(.stopped))
        eventDrainSource.cancel()
        destroyHandle(preservePlayback: false)

        if !latestSnapshot.isClosed {
            record(.state(.stopped))
        }

        renderTarget = nil

        for observer in observers.values {
            observer.finish()
        }

        observers.removeAll()
        if case .presentation = updateDelivery {
            updateDelivery = .finished
        }
    }

    package func clearLastError() {
        queue.async { [weak self] in
            guard let self, !self.isClosed, self.latestSnapshot.state.error == nil else { return }

            self.latestSnapshot.error = nil
            self.notifyObservers(.snapshot(self.latestSnapshot))
        }
    }

    // Controllers need the initial value synchronously and each later change in
    // order. Subscribe on the same queue turn to avoid a gap or a second replay.
    package func observeSnapshots() -> (initial: MPVSessionSnapshot, stream: AsyncStream<MPVSessionSnapshot>) {
        observe(StreamObserver.snapshots)
    }

    /// Submits a command and returns its operation identifier and load generation.
    ///
    /// Submission waits for previously enqueued session work. Acceptance does not
    /// confirm native completion. Observe ``makeEventStream()`` for results and playback errors.
    ///
    /// - Throws: ``MPVPlayerError/clientUnavailable`` if the session is closed.
    @discardableResult
    func send(_ command: MPVSessionCommand, sourceArgument: String? = nil) throws -> MPVSessionOperation {
        try submit { generation in
            switch command {
            case let .load(url, playAutomatically, startTime):
                generation &+= 1
                load(
                    url,
                    playAutomatically: playAutomatically,
                    startTime: startTime,
                    generation: generation,
                    sourceArgument: sourceArgument
                )

            case let .loadSource(source, playAutomatically, startTime):
                generation &+= 1
                load(
                    source,
                    playAutomatically: playAutomatically,
                    startTime: startTime,
                    generation: generation,
                    sourceArgument: sourceArgument
                )

            case .play: play()

            case .pause: pause()

            case .togglePlayback: togglePlayback()

            case .stop:
                generation &+= 1
                stop(generation: generation)

            case let .seek(time): seek(.absolute(time), precision: .exact)

            case let .seekByOffset(time): seek(.relative(time), precision: .exact)

            case .stepForward: frameStep(backward: false)

            case .stepBackward: frameStep(backward: true)

            case let .setVolume(value): setVolume(value)

            case let .setMuted(value): setMuted(value)

            case .toggleMute: toggleMute()

            case let .setPlaybackRate(value): setPlaybackRate(value)

            case let .selectTrack(value): selectTrack(value)

            case let .selectSubtitle(value, role): selectSubtitle(value, for: role)

            case let .disableTrack(value): disableTrack(value)

            case let .setTextSubtitleInterceptionEnabled(value): setTextSubtitleInterceptionEnabled(value)

            case let .setAudioEqualizer(value): setAudioEqualizer(value)

            case let .setVideoShaders(sources): setVideoShaders(sources)

            case let .setDiagnosticsEnabled(value): setDiagnosticsEnabled(value)

            case let .setProperty(name, value): performPropertySet(name, value: value)

            case let .executeCommand(name, arguments):
                performCommand(name, arguments: arguments) { session in
                    generation &+= 1
                    session.stop(generation: generation)
                }

            case let .loadExternalTrack(url, type, select, role):
                loadExternalTrack(url, type: type, select: select, subtitleRole: role ?? .primary)

            case .clearLastError:
                clearLastError()
            }
        }
    }

    /// Submits an absolute or relative seek with the requested precision.
    /// Returns its operation identifier and generation, or throws if the session is closed.
    @discardableResult
    func sendSeek(_ position: MPVSeekPosition, precision: MPVSeekPrecision) throws -> MPVSessionOperation {
        try submit { _ in seek(position, precision: precision) }
    }

    /// Accumulates renderer requests for the current source without changing its output.
    @discardableResult
    func requestVideoFeatures(_ features: Set<MPVVideoFeature>) -> MPVVideoFeatureRequestResult {
        queue.sync {
            guard !isClosed else { return latestSnapshot.videoFeatureCapabilities.requestResult(for: features) }

            latestSnapshot.requestedVideoFeatures = (latestSnapshot.requestedVideoFeatures ?? []).union(features)
            notifyObservers(.snapshot(latestSnapshot))

            return latestSnapshot.videoFeatureCapabilities.requestResult(for: latestSnapshot.requestedVideoFeatures ?? features)
        }
    }

    /// Creates a stream of complete playback states and log messages in delivery order.
    ///
    /// Each stream starts with the current state and buffers all subsequent events.
    /// Canceling iteration removes the observer. Closing the session finishes every stream.
    /// A stream created after closing yields the final state and then finishes.
    func makeEventStream() -> AsyncStream<MPVSessionEvent> {
        observe(StreamObserver.events).stream
    }

    /// Permanently closes the session after detaching native notification sources.
    /// Repeated calls are harmless, and further commands are rejected.
    func close() {
        shutdownSynchronously()
    }

    private func observe<Element: Sendable>(
        _ makeObserver: (AsyncStream<Element>.Continuation) -> StreamObserver
    ) -> (initial: MPVSessionSnapshot, stream: AsyncStream<Element>) {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Element>.makeStream()

        continuation.onTermination = { [weak self] _ in
            self?.queue.async { [weak self] in self?.observers.removeValue(forKey: id) }
        }

        let observer = makeObserver(continuation)
        let initial = queue.sync {
            if case let .events(events) = observer {
                events.yield(.snapshot(latestSnapshot))
            }

            if isClosed {
                continuation.finish()
            } else {
                observers[id] = observer
            }
            return latestSnapshot
        }

        return (initial, stream)
    }

    private func submit(_ accept: (inout UInt64) -> Void) throws -> MPVSessionOperation {
        try queue.sync {
            guard !isClosed else { throw MPVPlayerError.clientUnavailable }

            let id = nextOperationID
            nextOperationID &+= 1
            // A concurrent submit may already be queued ahead of the load or
            // stop enqueued below. Reserve its generation before leaving the queue.
            var generation = max(submittedGeneration, currentGeneration)
            accept(&generation)
            submittedGeneration = generation
            return MPVSessionOperation(id: id, generation: generation)
        }
    }
}
