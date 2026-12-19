import Darwin
import Foundation
import MPVCore
import Synchronization

public extension MPVMediaSource {

    /// Opens a finite HTTP GET with a private rolling disk cache of at least 64 KiB per reader.
    ///
    /// Each reader requests one block at a time by default. `maximumConcurrentRequests`
    /// is clamped to 1...8, with up to 1 MiB of memory per range. Ranges require a strong
    /// ETag. Transient failures reduce concurrency to one. A server that ignores ranges
    /// streams sequentially. Seeking outside the cache may restart that download.
    /// Redirects are resolved before opening the reader. Cross-origin redirects drop custom headers.
    static func cachedHTTP(_ request: URLRequest, maximumBytes: Int64, maximumConcurrentRequests: Int = 1) async throws -> Self {
        guard let url = request.url, HTTPRangeFile.isHTTP(url),
              request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              maximumBytes >= 65536
        else { throw URLError(.badURL) }

        let file = try await HTTPRangeFile.probe(request)
        let limit = min(max(1, maximumConcurrentRequests), HTTPRangeFile.maximumRequests)
        return Self(filename: url.lastPathComponent) {
            try MPVHTTPRangeReader(file: file, maximumBytes: maximumBytes, limit: limit)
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

private struct HTTPRangeFile: Sendable {

    static let maximumRequests = 8
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpMaximumConnectionsPerHost = maximumRequests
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

    static func probe(_ original: URLRequest) async throws -> Self {
        var request = original
        for _ in 0 ... 5 {
            try Task.checkCancellation()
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

                if origin.scheme?.lowercased() != target.scheme?.lowercased() ||
                    origin.host?.lowercased() != target.host?.lowercased() || origin.port != target.port
                {
                    // Do not forward application-specific tokens, cookies, or authorization to a CDN.
                    for (name, _) in request.allHTTPHeaderFields ?? [:] {
                        request.setValue(nil, forHTTPHeaderField: name)
                    }
                }
                request.url = target
                continue
            }

            let tag = strongTag(http)
            if http.statusCode == 200 {
                let file = Self(request: request, tag: tag, count: http.expectedContentLength, supportsRanges: false)
                guard file.matches(http, range: nil) else { throw URLError(.badServerResponse) }

                return file
            }

            guard let tag, let range = http.value(forHTTPHeaderField: "Content-Range"),
                  let count = Int64(range.dropFirst("bytes 0-0/".count)), count > 0
            else { throw URLError(.badServerResponse) }

            let file = Self(request: request, tag: tag, count: count, supportsRanges: true)
            guard file.matches(http, range: 0 ..< 1) else { throw URLError(.badServerResponse) }

            var iterator = bytes.makeAsyncIterator()
            guard try await iterator.next() != nil, try await iterator.next() == nil else { throw URLError(.badServerResponse) }

            return file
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

/// A range yields one validated block. A full response yields successive blocks with
/// backpressure so a server ignoring Range cannot fill memory with the entire file.
private final class HTTPRangeTransfer: DirectHTTPRequests, URLSessionDataDelegate, @unchecked Sendable {

    enum Failure: Error {

        case transient
        case rangesIgnored
    }

    // Only the native read thread advances the cursor.
    private(set) var offset: Int64

    private let range: Range<Int64>?
    private let file: HTTPRangeFile
    private let blockSize: Int64
    private let task: URLSessionDataTask
    private let condition = NSCondition()
    private var bytes = Data()
    private var received: Int64 = 0
    private var suspended = false
    private var completed = false
    private var error: Error?

    private var expected: Int64 {
        range.map { Int64($0.count) } ?? file.count
    }

    init(file: HTTPRangeFile, blockSize: Int64, start: Int64?) {
        self.file = file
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
        task.resume()
    }

    func cancel() {
        finish(CancellationError())
        task.cancel()
    }

    func nextBlock() throws -> Data {
        let end = range?.upperBound ?? file.count
        let length = Int(min(blockSize, end - offset))
        let last = end - offset <= blockSize
        condition.lock()
        defer { condition.unlock() }
        // Wait for EOF on the last block so truncated responses never validate.
        while !completed && (last || bytes.count < length) {
            condition.wait()
        }
        if let error {
            throw error
        }
        guard length > 0, bytes.count >= length else { throw URLError(.badServerResponse) }

        let block = bytes.prefix(length)
        // Keep only the excess from the last callback, releasing consumed storage.
        bytes = Data(bytes.dropFirst(length))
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
        } else if [429, 500, 502, 503, 504].contains(http.statusCode), http.value(forHTTPHeaderField: "Retry-After") == nil {
            finish(Failure.transient)
        } else {
            finish(URLError(.badServerResponse))
        }
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.lock()
        defer { condition.unlock() }
        guard !completed else { return }
        guard data.count <= expected - received else {
            completed = true
            error = URLError(.dataLengthExceedsMaximum)
            condition.broadcast()
            dataTask.cancel()
            return
        }

        received += Int64(data.count)
        bytes.append(data)
        if range == nil, bytes.count >= blockSize {
            if !suspended, received < expected {
                suspended = true
                dataTask.suspend()
            }
            condition.signal()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error)
    }

    private func finish(_ error: Error?) {
        condition.lock()
        defer { condition.unlock() }
        guard !completed else { return }

        self.error = error ?? (received == expected ? nil : URLError(.badServerResponse))
        completed = true
        condition.broadcast()
    }
}

/// Only the native cursor touches the disk or moves the request window.
/// Cancellation can interrupt every transfer, including one blocking the cursor.
final class MPVHTTPRangeReader: MPVSeekableStream, @unchecked Sendable {

    private struct State {

        var requests: [Int64: HTTPRangeTransfer] = [:]
        var cancelled = false
    }

    private let state = Mutex(State())
    private let interruption = DispatchSemaphore(value: 0)
    private let file: HTTPRangeFile
    private let disk: FileHandle
    private let blockSize: Int64
    private let slotCount: Int64
    private var blocks: [Int64: Int64] = [:]
    private var limit: Int
    private var usesRanges: Bool

    var byteCount: Int64 {
        file.count
    }

    deinit { cancel() }

    fileprivate init(file: HTTPRangeFile, maximumBytes: Int64, limit: Int) throws {
        self.file = file
        self.limit = limit
        usesRanges = file.supportsRanges
        blockSize = min(maximumBytes, 1024 * 1024)
        slotCount = maximumBytes / blockSize

        // Unlink immediately so cancellation, normal close and process death
        // all release the cache without leaving media in a shared directory.
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw URLError(.cannotCreateFile) }

        disk = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard Darwin.unlink(path) == 0 else { throw URLError(.cannotRemoveFile) }
    }

    func cancel() {
        discardRequests(cancelled: true)
        interruption.signal()
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard offset >= 0, offset < byteCount, !buffer.isEmpty else { throw URLError(.badURL) }

        if state.withLock({ $0.cancelled }) {
            throw CancellationError()
        }

        let index = offset / blockSize
        let slot = index % slotCount
        let start = index * blockSize
        let position = slot * blockSize
        if blocks[slot] != index {
            let data = try fetch(index)
            if state.withLock({ $0.cancelled }) {
                throw CancellationError()
            }
            blocks[slot] = nil
            try disk.seek(toOffset: UInt64(position))
            try disk.write(contentsOf: data)
            blocks[slot] = index
        }
        let length = min(blockSize, byteCount - start)
        let count = min(buffer.count, Int(length - (offset - start)))
        let copied = pread(disk.fileDescriptor, buffer.baseAddress, count, position + (offset - start))
        guard copied > 0 else { throw URLError(.cannotOpenFile) }

        if usesRanges {
            _ = try schedule(from: index + 1)
        }
        return copied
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
    private func schedule(from first: Int64) throws -> HTTPRangeTransfer? {
        let end = min(first + Int64(limit), (byteCount - 1) / blockSize + 1)
        return try state.withLock { value in
            guard !value.cancelled else { throw CancellationError() }

            for (index, request) in value.requests where index < first || index >= end {
                value.requests[index] = nil
                request.cancel()
            }
            for index in first ..< end where blocks[index % slotCount] != index && value.requests[index] == nil {
                value.requests[index] = HTTPRangeTransfer(file: file, blockSize: blockSize, start: index * blockSize)
            }
            return value.requests[first]
        }
    }

    private func sequentialBlock(at start: Int64) throws -> Data {
        let transfer = try state.withLock { value in
            guard !value.cancelled else { throw CancellationError() }

            if let current = value.requests[0] {
                if current.offset <= start {
                    return current
                }
                current.cancel()
            }

            // A rewind without a validator must not reuse bytes from a previous response.
            if file.tag == nil {
                blocks.removeAll()
            }
            let request = HTTPRangeTransfer(file: file, blockSize: blockSize, start: nil)
            value.requests[0] = request
            return request
        }
        while transfer.offset < start {
            _ = try transfer.nextBlock()
        }
        return try transfer.nextBlock()
    }

    private func fetch(_ index: Int64) throws -> Data {
        var retries = 0
        while true {
            do {
                if !usesRanges {
                    return try sequentialBlock(at: index * blockSize)
                }

                guard let request = try schedule(from: index) else { throw URLError(.badServerResponse) }

                return try request.nextBlock()
            } catch HTTPRangeTransfer.Failure.rangesIgnored {
                discardRequests()
                usesRanges = false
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

            // Retry the requested block alone and keep this reader serial after backpressure.
            limit = 1
            let delay = DispatchTimeInterval.milliseconds(250 << retries)
            guard interruption.wait(timeout: .now() + delay) == .timedOut else { throw CancellationError() }

            retries += 1
        }
    }
}
