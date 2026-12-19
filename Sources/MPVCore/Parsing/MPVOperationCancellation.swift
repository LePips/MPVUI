import Foundation

/// Records cancellation even when it races with registering the native command.
package final class MPVOperationCancellation: @unchecked Sendable {

    private let lock = NSLock()
    private var cancelled = false

    package var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    @discardableResult
    package func cancel() -> Bool {
        lock.withLock {
            guard !cancelled else { return false }

            cancelled = true
            return true
        }
    }
}
