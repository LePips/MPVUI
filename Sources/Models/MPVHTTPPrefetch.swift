import Darwin
import Foundation
import MPVCore

/// Each snapshot describes the validated ranges of an append-only file.
/// File offsets are independent of the gaps between the container header, index and seek target.
struct HTTPPreparedData: Sendable {

    enum Read {

        case hit(Int)
        case gap(Range<Int64>)
    }

    private struct Span {

        var bytes: Range<Int64>
        let position: Int64
    }

    let disk: FileHandle
    let byteCount: Int64
    private(set) var count: Int64 = 0
    private var spans: [Span] = []

    init(disk: FileHandle, byteCount: Int64) {
        self.disk = disk
        self.byteCount = byteCount
    }

    /// Returns the uncached interval containing the offset, or the next gap after a disk hit.
    func gap(atOrAfter offset: Int64) -> Range<Int64> {
        var start: Int64 = 0
        for span in spans {
            if offset < span.bytes.lowerBound, start < span.bytes.lowerBound {
                return start ..< span.bytes.lowerBound
            }
            start = span.bytes.upperBound
        }
        return start ..< byteCount
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Read {
        // Stop at the first span that contains or follows the requested byte.
        guard let index = spans.firstIndex(where: { offset < $0.bytes.upperBound }) else {
            return .gap((spans.last?.bytes.upperBound ?? 0) ..< byteCount)
        }

        let span = spans[index]
        if offset < span.bytes.lowerBound {
            let start = index == 0 ? 0 : spans[index - 1].bytes.upperBound
            return .gap(start ..< span.bytes.lowerBound)
        }

        let position = span.position + (offset - span.bytes.lowerBound)
        let length = min(buffer.count, Int(span.bytes.upperBound - offset))
        let copied = pread(disk.fileDescriptor, buffer.baseAddress, length, position)
        guard copied > 0 else { throw URLError(.cannotOpenFile) }

        return .hit(copied)
    }

    fileprivate mutating func append(_ bytes: Data, at offset: Int64) throws {
        try disk.write(contentsOf: bytes)
        let end = offset + Int64(bytes.count)
        let index = spans.firstIndex { $0.bytes.lowerBound > offset } ?? spans.count
        if index > 0,
           spans[index - 1].bytes.upperBound == offset,
           spans[index - 1].position + Int64(spans[index - 1].bytes.count) == count
        {
            spans[index - 1].bytes = spans[index - 1].bytes.lowerBound ..< end
        } else {
            spans.insert(Span(bytes: offset ..< end, position: count), at: index)
        }
        count += Int64(bytes.count)
    }
}

/// mpv serializes reads on the single probe cursor. Only after native close can the worker fill ahead.
final class HTTPPrefetchWriter: MPVSeekableStream, @unchecked Sendable {

    private let cache: HTTPPrefetchCache
    private let reader: MPVHTTPRangeReader
    private let limit: Int64
    private var stored: HTTPPreparedData
    private var nextOffset: Int64 = 1
    private var failure: Error?

    var byteCount: Int64 {
        stored.byteCount
    }

    init(cache: HTTPPrefetchCache, reader: MPVHTTPRangeReader, file: HTTPRangeFile, firstByte: UInt8, maximumBytes: Int64) throws {
        self.cache = cache
        self.reader = reader
        limit = min(reader.byteCount, maximumBytes)
        stored = HTTPPreparedData(disk: reader.disk, byteCount: reader.byteCount)
        try stored.append(Data([firstByte]), at: 0)
        cache.install(file: file, reader: reader, stored: stored)
    }

    func prepare(filename: String, startTime: Duration, options: [String: String]) throws {
        guard cache.isPreparing else { return }

        if startTime > .zero, limit < byteCount {
            do {
                try cache.probe.run(reader: self, filename: filename, startTime: startTime, options: options)
            } catch {
                throw failure ?? error
            }
            if let failure {
                throw failure
            }
        }
        while stored.count < limit, nextOffset < byteCount {
            let gap = stored.gap(atOrAfter: nextOffset)
            guard !gap.isEmpty else { break }

            let offset = max(nextOffset, gap.lowerBound)
            let data = try download(at: offset, until: gap.upperBound, maximum: 1024 * 1024)
            nextOffset = offset + Int64(data.count)
        }
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if let failure {
            throw failure
        }
        do {
            let length: Int
            switch try stored.read(at: offset, into: buffer) {
            case let .hit(count):
                length = count
            case let .gap(gap):
                // Keep probing granular so a header read leaves room for distant index and packet reads.
                let bytes = try download(at: offset, until: gap.upperBound, maximum: 32 * 1024)
                length = bytes.copyBytes(to: buffer)
            }
            nextOffset = offset + Int64(length)
            return length
        } catch {
            failure = error
            throw error
        }
    }

    private func download(at offset: Int64, until end: Int64, maximum: Int64) throws -> Data {
        let length = min(maximum, limit - stored.count, end - offset)
        guard length > 0 else { throw URLError(.dataLengthExceedsMaximum) }

        let range = offset ..< (offset + length)
        try cache.reserve(range)
        let data = try reader.prefetchRange(range)
        try stored.append(data, at: offset)
        cache.publish(stored)
        return data
    }
}

/// The producer may have one range outstanding when playback takes over. Reserve
/// it alongside the committed spans so reads in other gaps never fetch it again.
final class HTTPPrefetchCache: @unchecked Sendable {

    private enum Ownership {

        case candidate
        case playback
        case discarded
    }

    let probe = MPVStartTimeProbe()
    let rolling = HTTPRollingCache()
    private let condition = NSCondition()
    private weak var producer: MPVHTTPRangeReader?
    private var file: HTTPRangeFile?
    private var stored: HTTPPreparedData?
    private var transferMeter: MPVHTTPTransferMeter?
    // If the transfer fails, preserve its gap boundaries. A short rolling block
    // before this range must never be mistaken for a full block.
    private var reserved: Range<Int64>?
    private var interruptedProbe = false
    private var completion: Result<Void, Error>?
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var ownership = Ownership.candidate
    private var readers = 0

    var isPreparing: Bool {
        condition.withLock { ownership == .candidate }
    }

    var isAvailable: Bool {
        condition.withLock { canClaim }
    }

    var completedFile: FileHandle? {
        condition.withLock {
            guard let stored, stored.count == stored.byteCount else { return nil }

            return stored.disk
        }
    }

    var initialWindow: Range<Int64>? {
        condition.withLock { stored?.gap(atOrAfter: 0) }
    }

    // Failed downloads leave a reservation that playback cannot read. Do not
    // let a retained handle intercept a fresh URL load in that case.
    private var canClaim: Bool {
        guard ownership != .discarded else { return false }
        guard file != nil else { return interruptedProbe || failure == nil }

        return rangeFailure == nil
    }

    private var rangeFailure: Error? {
        guard reserved != nil, let failure, !(failure is CancellationError),
              (failure as? URLError)?.code != .unsupportedURL
        else { return nil }

        return failure
    }

    private var failure: Error? {
        if case let .failure(error) = completion {
            return error
        }
        return nil
    }

    func install(file: HTTPRangeFile, reader: MPVHTTPRangeReader, stored: HTTPPreparedData) {
        condition.withLock {
            guard ownership != .discarded else { return }

            self.file = file
            producer = reader
            transferMeter = reader.meter
            self.stored = stored
            condition.broadcast()
        }
    }

    func reserve(_ range: Range<Int64>) throws {
        try condition.withLock {
            guard ownership == .candidate else { throw CancellationError() }

            reserved = range
        }
    }

    func publish(_ data: HTTPPreparedData) {
        condition.withLock {
            if ownership != .discarded {
                stored = data
            }
            reserved = nil
            condition.broadcast()
        }
    }

    func receivedBytes() {
        condition.withLock {
            if readers > 0 {
                condition.broadcast()
            }
        }
    }

    // A waiter can leave after selection without interrupting the reader that now owns the transfer.
    func waitForCompletion() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                condition.withLock {
                    if Task.isCancelled || ownership == .discarded {
                        continuation.resume(throwing: CancellationError())
                    } else if let completion {
                        continuation.resume(with: completion)
                    } else {
                        waiters[id] = continuation
                    }
                }
            }
        } onCancel: {
            let waiter = self.condition.withLock { self.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func finish(_ result: Result<Void, Error>) {
        let waiting = condition.withLock {
            completion = result
            producer = nil
            transferMeter = nil
            condition.broadcast()
            defer { waiters.removeAll() }
            return waiters.values
        }
        for waiter in waiting {
            waiter.resume(with: result)
        }
    }

    @discardableResult
    func claim() -> Bool {
        condition.lock()
        let available = canClaim
        guard available, ownership == .candidate else {
            condition.unlock()
            return available
        }

        ownership = .playback
        let reader = producer
        condition.unlock()
        reader?.promote()
        probe.cancel()
        return true
    }

    func discard() -> Bool {
        condition.withLock {
            guard ownership == .candidate else { return false }

            ownership = .discarded
            stored = nil
            condition.broadcast()
            return true
        }
    }

    // Registration and the decision to restart an interrupted length probe must be atomic
    // with closing the previous cursor.
    func attach(_ operation: HTTPPrefetchOperation) -> HTTPPrefetchLease? {
        condition.withLock {
            guard !interruptedProbe || file != nil else { return nil }

            readers += 1
            return HTTPPrefetchLease(operation, file: ownership == .discarded ? nil : file)
        }
    }

    // Only one reader inherits the active transfer's throughput samples. Later opens
    // measure their own traffic independently.
    func takeMeter() -> MPVHTTPTransferMeter? {
        condition.withLock {
            defer { transferMeter = nil }
            return transferMeter
        }
    }

    func detach(_ lease: HTTPPrefetchLease) -> Bool {
        condition.withLock {
            guard !lease.cancelled else { return false }

            lease.cancelled = true
            readers -= 1
            condition.broadcast()
            guard readers == 0, completion == nil else { return false }

            interruptedProbe = file == nil && ownership != .discarded && failure == nil
            return interruptedProbe || reserved != nil
        }
    }

    func waitForFile(_ lease: HTTPPrefetchLease) throws -> HTTPRangeFile {
        condition.lock()
        defer { condition.unlock() }
        while !lease.cancelled, ownership != .discarded {
            if let file {
                return file
            }
            if let failure {
                throw failure
            }
            condition.wait()
        }
        throw CancellationError()
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer, lease: HTTPPrefetchLease) throws -> HTTPPreparedData.Read {
        condition.lock()
        while let reserved, reserved.contains(offset), completion == nil, !lease.cancelled {
            if let length = producer?.bufferedBytes(at: offset, into: buffer) {
                condition.unlock()
                return .hit(length)
            }
            condition.wait()
        }
        let snapshot = stored
        let reservation = reserved
        let failure = rangeFailure
        let cancelled = lease.cancelled
        condition.unlock()
        guard !cancelled, let snapshot else { throw CancellationError() }

        let result = try snapshot.read(at: offset, into: buffer)
        guard case let .gap(gap) = result, let reservation, gap.overlaps(reservation) else { return result }

        if offset < reservation.lowerBound {
            return .gap(gap.lowerBound ..< reservation.lowerBound)
        }
        if reservation.contains(offset) {
            if let failure {
                throw failure
            }
            return .gap(reservation)
        }
        return .gap(reservation.upperBound ..< gap.upperBound)
    }
}

/// An open cursor can be interrupted independently. Only closing the last cursor
/// interrupts a transfer taken over from prefetch.
final class HTTPPrefetchLease: @unchecked Sendable {

    fileprivate let operation: HTTPPrefetchOperation
    fileprivate var cancelled = false // Protected by the cache condition.
    private let file: HTTPRangeFile?

    var cache: HTTPPrefetchCache {
        operation.cache
    }

    deinit { cancel() }

    fileprivate init(_ operation: HTTPPrefetchOperation, file: HTTPRangeFile?) {
        self.operation = operation
        self.file = file
    }

    func open() throws -> any MPVSeekableStream {
        guard let file else { return HTTPPendingReader(lease: self) }

        return try operation.open(file: file, lease: self)
    }

    func cancel() {
        if cache.detach(self) {
            operation.task.cancel()
        }
    }
}

/// A load may beat the first response. Keep the native open callback nonblocking
/// and resolve the fixed file length once mpv has installed its cancel callback.
private final class HTTPPendingReader: MPVDeferredStream, MPVPlaybackAwareStream, @unchecked Sendable {

    private let lease: HTTPPrefetchLease
    private let lock = NSLock()
    private var reader: MPVHTTPRangeReader?
    private var cancelled = false

    var byteCount: Int64 {
        lock.withLock { reader?.byteCount ?? -1 }
    }

    init(lease: HTTPPrefetchLease) {
        self.lease = lease
    }

    func prepare() throws {
        let file = try lease.cache.waitForFile(lease)
        let stream = try lease.operation.open(file: file, lease: lease)
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }

            reader = stream
        }
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let stream = lock.withLock({ reader }) else { throw CancellationError() }

        return try stream.read(at: offset, into: buffer)
    }

    func cancel() {
        lease.cancel()
        let stream = lock.withLock {
            cancelled = true
            return reader
        }
        stream?.cancel()
    }

    func prepareForSeek() {
        lock.withLock { reader }?.prepareForSeek()
    }

    func updatePlayback(_ sample: MPVStreamPlayback) -> MPVHTTPRangeStatus {
        lock.withLock { reader }?.updatePlayback(sample) ?? MPVHTTPAdaptation(lease.operation.concurrency).status
    }
}

final class HTTPPrefetchOperation: Sendable {

    let cache = HTTPPrefetchCache()
    let task: Task<Void, Never>
    let playbackCacheBytes: Int64
    let concurrency: MPVHTTPConcurrency
    private let request: URLRequest

    init(
        request: URLRequest,
        startTime: Duration?,
        maximumBytes: Int64,
        playbackCacheBytes: Int64,
        concurrency: MPVHTTPConcurrency,
        options: [String: String]
    ) {
        self.request = request
        self.playbackCacheBytes = playbackCacheBytes
        self.concurrency = concurrency
        task = Task.detached(priority: .utility) { [cache] in
            do {
                guard maximumBytes > 0 else { throw URLError(.badURL) }

                let (file, first) = try await HTTPRangeFile.probe(request, playbackCacheBytes: playbackCacheBytes)
                guard let first else { throw URLError(.unsupportedURL) }

                try Task.checkCancellation()
                let reader = try MPVHTTPRangeReader(
                    file: file,
                    maximumBytes: maximumBytes,
                    concurrency: .sequential,
                    mode: .prefetch(cache)
                )
                try await withTaskCancellationHandler {
                    // Range reads and the native seek can block. Keep both off the cooperative pool.
                    try await withCheckedThrowingContinuation { continuation in
                        DispatchQueue.global(qos: .utility).async {
                            continuation.resume(with: Result {
                                let writer = try HTTPPrefetchWriter(
                                    cache: cache,
                                    reader: reader,
                                    file: file,
                                    firstByte: first,
                                    maximumBytes: maximumBytes
                                )
                                try writer.prepare(
                                    filename: request.url?.lastPathComponent ?? "media",
                                    startTime: startTime ?? .zero,
                                    options: options
                                )
                            })
                        }
                    }
                } onCancel: {
                    reader.cancel()
                    cache.probe.cancel()
                }
                cache.finish(.success(()))
            } catch {
                if Task.isCancelled {
                    cache.finish(.failure(CancellationError()))
                } else if error is CancellationError, !cache.isPreparing {
                    cache.finish(.success(()))
                } else {
                    cache.finish(.failure(error))
                }
            }
        }
    }

    deinit { task.cancel() }

    // If the last cursor stopped before the first byte existed, replay needs a new length probe.
    func restartProbe() -> HTTPPrefetchOperation {
        let operation = HTTPPrefetchOperation(
            request: request,
            startTime: nil,
            maximumBytes: 1,
            playbackCacheBytes: playbackCacheBytes,
            concurrency: concurrency,
            options: [:]
        )
        operation.cache.claim()
        return operation
    }

    fileprivate func open(file: HTTPRangeFile, lease: HTTPPrefetchLease) throws -> MPVHTTPRangeReader {
        try MPVHTTPRangeReader(file: file, maximumBytes: playbackCacheBytes, concurrency: concurrency, mode: .playback(lease))
    }
}
