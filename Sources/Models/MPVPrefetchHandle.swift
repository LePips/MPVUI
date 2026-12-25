import Foundation
import MPVCore
import Synchronization

/// A candidate for playback. Keep one handle per possible next item and pass the selected handle to the player.
public final class MPVPrefetchHandle: Sendable {

    /// The prepared position, including the creating player's default when configured.
    public let startTime: Duration?

    fileprivate let url: URL?
    private let active: Mutex<HTTPPrefetchOperation>
    private let streamURL: URL

    /// Waits for preparation to finish. Cancelling this wait leaves the handle available to other callers.
    /// Load the handle directly to start playback sooner.
    public var value: MPVMediaSource {
        get async throws {
            let operation = self.operation
            try await operation.cache.waitForCompletion()
            try Task.checkCancellation()
            guard operation.cache.claim() else { throw CancellationError() }

            return source
        }
    }

    fileprivate var isAvailable: Bool {
        operation.cache.isAvailable
    }

    private var operation: HTTPPrefetchOperation {
        active.withLock { $0 }
    }

    // A returned media source also keeps the candidate discoverable for same-player URL loads.
    private var source: MPVMediaSource {
        var source = MPVMediaSource(streamURL: streamURL) { [self] in
            let lease: HTTPPrefetchLease? = active.withLock { operation in
                if let lease = operation.cache.attach(operation) {
                    return lease
                }

                operation = operation.restartProbe()
                return operation.cache.attach(operation)
            }
            guard let lease else { throw CancellationError() }

            return try lease.open()
        }
        source.startTime = startTime
        let operation = self.operation
        if case .adaptive = operation.concurrency, operation.cache.completedFile == nil {
            source.streamPolicy = .network
        }
        return source
    }

    init(
        request: URLRequest,
        startTime: Duration?,
        maximumBytes: Int64,
        playbackCacheBytes: Int64,
        concurrency: MPVHTTPConcurrency,
        options: [String: String]
    ) {
        url = request.url
        self.startTime = startTime
        streamURL = MPVMediaSource.streamURL(filename: request.url?.lastPathComponent ?? "media")
        active = Mutex(HTTPPrefetchOperation(
            request: request,
            startTime: startTime,
            maximumBytes: maximumBytes,
            playbackCacheBytes: playbackCacheBytes,
            concurrency: concurrency,
            options: options
        ))
    }

    /// Stops an unused candidate and releases its ranges. Once handed off, playback owns the transfer.
    public func cancel() {
        let operation = self.operation
        if operation.cache.discard() {
            operation.task.cancel()
        }
    }

    func playbackSource() -> MPVMediaSource {
        operation.cache.claim()
        return source
    }

    func waitForPreparation() async throws -> MPVMediaSource {
        try await withTaskCancellationHandler {
            try await value
        } onCancel: {
            self.cancel()
        }
    }

    fileprivate func claimIfAvailable() -> MPVMediaSource? {
        operation.cache.claim() ? source : nil
    }
}

/// Keep lookup local to one player and only register plain URLs. Request headers
/// and credentials must never be inferred from the URL.
final class MPVPrefetchCandidates: @unchecked Sendable {

    private let lock = NSLock()
    private let handles = NSHashTable<MPVPrefetchHandle>.weakObjects()

    func register(_ handle: MPVPrefetchHandle) {
        lock.withLock { handles.add(handle) }
    }

    func resolve(_ source: MPVMediaSource, startTime: Duration?) -> MPVMediaSource {
        guard source.open == nil else { return source }

        let matching = lock.withLock { handles.allObjects }.filter { $0.url == source.url && $0.isAvailable }
        if matching.count == 1 {
            return matching.first?.claimIfAvailable() ?? source
        }

        let exact = matching.filter { ($0.startTime ?? .zero) == (startTime ?? .zero) }
        guard exact.count == 1 else { return source }

        return exact.first?.claimIfAvailable() ?? source
    }
}
