import Foundation
import MPVCore

/// Holds a native subtitle read until released or canceled by libmpv.
final class GatedSubtitleStream: MPVSeekableStream, @unchecked Sendable {

    private let condition = NSCondition()
    private let bytes = Data("1\n00:00:00,000 --> 00:00:10,000\nGated caption\n".utf8)
    private var waiting = false
    private var released = false
    private var canceled = false

    var byteCount: Int64 {
        Int64(bytes.count)
    }

    var isWaiting: Bool {
        condition.lock()
        defer {
            condition.unlock()
        }
        return waiting
    }

    func release(cancel: Bool = false) {
        condition.lock()
        released = true
        canceled = canceled || cancel
        condition.broadcast()
        condition.unlock()
    }

    func cancel() {
        release(cancel: true)
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        condition.lock()
        defer {
            condition.unlock()
        }
        waiting = true
        let deadline = Date().addingTimeInterval(10)
        while !released {
            if !condition.wait(until: deadline) {
                canceled = true
                break
            }
        }
        waiting = false
        guard !canceled else {
            throw CancellationError()
        }

        let start = Int(offset)
        return bytes.copyBytes(to: buffer, from: start ..< start + buffer.count)
    }
}
