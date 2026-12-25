import Foundation
@testable import MPVUI
import Network
import Security
import Testing

func loopbackTLSIdentity(_ filename: String = "tls-loopback.p12") throws -> sec_identity_t {
    let data = try Data(contentsOf: TestPaths.testMedia(filename))
    var options: [String: Any] = [kSecImportExportPassphrase as String: "loopback-only"]
    #if os(macOS)
    options[kSecImportToMemoryOnly as String] = true
    #endif
    var imported: CFArray?
    let status = SecPKCS12Import(data as CFData, options as CFDictionary, &imported)
    try #require(status == errSecSuccess)
    let items = try #require(imported as? [[String: Any]])
    let item = try #require(items.first?[kSecImportItemIdentity as String])
    try #require(CFGetTypeID(item as CFTypeRef) == SecIdentityGetTypeID())
    return try #require(sec_identity_create(item as! SecIdentity))
}

/// Serves the exact fixture bytes on loopback for incoming playback tests.
final class LoopbackMediaServer: @unchecked Sendable {

    struct ResponseCutoff {

        let offset: Int
        let resume: Bool
    }

    struct ResourceVersion {

        let afterRequests: Set<String>
        let bytes: Data?
    }

    enum Bandwidth {

        case perRequest(Int)
        case shared(Int)
    }

    struct Traffic {

        var bodyBytes = 0
        var peakRequests = 0
        var activeRequests = 0
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "MPVUI.test.http")
    private let requestedNames = NSLock()
    private let scheme: String
    private let authorization: String?
    private let redirects: [String: String]
    private let cutoffs: [String: ResponseCutoff]
    private let unavailableAttempts: [String: Set<Int>]
    private var attempts: [String: Int] = [:]
    private let versions: [String: [ResourceVersion]]
    private let rawStream: Data?
    private let gopherSelector: String?
    private let socketPath: String?
    private var resources: [String: Data]
    private var entityTag: String?
    private var ignoresRanges = false
    private let recordHeaders: Bool
    private var requestHeaders: [String: [String]] = [:]
    private var heldFilename: String?
    private var heldOffset: Int?
    private var heldPrefix = 0
    private var heldResponses: [ObjectIdentifier: Data] = [:]
    private var requests: Set<String> = []
    private var rangedRequests: [String: Set<Int>] = [:]
    private var requestPragmas: [String: Set<String>] = [:]
    private var failureResponses: Set<Int> = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var receivedConnection = false
    private var bandwidth: Bandwidth?
    private var pending: [ObjectIdentifier: Data] = [:]
    private var timer: DispatchSourceTimer?
    private var sent = Traffic()
    private var failures: [Int: (status: Int, retryAfter: String?)] = [:]
    private var invalidRange = false

    var acceptedConnection: Bool {
        queue.sync { receivedConnection }
    }

    var heldResponseCount: Int {
        queue.sync { heldResponses.count }
    }

    var traffic: Traffic {
        queue.sync { sent }
    }

    init(
        resources: [String: Data] = [:],
        hold: String? = nil,
        entityTag: String? = nil,
        recordHeaders: Bool = false,
        identity: sec_identity_t? = nil,
        authorization: String? = nil,
        redirects: [String: String] = [:],
        cutoffs: [String: ResponseCutoff] = [:],
        unavailableAttempts: [String: Set<Int>] = [:],
        versions: [String: [ResourceVersion]] = [:],
        rawStream: Data? = nil,
        gopherSelector: String? = nil,
        socketPath: String? = nil
    ) throws {
        self.resources = resources
        self.authorization = authorization
        self.redirects = redirects
        self.cutoffs = cutoffs
        self.unavailableAttempts = unavailableAttempts
        self.versions = versions
        self.rawStream = rawStream
        self.gopherSelector = gopherSelector
        self.socketPath = socketPath
        self.entityTag = entityTag
        self.recordHeaders = recordHeaders
        heldFilename = hold
        let parameters: NWParameters
        if let identity {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
            parameters = NWParameters(tls: tls)
            scheme = gopherSelector != nil ? "gophers" : (rawStream == nil ? "https" : "tls")
        } else {
            parameters = .tcp
            scheme = gopherSelector != nil ? "gopher" : (rawStream == nil ? "http" : "tcp")
        }
        parameters.requiredLocalEndpoint = socketPath.map(NWEndpoint.unix(path:))
            ?? .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Applies to outstanding requests too. A shared budget models a bottleneck across streams.
    func setBandwidth(_ limit: Bandwidth) {
        queue.sync { bandwidth = limit }
    }

    func reject(attempt: Int, status: Int, retryAfter: String? = nil) {
        queue.sync { failures[attempt] = (status, retryAfter) }
    }

    func corruptRanges() {
        queue.sync { invalidRange = true }
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak listener, scheme, socketPath] state in
                switch state {
                case .ready:
                    listener?.stateUpdateHandler = nil
                    let source = if let socketPath {
                        "ffmpeg://unix:\(socketPath)"
                    } else if let port = listener?.port {
                        "\(scheme)://127.0.0.1:\(port.rawValue)/"
                    } else {
                        ""
                    }
                    guard !source.isEmpty, let url = URL(string: source) else {
                        continuation.resume(throwing: URLError(.cannotConnectToHost))
                        return
                    }

                    continuation.resume(returning: url)

                case let .failed(error):
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: error)

                case .cancelled:
                    listener?.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())

                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }

                self.connections[ObjectIdentifier(connection)] = connection
                self.receivedConnection = true
                connection.start(queue: self.queue)
                if let stream = self.rawStream, self.gopherSelector == nil {
                    self.send(stream, on: connection)
                } else {
                    self.receive(on: connection)
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.async { [self] in
            listener.cancel()
            connections.values.forEach { $0.cancel() }
            connections.removeAll()
            heldResponses.removeAll()
            pending.removeAll()
            timer?.cancel()
            timer = nil
        }
    }

    func requested(_ filename: String) -> Bool {
        requestedNames.withLock { requests.contains(filename) }
    }

    func requestCount(_ filename: String) -> Int {
        requestedNames.withLock { attempts[filename, default: 0] }
    }

    func requestedNonzeroRange(_ filename: String) -> Bool {
        requestedNames.withLock { rangedRequests[filename]?.isEmpty == false }
    }

    func requestedRange(_ filename: String, startingAt offset: Int) -> Bool {
        requestedNames.withLock { rangedRequests[filename]?.contains(offset) == true }
    }

    func pragmas(for filename: String) -> Set<String> {
        requestedNames.withLock { requestPragmas[filename, default: []] }
    }

    func respondedWithError(_ status: Int) -> Bool {
        requestedNames.withLock { failureResponses.contains(status) }
    }

    func replace(_ filename: String, with bytes: Data) {
        queue.async { [self] in resources[filename] = bytes }
    }

    func setEntityTag(_ value: String) {
        queue.sync { entityTag = value }
    }

    func ignoreRanges() {
        queue.sync { ignoresRanges = true }
    }

    func headerValues(_ field: String, for filename: String) -> [String] {
        queue.sync {
            requestHeaders[filename, default: []].compactMap { line in
                guard line.lowercased().hasPrefix(field.lowercased() + ":") else { return nil }

                return line.dropFirst(field.count + 1).trimmingCharacters(in: .whitespaces)
            }
        }
    }

    func holdResponse(_ filename: String, startingAt offset: Int? = nil, afterBytes: Int = 0) {
        queue.sync {
            heldFilename = filename
            heldOffset = offset
            heldPrefix = afterBytes
        }
    }

    func releaseHeldResponse() {
        queue.async { [self] in
            heldFilename = nil
            for (id, data) in heldResponses {
                if let connection = connections[id] {
                    send(data, on: connection)
                }
            }
            heldResponses.removeAll()
        }
    }

    private func receive(on connection: NWConnection, header: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            guard let self else {
                connection.cancel()
                return
            }

            let collected = header + (data ?? Data())
            let delimiter = self.gopherSelector == nil ? "\r\n\r\n" : "\r\n"
            if collected.range(of: Data(delimiter.utf8)) != nil {
                let (filename, data) = self.response(to: collected)
                if let filename, filename == self.heldFilename, let headers = data.range(of: Data(delimiter.utf8)),
                   self.heldOffset.map({ data[..<headers.lowerBound].range(of: Data("Content-Range: bytes \($0)-".utf8)) != nil }) ?? true
                {
                    // Let HLS finish opening a prefetched request. Hold the body
                    // or, for an interrupted response, the close after its prefix.
                    let split = self.cutoffs[filename] == nil ? min(data.endIndex, headers.upperBound + self.heldPrefix) : data.endIndex
                    connection.send(content: data[..<split], completion: .idempotent)
                    let id = ObjectIdentifier(connection)
                    self.heldResponses[id] = data[split...]
                    // A cancelled range closes its connection without waiting for the body.
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                        if self?.heldResponses.removeValue(forKey: id) != nil {
                            self?.close(connection)
                        }
                    }
                } else if filename != nil, self.bandwidth != nil, let headers = data.range(of: Data(delimiter.utf8)),
                          data.endIndex - headers.upperBound > 1
                {
                    connection.send(content: data[..<headers.upperBound], completion: .idempotent)
                    self.pace(data[headers.upperBound...], on: connection)
                } else {
                    self.send(data, on: connection)
                }
            } else if complete || error != nil || collected.count >= 8192 {
                self.close(connection)
            } else {
                self.receive(on: connection, header: collected)
            }
        }
    }

    private func pace(_ body: Data, on connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
        pending[id] = body
        sent.activeRequests = pending.count
        sent.peakRequests = max(sent.peakRequests, pending.count)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            if self?.pending.removeValue(forKey: id) != nil {
                self?.close(connection)
            }
        }
    }

    private func tick() {
        guard let bandwidth, !pending.isEmpty else {
            timer?.cancel()
            timer = nil
            return
        }

        let rate = switch bandwidth {
        case let .perRequest(bytes): bytes
        case let .shared(bytes): bytes / pending.count
        }
        for (id, data) in pending {
            guard let connection = connections[id] else { continue }

            let chunk = data.prefix(max(1, rate / 50))
            sent.bodyBytes += chunk.count
            if chunk.count == data.count {
                pending[id] = nil
                send(chunk, on: connection)
            } else {
                pending[id] = data.dropFirst(chunk.count)
                connection.send(content: chunk, completion: .idempotent)
            }
        }
        sent.activeRequests = pending.count
    }

    private func send(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.close(connection)
        })
    }

    private func close(_ connection: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        sent.activeRequests = pending.count
        connection.cancel()
    }

    private func response(to header: Data) -> (String?, Data) {
        if let gopherSelector, let rawStream {
            guard header == Data("/\(gopherSelector)\r\n".utf8) else { return (nil, Data()) }

            _ = requestedNames.withLock { requests.insert(gopherSelector) }
            return (nil, rawStream)
        }

        let lines = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        if request.count == 3,
           request[0] == "CONNECT",
           request[2] == "HTTP/1.1",
           let transport = resources[String(request[1])]
        {
            _ = requestedNames.withLock { requests.insert(String(request[1])) }
            return (nil, Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8) + transport)
        }

        guard request.count == 3,
              ["GET", "HEAD"].contains(request[0]),
              let path = request[1].split(separator: "?").first,
              path.hasPrefix("/")
        else { return failure(404, "Not Found") }

        if let authorization {
            let value = lines.first { $0.lowercased().hasPrefix("authorization:") }?
                .dropFirst("authorization:".count)
                .trimmingCharacters(in: .whitespaces)
            if value != authorization {
                return failure(401, "Unauthorized", headers: "WWW-Authenticate: Basic realm=\"Playback fixture\"\r\n")
            }
        }

        let name = String(path.dropFirst())
        if recordHeaders {
            requestHeaders[name, default: []].append(contentsOf: lines.dropFirst())
        }
        let count = requestedNames.withLock {
            attempts[name, default: 0] += 1
            return attempts[name, default: 0]
        }
        if let error = failures[count] {
            return failure(error.status, "Busy", headers: error.retryAfter.map { "Retry-After: \($0)\r\n" } ?? "")
        }
        if unavailableAttempts[name]?.contains(count) == true {
            return failure(503, "Service Unavailable")
        }
        if let target = redirects[name] {
            _ = requestedNames.withLock { requests.insert(name) }
            let location = target.contains("://") || target.hasPrefix("/") ? target : "/" + target
            let response = "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            return (name, Data(response.utf8))
        }
        let version = requestedNames.withLock {
            versions[name]?.last { $0.afterRequests.isSubset(of: requests) }
        }
        if let version, version.bytes == nil {
            return failure(410, "Gone")
        }

        guard let asset = version?.bytes ?? resources[name] else { return failure(404, "Not Found") }

        let pragmas = lines.compactMap { line in
            line.lowercased().hasPrefix("pragma:") ? line.dropFirst(7).trimmingCharacters(in: .whitespaces) : nil
        }
        requestedNames.withLock {
            requests.insert(name)
            if !pragmas.isEmpty {
                requestPragmas[name, default: []].formUnion(pragmas)
            }
        }
        let contentType = switch URL(fileURLWithPath: name).pathExtension {
        case "m3u8": "application/vnd.apple.mpegurl"
        case "mpd": "application/dash+xml"
        case "ts": "video/mp2t"
        case "wmsp": "application/x-mms-framed"
        default: "video/mp4"
        }
        let rangeHeader = ignoresRanges ? nil : lines.first { $0.lowercased().hasPrefix("range:") }
        let range = rangeHeader.flatMap {
            MPVHTTPMediaServer.byteRange($0.dropFirst(6).trimmingCharacters(in: .whitespaces), count: asset.count)
        }
        let status: String
        let fields: String
        let body: Data
        if let range {
            if range.lowerBound > 0 {
                _ = requestedNames.withLock { rangedRequests[name, default: []].insert(range.lowerBound) }
            }
            status = "206 Partial Content"
            let lower = invalidRange ? range.lowerBound + 1 : range.lowerBound
            fields = "Content-Range: bytes \(lower)-\(range.upperBound - 1)/\(asset.count)\r\n"
            body = asset[range]
        } else if rangeHeader != nil {
            status = "416 Range Not Satisfiable"
            fields = "Content-Range: bytes */\(asset.count)\r\n"
            body = Data()
        } else {
            status = "200 OK"
            fields = ""
            body = asset
        }
        let tag = entityTag.map { "ETag: \($0)\r\n" } ?? ""
        let response = "HTTP/1.1 \(status)\r\n\(tag)Content-Type: \(contentType)\r\nAccept-Ranges: bytes\r\n"
            + "Content-Length: \(body.count)\r\n\(fields)Connection: close\r\n\r\n"
        if request[0] == "HEAD" {
            return (name, Data(response.utf8))
        }

        // Keep the advertised length so the client observes a premature end of the response.
        let start = range?.lowerBound ?? 0
        let deliveredBytes: Int = if let cutoff = cutoffs[name], !cutoff.resume || start < cutoff.offset {
            max(0, cutoff.offset - start)
        } else {
            body.count
        }
        return (name, Data(response.utf8) + body.prefix(deliveredBytes))
    }

    private func failure(_ status: Int, _ reason: String, headers: String = "") -> (String?, Data) {
        _ = requestedNames.withLock { failureResponses.insert(status) }
        let response = "HTTP/1.1 \(status) \(reason)\r\n\(headers)Content-Length: 0\r\nConnection: close\r\n\r\n"
        return (nil, Data(response.utf8))
    }
}
