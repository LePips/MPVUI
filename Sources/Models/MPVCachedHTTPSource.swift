import Darwin
import Foundation
import MPVCore
import Network
import Synchronization

public extension MPVMediaSource {

    /// Opens a finite HTTP GET with a private rolling disk cache of at least 64 KiB per reader.
    /// Reopening this source can reuse validated ranges from one closed reader.
    ///
    /// Each reader requests one block at a time by default. `maximumConcurrentRequests`
    /// is clamped to 1...8, with up to 1 MiB of memory per range. Ranges require a strong
    /// ETag. Transient failures reduce concurrency to one. A server that ignores ranges
    /// streams sequentially. Seeking outside the cache may restart that download.
    /// Redirects are resolved before opening the reader. Cross-origin redirects drop custom headers.
    static func cachedHTTP(_ request: URLRequest, maximumBytes: Int64, maximumConcurrentRequests: Int = 1) async throws -> Self {
        try await cachedHTTP(request, maximumBytes: maximumBytes, concurrency: .fixed(maximumConcurrentRequests))
    }

    /// Opens a finite HTTP GET with an independent rolling disk cache and request policy per reader.
    /// The source retains at most one closed reader's validated range cache for replay.
    /// Adaptive requests use playback feedback from the primary stream. Use ordinary URLs for live media, HLS and DASH.
    /// The disk limit must be at least 64 KiB. Partial responses require a stable, strong ETag.
    static func cachedHTTP(_ request: URLRequest, maximumBytes: Int64, concurrency: MPVHTTPConcurrency) async throws -> Self {
        let (file, _) = try await HTTPRangeFile.probe(request, playbackCacheBytes: maximumBytes)
        let rolling = file.supportsRanges ? HTTPRollingCache() : nil
        var source = Self(filename: request.url?.lastPathComponent ?? "media") {
            try MPVHTTPRangeReader(file: file, maximumBytes: maximumBytes, concurrency: concurrency, mode: .direct(rolling))
        }
        if case .adaptive = concurrency {
            source.streamPolicy = .network
        }
        return source
    }
}

/// One pinned source can hand an idle disk file to its next reader. Active readers
/// always own separate files and never share mutable slots or cursor positions.
final class HTTPRollingCache: Sendable {

    fileprivate struct Snapshot: Sendable {

        let disk: FileHandle
        let blocks: [Int64: Int64]
    }

    private struct State {

        var snapshot: Snapshot?
        var invalidated = false
    }

    private let state = Mutex(State())

    fileprivate func take() -> Snapshot? {
        state.withLock { value in
            defer { value.snapshot = nil }
            return value.snapshot
        }
    }

    fileprivate func keep(disk: FileHandle, blocks: [Int64: Int64]) {
        guard !blocks.isEmpty else { return }

        state.withLock {
            guard !$0.invalidated else { return }

            $0.snapshot = Snapshot(disk: disk, blocks: blocks)
        }
    }

    // A rejected representation retires the handoff for this source, including
    // readers that were already open and may close after the failure.
    fileprivate func invalidate() {
        state.withLock {
            $0.invalidated = true
            $0.snapshot = nil
        }
    }
}

/// Resolve redirects explicitly during the probe. An ETag only identifies bytes at the pinned URL.
private class DirectHTTPRequests: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct HTTPRangeFile: Sendable {

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpMaximumConnectionsPerHost = MPVHTTPConcurrency.maximumRequests
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    let request: URLRequest
    let tag: String?
    let count: Int64
    let supportsRanges: Bool

    static func isHTTP(_ url: URL) -> Bool {
        ["https", "http"].contains(url.scheme?.lowercased()) && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    static func sameOrigin(_ origin: URL, _ target: URL) -> Bool {
        guard let scheme = origin.scheme?.lowercased(), scheme == target.scheme?.lowercased(),
              origin.host?.lowercased() == target.host?.lowercased()
        else { return false }

        let defaultPort = scheme == "https" ? 443 : 80
        return (origin.port ?? defaultPort) == (target.port ?? defaultPort)
    }

    static func probe(_ original: URLRequest, playbackCacheBytes: Int64) async throws -> (file: Self, firstByte: UInt8?) {
        guard let url = original.url, isHTTP(url), original.httpMethod == "GET",
              original.httpBody == nil, original.httpBodyStream == nil, playbackCacheBytes >= 65536
        else { throw URLError(.badURL) }

        var request = original
        var redirects = 0
        var retries = 0
        while redirects <= 5 {
            try Task.checkCancellation()
            guard let url = request.url, !["m3u", "m3u8", "mpd", "ism", "isml"].contains(url.pathExtension.lowercased()) else {
                throw URLError(.unsupportedURL)
            }

            var probe = request
            probe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let (bytes, response) = try await session.bytes(for: probe, delegate: DirectHTTPRequests())
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }

            if [301, 302, 303, 307, 308].contains(http.statusCode) {
                guard let origin = request.url,
                      let location = http.value(forHTTPHeaderField: "Location"),
                      let target = URL(string: location, relativeTo: origin)?.absoluteURL,
                      isHTTP(target), origin.scheme?.lowercased() != "https" || target.scheme?.lowercased() == "https"
                else { throw URLError(.redirectToNonExistentLocation) }

                if !sameOrigin(origin, target) {
                    // Do not forward application-specific tokens, cookies, or authorization to a CDN.
                    for (name, _) in request.allHTTPHeaderFields ?? [:] {
                        request.setValue(nil, forHTTPHeaderField: name)
                    }
                }
                request.url = target
                redirects += 1
                continue
            }

            if HTTPRetryAfter.transient.contains(http.statusCode) {
                guard retries < 2, let delay = HTTPRetryAfter.delay(http.value(forHTTPHeaderField: "Retry-After")) else {
                    throw URLError(.badServerResponse)
                }

                bytes.task.cancel()
                try await Task.sleep(for: .seconds(max(delay, retries == 0 ? 0.25 : 0.5)))
                retries += 1
                continue
            }

            let type = http.mimeType?.lowercased() ?? ""
            guard !type.contains("mpegurl"), !type.contains("dash+xml"), !type.contains("sstr+xml"),
                  http.value(forHTTPHeaderField: "icy-metaint") == nil else { throw URLError(.unsupportedURL) }

            let tag = strongTag(http)
            if http.statusCode == 200 {
                let file = Self(request: request, tag: tag, count: http.expectedContentLength, supportsRanges: false)
                guard file.matches(http, range: nil) else { throw URLError(.badServerResponse) }

                return (file, nil)
            }

            guard let tag, let range = http.value(forHTTPHeaderField: "Content-Range"),
                  let count = Int64(range.dropFirst("bytes 0-0/".count)), count > 0
            else { throw URLError(.badServerResponse) }

            let file = Self(request: request, tag: tag, count: count, supportsRanges: true)
            guard file.matches(http, range: 0 ..< 1) else { throw URLError(.badServerResponse) }

            let task = bytes.task
            return try await withTaskCancellationHandler {
                var iterator = bytes.makeAsyncIterator()
                guard let first = try await iterator.next(), try await iterator.next() == nil else { throw URLError(.badServerResponse) }

                return (file, first)
            } onCancel: {
                task.cancel()
            }
        }
        throw URLError(.httpTooManyRedirects)
    }

    private static func strongTag(_ response: HTTPURLResponse) -> String? {
        guard let tag = response.value(forHTTPHeaderField: "ETag"),
              tag.count >= 2, tag.first == "\"", tag.last == "\"",
              tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 0x21 || (0x23 ... 0x7E).contains($0) || $0 >= 0x80 })
        else { return nil }

        return tag
    }

    func matches(_ response: HTTPURLResponse, range: Range<Int64>?) -> Bool {
        guard (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity" else { return false }

        if let tag, response.value(forHTTPHeaderField: "ETag")?.utf8.elementsEqual(tag.utf8) != true {
            return false
        }
        guard let range else {
            return response.statusCode == 200 && count > 0 && response.expectedContentLength == count &&
                response.value(forHTTPHeaderField: "Content-Range") == nil
        }

        return response.statusCode == 206 &&
            response.value(forHTTPHeaderField: "Content-Range") == "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(count)" &&
            (response.expectedContentLength == -1 || response.expectedContentLength == range.count)
    }
}

/// Fail closed on invalid or very long server delays instead of retrying early or stalling the cursor indefinitely.
enum HTTPRetryAfter {

    static let transient: Set<Int> = [429, 500, 502, 503, 504]

    static func delay(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let header else { return 0 }

        let seconds: TimeInterval
        if !header.isEmpty, header.utf8.allSatisfy({ (48 ... 57).contains($0) }), let value = UInt(header) {
            seconds = Double(value)
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            guard let date = formatter.date(from: header) else { return nil }

            seconds = max(0, date.timeIntervalSince(now))
        }
        return seconds <= 60 ? seconds : nil
    }
}

/// A range yields one validated block. A full response yields successive blocks with
/// backpressure so a server ignoring Range cannot fill memory with the entire file.
private final class HTTPRangeTransfer: DirectHTTPRequests, URLSessionDataDelegate, @unchecked Sendable {

    enum Failure: Error {

        case transient
        case rangesIgnored
    }

    private static let fastBytesPerSecond = 2_097_152.0

    // Only the native read thread advances the cursor.
    private(set) var offset: Int64

    let range: Range<Int64>?
    private let started = ContinuousClock.now
    private let file: HTTPRangeFile
    private let meter: MPVHTTPTransferMeter
    private let rolling: HTTPRollingCache?
    private weak var reader: MPVHTTPRangeReader?
    private let blockSize: Int64
    private let task: URLSessionDataTask
    private let condition = NSCondition()
    private var bytes = Data()
    private var received: Int64 = 0
    private var waitingForBytes = Int.max
    private var streaming = false
    private var suspended = false
    private var elapsed: Duration?
    private var error: Error?

    var hasValidatedBlock: Bool {
        condition.withLock { completed && error == nil && !bytes.isEmpty }
    }

    var hasBufferedData: Bool {
        condition.withLock { error == nil && !bytes.isEmpty }
    }

    // A speculative response may sit unread while the demuxer has enough data.
    // Only network time counts toward the 2 MiB/s coalescing threshold.
    var supportsCoalescing: Bool {
        condition.withLock {
            guard let elapsed, error == nil else { return false }

            return Double(received) > elapsed.seconds * Self.fastBytesPerSecond
        }
    }

    private var completed: Bool {
        elapsed != nil
    }

    private var expected: Int64 {
        range.map { Int64($0.count) } ?? file.count
    }

    init(file: HTTPRangeFile, blockSize: Int64, start: Int64?, reader: MPVHTTPRangeReader, promoted: Bool = false) {
        self.file = file
        self.reader = reader
        meter = reader.meter
        rolling = reader.mode.rolling
        self.blockSize = blockSize
        offset = start ?? 0
        range = start.map { $0 ..< ($0 + min(blockSize, file.count - $0)) }
        var request = file.request
        request.setValue(range.map { "bytes=\($0.lowerBound)-\($0.upperBound - 1)" }, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let tag = file.tag {
            request.setValue(tag, forHTTPHeaderField: "If-Match")
        }
        task = HTTPRangeFile.session.dataTask(with: request)
        super.init()
        task.delegate = self
        if case .prefetch = reader.mode, !promoted {
            task.priority = URLSessionTask.lowPriority
        }
        meter.start()
        task.resume()
    }

    func cancel() {
        finish(CancellationError())
        task.cancel()
    }

    func promote() {
        task.priority = URLSessionTask.defaultPriority
    }

    // The response headers and validator have already matched. Keep the final byte
    // until EOF and let the producer alone commit the complete range to disk.
    func bufferedBytes(at position: Int64, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        condition.withLock {
            guard let range, !completed, range.contains(position) else { return nil }

            let start = Int(position - range.lowerBound)
            let end = min(bytes.count, range.count - 1)
            guard start < end else { return nil }

            return bytes.copyBytes(to: buffer, from: start ..< min(end, start + buffer.count))
        }
    }

    // A playback read can consume complete 32 KiB chunks as they arrive.
    // Keep the response intact for validation, the final read and disk reuse.
    func readPrefix(at position: Int64, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        let chunk = 32 * 1024
        guard let range, range.contains(position) else { return nil }

        let start = Int(position - range.lowerBound)
        condition.lock()
        defer { condition.unlock() }
        // Small random probes populate the rolling cache. Once a streaming
        // read starts, serve short requests too (e.g. at a ring-buffer wrap).
        guard streaming || buffer.count >= chunk else { return nil }

        let minimum = min(chunk, buffer.count)
        guard range.count - start > minimum else { return nil }

        while !completed, bytes.count < start + minimum {
            waitingForBytes = start + minimum
            condition.wait()
        }
        waitingForBytes = Int.max
        // A fast first block can satisfy the initial packet cache immediately
        // and survive an index probe. Give it only the remaining time at the
        // coalescing rate, even if the server stops after its initial burst.
        if position == 0, !streaming, !completed {
            let elapsed = started.duration(to: .now).seconds
            let remaining = Double(range.count) / Self.fastBytesPerSecond - elapsed
            if Double(received) > elapsed * Self.fastBytesPerSecond, remaining > 0 {
                _ = condition.wait(until: Date(timeIntervalSinceNow: remaining))
            }
        }
        guard !completed else { return nil }

        let available = min(bytes.count, range.count - 1) - start
        let length = min(available, buffer.count) / minimum * minimum
        streaming = true
        return bytes.copyBytes(to: buffer, from: start ..< start + length)
    }

    func nextBlock(maximumBytes: Int64 = .max) throws -> Data {
        let end = range?.upperBound ?? file.count
        let length = Int(min(maximumBytes, blockSize, end - offset))
        let last = end - offset == length
        condition.lock()
        defer { condition.unlock() }
        // Wait for EOF on the last block so truncated responses never validate.
        while !completed && (last || bytes.count < length) {
            // A sequential fallback may only need a short gap between prepared spans.
            if !last {
                waitingForBytes = length
            }
            condition.wait()
        }
        waitingForBytes = Int.max
        if let error {
            throw error
        }
        guard length > 0, bytes.count >= length else { throw URLError(.badServerResponse) }

        let block: Data
        if bytes.count == length {
            block = bytes
            bytes = Data()
        } else {
            // Keep only the excess from the last callback, releasing consumed storage.
            block = bytes.prefix(length)
            bytes = Data(bytes.dropFirst(length))
        }
        offset += Int64(length)
        if suspended && bytes.count < blockSize {
            suspended = false
            task.resume()
        }
        return block
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            finish(URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }

        if file.matches(http, range: range) {
            completionHandler(.allow)
            return
        }
        if range != nil, file.matches(http, range: nil) {
            finish(Failure.rangesIgnored)
        } else if HTTPRetryAfter.transient.contains(http.statusCode) {
            let delay = HTTPRetryAfter.delay(http.value(forHTTPHeaderField: "Retry-After"))
            reader?.backOff(self, until: delay.map { .now() + max(0.25, $0) } ?? .distantFuture)
            finish(Failure.transient)
        } else {
            finish(URLError(.badServerResponse))
        }
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        defer {
            if case let .prefetch(cache) = reader?.mode {
                cache.receivedBytes()
            }
        }
        condition.lock()
        defer { condition.unlock() }
        guard !completed else { return }
        guard data.count <= expected - received else {
            rolling?.invalidate()
            meter.finish()
            elapsed = .now - started
            error = URLError(.dataLengthExceedsMaximum)
            condition.broadcast()
            dataTask.cancel()
            return
        }

        if let range, received == 0, data.count < range.count {
            bytes.reserveCapacity(range.count)
        }
        received += Int64(data.count)
        meter.receive(data.count)
        bytes.append(data)
        if bytes.count >= waitingForBytes {
            waitingForBytes = Int.max
            condition.signal()
        }
        if range == nil, bytes.count >= blockSize, !suspended, received < expected {
            suspended = true
            dataTask.suspend()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error)
    }

    private func finish(_ error: Error?) {
        condition.lock()
        defer { condition.unlock() }
        guard !completed else { return }

        meter.finish()
        self.error = error ?? (received == expected ? nil : URLError(.badServerResponse))
        if (self.error as? URLError)?.code == .badServerResponse {
            rolling?.invalidate()
        }
        elapsed = .now - started
        condition.broadcast()
    }
}

/// One cursor touches the rolling cache or prepares ranges. Feedback can widen a blocked playback read.
/// Cancellation can interrupt every transfer, including one blocking the cursor.
final class MPVHTTPRangeReader: MPVPlaybackAwareStream, @unchecked Sendable {

    enum Mode {

        case prefetch(HTTPPrefetchCache)
        case playback(HTTPPrefetchLease)
        case direct(HTTPRollingCache?)

        var rolling: HTTPRollingCache? {
            switch self {
            case .prefetch: nil
            case let .playback(lease): lease.cache.rolling
            case let .direct(rolling): rolling
            }
        }
    }

    private enum Fetch {

        case prefix(Int)
        case block(start: Int64, data: Data)
    }

    private struct State {

        var requests: [Int64: HTTPRangeTransfer] = [:]
        // Disk slots hold absolute byte offsets. Only request indices restart at each gap.
        var blocks: [Int64: Int64] = [:]
        var window: Range<Int64>
        var slotShift: Int64?
        var adaptation: MPVHTTPAdaptation
        var demand: Int64?
        var usesRanges: Bool
        var prefetch = true
        var coalesce = false
        var retryAfter = DispatchTime.now()
        var cancelled = false
        var promoted = false

        mutating func select(_ range: Range<Int64>) {
            guard window != range else { return }

            demand = nil
            if usesRanges {
                cancelPrefetch()
            }
            window = range
            slotShift = nil
        }

        mutating func cancelPrefetch(except retained: HTTPRangeTransfer? = nil, keeping keep: (HTTPRangeTransfer) -> Bool = { _ in
            false
        }) {
            for (index, transfer) in requests where index != demand && transfer !== retained {
                if keep(transfer) {
                    continue
                }
                requests[index] = nil
                transfer.cancel()
            }
        }
    }

    let meter: MPVHTTPTransferMeter
    let disk: FileHandle
    fileprivate let mode: Mode
    private let state: Mutex<State>
    private let monitor: NWPathMonitor?
    private let interruption = DispatchSemaphore(value: 0)
    private let file: HTTPRangeFile
    private let blockSize: Int64
    private let slotCount: Int64

    var byteCount: Int64 {
        file.count
    }

    deinit {
        cancel()
        if let rolling = mode.rolling {
            // Sequential responses can yield blocks before EOF validation.
            let blocks = state.withLock { $0.usesRanges ? $0.blocks : [:] }
            rolling.keep(disk: disk, blocks: blocks)
        }
    }

    init(file: HTTPRangeFile, maximumBytes: Int64, concurrency: MPVHTTPConcurrency, mode: Mode) throws {
        self.file = file
        self.mode = mode
        let window: Range<Int64>
        let rolling = mode.rolling?.take()
        switch mode {
        case .prefetch:
            window = 1 ..< min(maximumBytes, file.count)
            meter = MPVHTTPTransferMeter()

        case let .playback(lease):
            window = lease.cache.initialWindow ?? 0 ..< file.count
            meter = lease.cache.takeMeter() ?? MPVHTTPTransferMeter()

        case .direct:
            window = 0 ..< file.count
            meter = MPVHTTPTransferMeter()
        }
        var adaptation = MPVHTTPAdaptation(concurrency)
        if !file.supportsRanges {
            adaptation.reset(.sequentialFallback)
        }
        state = Mutex(State(blocks: rolling?.blocks ?? [:], window: window, adaptation: adaptation, usesRanges: file.supportsRanges))
        if case let .adaptive(_, network) = concurrency, file.supportsRanges, !window.isEmpty {
            monitor = network == nil ? NWPathMonitor() : nil
            // Keep individual requests short enough to adapt on slow paths.
            blockSize = min(maximumBytes, 256 * 1024)
        } else {
            monitor = nil
            // A sequential 200 response needs only a small disk block to
            // start playback. Its block size does not affect request count.
            blockSize = min(maximumBytes, file.supportsRanges ? 1024 * 1024 : 64 * 1024)
        }
        slotCount = maximumBytes / blockSize

        if case let .playback(lease) = mode, window.isEmpty, let prepared = lease.cache.completedFile {
            disk = prepared
            return
        }

        disk = try rolling?.disk ?? Self.cacheFile()

        if case let .adaptive(_, network) = concurrency, file.supportsRanges {
            network?.register(self)
            monitor?.pathUpdateHandler = { [weak self] path in
                let costly = path.isConstrained || path.isExpensive || path.usesInterfaceType(.cellular)
                self?.networkChanged(maximum: path.status == .satisfied && !costly ? MPVHTTPConcurrency.maximumRequests : 1)
            }
            monitor?.start(queue: .global(qos: .utility))
        }
    }

    private static func cacheFile() throws -> FileHandle {
        // Unlink immediately so process death never leaves media in a shared directory.
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw URLError(.cannotCreateFile) }

        let disk = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard Darwin.unlink(path) == 0 else { throw URLError(.cannotRemoveFile) }

        return disk
    }

    func promote() {
        state.withLock { value in
            value.promoted = true
            for request in value.requests.values {
                request.promote()
            }
        }
    }

    func bufferedBytes(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) -> Int? {
        state.withLock { $0.requests[0] }?.bufferedBytes(at: offset, into: buffer)
    }

    func prefetchRange(_ range: Range<Int64>) throws -> Data {
        state.withLock { $0.select(range) }
        guard case let .block(_, data) = try fetch(0, start: range.lowerBound) else { throw URLError(.badServerResponse) }

        return data
    }

    func updatePlayback(_ sample: MPVStreamPlayback) -> MPVHTTPRangeStatus {
        state.withLock { value in
            guard !value.cancelled, value.usesRanges else { return value.adaptation.status }

            let oldLimit = value.adaptation.status.requestLimit
            value.adaptation.update(sample, reading: meter.snapshot(), byteCount: file.count)
            if sample.isIdle, value.prefetch {
                // Stop unused work without throwing away body bytes that would
                // have to be fetched again as soon as the demuxer wakes up.
                value.cancelPrefetch(keeping: \.hasBufferedData)
            }
            value.prefetch = !sample.isIdle && (!value.adaptation.adaptive || sample.isActive)
            let limit = value.adaptation.status.requestLimit
            if limit > oldLimit, let first = value.demand, value.requests[first] != nil, value.retryAfter <= .now() {
                fill(&value, from: first, limit: limit)
            }
            return value.adaptation.status
        }
    }

    func networkChanged(maximum: Int, initial: Bool = false) {
        state.withLock { value in
            guard !value.cancelled, value.usesRanges else { return }

            value.adaptation.reset(initial ? .initial : .networkChanged, networkLimit: maximum)
            value.coalesce = false
            value.cancelPrefetch(keeping: \.hasValidatedBlock)
        }
    }

    func prepareForSeek() {
        state.withLock { value in
            guard value.usesRanges else { return }

            value.adaptation.resetSamples()
            value.coalesce = false
            value.prefetch = false
            value.cancelPrefetch(keeping: \.hasValidatedBlock)
        }
    }

    func cancel() {
        monitor?.cancel()
        discardRequests(cancelled: true)
        interruption.signal()
        if case let .playback(lease) = mode {
            lease.cancel()
        }
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard offset >= 0, offset < byteCount, !buffer.isEmpty else { throw URLError(.badURL) }

        let window: Range<Int64>
        if case let .playback(lease) = mode {
            switch try lease.cache.read(at: offset, into: buffer, lease: lease) {
            case let .hit(length): return length
            case let .gap(range): window = range
            }
        } else {
            window = 0 ..< byteCount
        }

        let index = (offset - window.lowerBound) / blockSize
        let start = window.lowerBound + index * blockSize
        let (position, serial, shift) = try state.withLock { value in
            guard !value.cancelled else { throw CancellationError() }

            value.select(window)
            if value.slotShift == nil, case .playback = mode {
                value.slotShift = slotShift(for: window, start: start, blocks: value.blocks)
            }
            let shift = value.slotShift ?? 0
            let slot = diskSlot(for: start, shift: shift)
            let position = value.blocks[slot] == start ? slot * blockSize : nil
            return (position, value.adaptation.status.requestLimit == 1, shift)
        }
        let length = min(blockSize, window.upperBound - start)
        let count = min(buffer.count, Int(length - (offset - start)))
        let copied: Int
        if let position {
            copied = pread(disk.fileDescriptor, buffer.baseAddress, count, position + (offset - start))
            guard copied > 0 else { throw URLError(.cannotOpenFile) }
        } else {
            // Prepared sources stream through their own handoff. Fill each
            // remaining gap atomically across jumps between header and index.
            // Parallel requests need a full leading block for uninterrupted playback.
            let cursor: (Int64, UnsafeMutableRawBufferPointer)? = if case .direct = mode, serial {
                (offset, buffer)
            } else {
                nil
            }
            switch try fetch(index, start: start, cursor: cursor) {
            case let .prefix(size):
                return size
            case let .block(responseStart, data):
                try store(data, at: responseStart, shift: shift)
                let source = data.startIndex + Int(offset - responseStart)
                copied = data.copyBytes(to: buffer, from: source ..< source + count)
            }
        }

        _ = try schedule(from: index + 1, demand: false)
        return copied
    }

    /// A speculative response can arrive well before the cursor reaches it. Stop issuing work immediately.
    fileprivate func backOff(_ request: HTTPRangeTransfer, until deadline: DispatchTime) {
        state.withLock { value in
            guard value.requests.values.contains(where: { $0 === request }) else { return }

            value.retryAfter = max(value.retryAfter, deadline)
            value.adaptation.reset(.backpressure)
            value.coalesce = false
            value.cancelPrefetch(except: request)
        }
    }

    private func diskSlot(for start: Int64, shift: Int64) -> Int64 {
        (start / blockSize + shift) % slotCount
    }

    // Prepared spans can split one block into several gaps. Place a new gap in
    // a free slot and recover its alignment from any surviving block on replay.
    private func slotShift(for window: Range<Int64>, start: Int64, blocks: [Int64: Int64]) -> Int64 {
        guard slotCount > 1, !blocks.isEmpty else { return 0 }

        if let (slot, block) = blocks.first(where: { window.contains($0.value) }) {
            return (slot + slotCount - diskSlot(for: block, shift: 0)) % slotCount
        }
        guard blocks.count < slotCount else { return 0 }

        var shift: Int64 = 0
        while blocks[diskSlot(for: start, shift: shift)] != nil {
            shift += 1
        }
        return shift
    }

    // A coalesced range fits in the ring. Split its write only at the wrap point,
    // keeping all affected slots invalid until the entire response is on disk.
    private func store(_ data: Data, at start: Int64, shift: Int64) throws {
        let offsets = stride(from: Int64.zero, to: Int64(data.count), by: Int(blockSize))
        try state.withLock { value in
            guard !value.cancelled else { throw CancellationError() }

            for offset in offsets {
                value.blocks[diskSlot(for: start + offset, shift: shift)] = nil
            }
        }
        let slot = diskSlot(for: start, shift: shift)
        let available = Int((slotCount - slot) * blockSize)
        try disk.seek(toOffset: UInt64(slot * blockSize))
        if data.count <= available {
            try disk.write(contentsOf: data)
        } else {
            try disk.write(contentsOf: data.prefix(available))
            try disk.seek(toOffset: 0)
            try disk.write(contentsOf: data.dropFirst(available))
        }
        state.withLock { value in
            for offset in offsets {
                let block = start + offset
                value.blocks[diskSlot(for: block, shift: shift)] = block
            }
        }
    }

    private func discardRequests(cancelled: Bool = false) {
        let pending = state.withLock { value in
            if cancelled {
                value.cancelled = true
            }
            defer { value.requests.removeAll() }
            return value.requests.values
        }
        for request in pending {
            request.cancel()
        }
    }

    /// Completed prefetches occupy their place until consumed. A fast later response
    /// cannot evict the current disk block or allow unbounded speculative downloads.
    private func schedule(from first: Int64, demand: Bool) throws -> HTTPRangeTransfer? {
        try state.withLock { value in
            guard !value.cancelled else { throw CancellationError() }
            guard value.usesRanges else { return nil }

            value.demand = demand ? first : nil
            // An index read can land inside an outstanding coalesced range.
            // Let the same transfer finish and validate all its blocks together.
            if demand, value.requests[first] == nil {
                let start = value.window.lowerBound + first * blockSize
                if let (index, request) = value.requests.first(where: {
                    $0.key < first && $0.value.range?.contains(start) == true
                }) {
                    value.requests[index] = nil
                    value.requests[first] = request
                }
            }
            if value.retryAfter > .now() {
                if demand, value.requests[first] == nil {
                    throw HTTPRangeTransfer.Failure.transient
                }
                return value.requests[first]
            }
            var limit = value.prefetch ? value.adaptation.status.requestLimit : (demand ? 1 : 0)
            if !demand, value.adaptation.adaptive {
                limit = min(limit, Int(slotCount))
            }
            for (index, request) in value.requests where index < first || index >= first + Int64(MPVHTTPConcurrency.maximumRequests) {
                // A seek can visit the trailer before returning to an earlier buffered block.
                if !value.prefetch, request.hasValidatedBlock {
                    continue
                }
                value.requests[index] = nil
                request.cancel()
            }
            fill(&value, from: first, limit: limit)
            return value.requests[first]
        }
    }

    private func fill(_ value: inout State, from first: Int64, limit: Int) {
        let window = value.window
        guard !window.isEmpty else { return }

        let blockCount = (window.upperBound - window.lowerBound - 1) / blockSize + 1
        let end = min(first + Int64(limit), blockCount)
        let shift = value.slotShift ?? 0
        for index in first ..< end where value.requests[index] == nil {
            let start = window.lowerBound + index * blockSize
            guard value.blocks[diskSlot(for: start, shift: shift)] != start else { continue }

            if value.requests.values.contains(where: { $0.range?.contains(start) == true }) {
                continue
            }
            // Drain already downloaded blocks on a downshift before asking for replacements.
            if value.requests.count >= limit {
                guard index == value.demand, let last = value.requests.keys.max() else { break }

                value.requests.removeValue(forKey: last)?.cancel()
            }
            var count: Int64 = 1
            if value.coalesce, limit == 1, value.demand == nil, value.requests.isEmpty {
                while count < min(4, slotCount, blockCount - index) {
                    let next = start + count * blockSize
                    if value.blocks[diskSlot(for: next, shift: shift)] == next {
                        break
                    }

                    count += 1
                }
            }
            let length = min(blockSize * count, window.upperBound - start)
            value.requests[index] = HTTPRangeTransfer(
                file: file,
                blockSize: length,
                start: start,
                reader: self,
                promoted: value.promoted
            )
        }
    }

    private func sequentialBlock(at start: Int64) throws -> Data {
        let transfer = try state.withLock { value in
            guard !value.cancelled else { throw CancellationError() }
            guard value.retryAfter <= .now() else { throw HTTPRangeTransfer.Failure.transient }

            if let current = value.requests[0] {
                if current.offset <= start {
                    return current
                }
                current.cancel()
            }

            // A rewind without a validator must not reuse bytes from a previous response.
            if file.tag == nil {
                value.blocks.removeAll()
            }
            let request = HTTPRangeTransfer(file: file, blockSize: blockSize, start: nil, reader: self)
            value.requests[0] = request
            return request
        }
        while transfer.offset < start {
            _ = try transfer.nextBlock(maximumBytes: start - transfer.offset)
        }
        // If range support disappears, keep the validated sequential response across cached spans.
        let available = state.withLock { $0.window.upperBound - start }
        return try transfer.nextBlock(maximumBytes: available)
    }

    private func fetch(
        _ index: Int64,
        start: Int64,
        cursor: (offset: Int64, buffer: UnsafeMutableRawBufferPointer)? = nil
    ) throws -> Fetch {
        var retries = 0
        while true {
            do {
                if !state.withLock({ $0.usesRanges }) {
                    return try .block(start: start, data: sequentialBlock(at: start))
                }

                guard let request = try schedule(from: index, demand: true) else { throw URLError(.badServerResponse) }

                // A coalesced response spans multiple cache slots. Consume it
                // atomically so advancing to the next slot cannot cancel it.
                if let cursor, let range = request.range, range.count <= blockSize,
                   let count = request.readPrefix(at: cursor.offset, into: cursor.buffer)
                {
                    return .prefix(count)
                }
                let data = try request.nextBlock()
                state.withLock { value in
                    // Retire the consumed request directly rather than cancelling it
                    // while enumerating the window on the next scheduling pass.
                    value.requests[index] = nil
                    value.demand = nil
                    // On a fast serial path amortize request overhead up to 1 MiB.
                    value.coalesce = value.adaptation.adaptive && request.supportsCoalescing
                }
                return .block(start: request.range?.lowerBound ?? start, data: data)
            } catch HTTPRangeTransfer.Failure.rangesIgnored {
                // A speculative request must never restart as an unbounded full download.
                if case .prefetch = mode {
                    throw URLError(.unsupportedURL)
                }

                discardRequests()
                state.withLock {
                    $0.usesRanges = false
                    $0.adaptation.reset(.sequentialFallback)
                }
                monitor?.cancel()
                continue
            } catch {
                discardRequests()
                if state.withLock({ $0.cancelled }) {
                    throw CancellationError()
                }
                if let error = error as? URLError {
                    guard retries < 2, [.networkConnectionLost, .timedOut, .cannotConnectToHost].contains(error.code) else { throw error }
                } else if case HTTPRangeTransfer.Failure.transient = error {
                    guard retries < 2 else { throw URLError(.badServerResponse) }
                } else {
                    throw error
                }
            }

            // Fixed windows stay serial. Adaptive readers must establish fresh evidence after a cooldown.
            let retryAfter = state.withLock {
                $0.adaptation.reset(.backpressure)
                return $0.retryAfter
            }
            guard retryAfter != .distantFuture else { throw URLError(.badServerResponse) }

            let deadline = max(retryAfter, .now() + .milliseconds(250 << retries))
            guard interruption.wait(timeout: deadline) == .timedOut else { throw CancellationError() }

            retries += 1
        }
    }
}
