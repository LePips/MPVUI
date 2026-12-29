import Darwin
import Foundation
import MPVCore
import Network

/// Serves one packaging session's playlists and segments under a random URL token.
/// Uses a LAN address by default so AVPlayer and the receiver can request the same URL.
final class MPVHTTPMediaServer: @unchecked Sendable {

    struct ServerError {

        let message: String

        init(_ message: String) {
            self.message = message
        }
    }

    // Retain the open segment across sends, even if the packager rolls it out of the playlist.
    private enum Body: Sendable {

        case bytes(Data)
        case segment(FileHandle, remaining: Int)
        case encrypted(MPVHLSEncryptedSegment)

        func nextChunk() -> (data: Data, rest: Body)? {
            let limit = 256 * 1024
            switch self {
            case let .encrypted(segment):
                guard let data = segment.nextChunk() else { return nil }

                return (data, self)

            case let .bytes(data):
                guard !data.isEmpty else { return nil }

                return (data.prefix(limit), .bytes(data.dropFirst(limit)))

            case let .segment(file, remaining):
                guard remaining > 0, let data = try? file.read(upToCount: min(remaining, limit)), !data.isEmpty else { return nil }

                return (data, .segment(file, remaining: remaining - data.count))
            }
        }
    }

    private static let headerDelimiter = Data("\r\n\r\n".utf8)
    private static let firstMediaSequence = Data("\n#EXT-X-MEDIA-SEQUENCE:0\n".utf8)
    private static let endList = Data("\n#EXT-X-ENDLIST".utf8)
    private let directory: URL
    private let encryption: MPVHLSEncryption?
    private let token = UUID().uuidString
    private let queue = DispatchQueue(label: "com.lepips.MPVUI.media-server", qos: .utility)
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var startContinuation: CheckedContinuation<URL, Error>?
    private var isStopped = false

    init(directory: URL, encryption: MPVHLSEncryption? = nil) {
        self.directory = directory
        self.encryption = encryption
    }

    deinit {
        listener?.cancel()
        connections.values.forEach { $0.cancel() }
    }

    static func response(to request: Data, directory: URL, token: String, encryption: MPVHLSEncryption? = nil) -> Data {
        var (response, body) = responseParts(
            to: requestHeader(in: request) ?? request,
            directory: directory,
            token: token,
            encryption: encryption
        )
        while let (data, rest) = body.nextChunk() {
            response.append(data)
            body = rest
        }
        return response
    }

    static func byteRange(_ value: String, count: Int) -> Range<Int>? {
        func decimal(_ text: Substring) -> Int? {
            guard text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

            return Int(text)
        }

        let unit = "bytes="
        guard count > 0, value.prefix(unit.count).lowercased() == unit else { return nil }

        let bounds = value.dropFirst(unit.count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }

        if bounds[0].isEmpty {
            guard let suffix = decimal(bounds[1]), suffix > 0 else { return nil }

            return max(0, count - suffix) ..< count
        }

        guard let start = decimal(bounds[0]), start < count else { return nil }

        if bounds[1].isEmpty {
            return start ..< count
        }

        guard let end = decimal(bounds[1]), end >= start else { return nil }

        return start ..< (min(end, count - 1) + 1)
    }

    // Personal Hotspot can provide the receiver's LAN while Wi-Fi is disconnected.
    // Only consider a private IPv4 bridge. Never advertise a cellular or VPN address.
    static func isHotspotCandidate(interface: String, flags: UInt32, address: String) -> Bool {
        let required = UInt32(IFF_UP | IFF_RUNNING | IFF_BROADCAST)
        guard interface.hasPrefix("bridge"), flags & required == required,
              flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
              let bytes = IPv4Address(address)?.rawValue else { return false }

        return bytes[0] == 10 || (bytes[0] == 172 && (16 ... 31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168)
    }

    private static func localAddress() throws -> (host: String, hotspot: Bool) {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0 else { throw ServerError("Cannot inspect the local network.") }

        defer { freeifaddrs(addresses) }

        var cursor = addresses
        var ipv6: String?
        var hotspot: String?

        while let interface = cursor?.pointee {
            cursor = interface.ifa_next

            let name = String(cString: interface.ifa_name)
            guard interface.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let address = interface.ifa_addr else { continue }

            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))

            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) ==
                0 else { continue }

            let value = String(decoding: hostname.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)

            guard name.hasPrefix("en") else {
                #if os(iOS) && !targetEnvironment(macCatalyst) && !targetEnvironment(simulator)
                if family == AF_INET, isHotspotCandidate(interface: name, flags: interface.ifa_flags, address: value) {
                    hotspot = value
                }
                #endif
                continue
            }

            if family == AF_INET {
                return (value, false)
            }

            if !value.hasPrefix("fe80:") {
                ipv6 = value
            }
        }

        if let hotspot {
            return (hotspot, true)
        }
        if let ipv6 {
            return (ipv6, false)
        }

        throw ServerError("Connect to Wi-Fi or Ethernet so the AirPlay receiver can reach the converted stream.")
    }

    // Each connection serves one request. The same read can include body bytes or another request.
    private static func requestHeader(in bytes: Data) -> Data? {
        guard let delimiter = bytes.range(of: headerDelimiter) else { return nil }

        return bytes[..<delimiter.lowerBound]
    }

    private static func responseParts(
        to request: Data,
        directory: URL,
        token: String,
        encryption: MPVHLSEncryption?
    ) -> (header: Data, body: Body) {
        func response(
            _ status: String,
            headers: [String: String] = [:],
            body: Body = .bytes(Data())
        ) -> (header: Data, body: Body) {
            var fields = headers
            fields["Connection"] = "close"
            fields["Content-Length"] = fields["Content-Length"] ?? "0"

            let header = "HTTP/1.1 \(status)\r\n" + fields.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"

            return (Data(header.utf8), body)
        }

        guard let text = String(data: request, encoding: .utf8) else {
            return response("400 Bad Request")
        }

        let lines = text.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")

        guard first.count == 3, ["GET", "HEAD"].contains(first[0]) else {
            return response("405 Method Not Allowed", headers: ["Allow": "GET, HEAD"])
        }

        let head = first[0] == "HEAD"
        let path = first[1].prefix { $0 != "?" }
        let prefix = "/\(token)/"
        guard path.hasPrefix(prefix) else {
            return response("404 Not Found")
        }

        let filename = String(path.dropFirst(prefix.count))

        guard ["stream.m3u8", "media.m3u8", "init.mp4"].contains(filename) || filename.range(
            of: #"^(stream[0-9]+\.ts|media[0-9]+\.m4s)$"#,
            options: .regularExpression
        ) != nil else {
            return response("404 Not Found")
        }

        let descriptor = open(directory.appendingPathComponent(filename).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return response("404 Not Found") }

        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (0 ... 512 * 1024 * 1024).contains(info.st_size)
        else {
            return response("404 Not Found")
        }

        // Both the renderer and the native packager can serve a growing media playlist.
        var playlist: Data?
        if filename.hasSuffix(".m3u8") {
            guard info.st_size > 0, var contents = try? file.read(upToCount: Int(info.st_size)), contents.count == info.st_size else {
                return response("404 Not Found")
            }

            // A late receiver would otherwise fetch the live edge before seeking back.
            // Completed playlists already start at the beginning.
            if let firstWindow = contents.range(of: firstMediaSequence), contents.range(of: endList) == nil {
                contents.insert(contentsOf: "#EXT-X-START:TIME-OFFSET=0,PRECISE=YES\n".utf8, at: firstWindow.upperBound)
            }
            playlist = encryption?.playlist(contents) ?? contents
        }
        let size = Int(info.st_size)
        let count = playlist?.count ?? (encryption == nil ? size : MPVHLSEncryptedSegment.ciphertextCount(for: size))

        var headers = [
            "Content-Type": filename.hasSuffix("m3u8") ? "application/vnd.apple.mpegurl" : filename
                .hasSuffix("ts") ? "video/mp2t" : "video/mp4",
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-store",
        ]

        var ranges = lines.dropFirst().lazy.filter { $0.prefix(6).lowercased() == "range:" }.makeIterator()
        let range: Range<Int>
        let status: String
        if let firstRange = ranges.next() {
            guard ranges.next() == nil,
                  let requested = byteRange(firstRange.dropFirst(6).trimmingCharacters(in: .whitespaces), count: count)
            else {
                headers["Content-Range"] = "bytes */\(count)"
                return response("416 Range Not Satisfiable", headers: headers)
            }

            status = "206 Partial Content"
            range = requested
            headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(count)"
        } else {
            status = "200 OK"
            range = 0 ..< count
        }

        headers["Content-Length"] = String(range.count)
        if head || range.isEmpty {
            return response(status, headers: headers)
        }
        if let playlist {
            return response(status, headers: headers, body: .bytes(playlist[range]))
        }
        if let encryption {
            guard let segment = encryption.segment(file: file, name: filename, count: size, range: range) else {
                return response("500 Internal Server Error")
            }

            return response(status, headers: headers, body: .encrypted(segment))
        }
        if range.lowerBound > 0 {
            do {
                try file.seek(toOffset: UInt64(range.lowerBound))
            } catch {
                return response("404 Not Found")
            }
        }
        return response(status, headers: headers, body: .segment(file, remaining: range.count))
    }

    func start(advertisedHost: String? = nil) async throws -> URL {
        let (host, hotspot) = try advertisedHost.map { ($0, false) } ?? Self.localAddress()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !isStopped, listener == nil else { continuation.resume(throwing: CancellationError())
                        return
                    }

                    do {
                        let parameters = NWParameters.tcp
                        if hotspot {
                            parameters.acceptLocalOnly = true
                        }
                        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
                        let listener = try NWListener(using: parameters)
                        self.listener = listener
                        self.startContinuation = continuation

                        listener.stateUpdateHandler = { [weak self, weak listener] state in
                            guard let self, let listener, let continuation = self.startContinuation else { return }

                            switch state {
                            case .ready:
                                guard let port = listener.port else { return }

                                self.startContinuation = nil

                                var components = URLComponents()
                                components.scheme = "http"
                                components.host = host.contains(":") ? "[\(host)]" : host
                                components.port = Int(port.rawValue)
                                components.path = "/\(self.token)/stream.m3u8"

                                guard let url = components.url else {
                                    continuation.resume(throwing: ServerError("Cannot construct the local media URL."))
                                    return
                                }

                                continuation.resume(returning: url)

                            case let .failed(error):
                                self.startContinuation = nil
                                continuation.resume(throwing: error)

                            case .cancelled:
                                self.startContinuation = nil
                                continuation.resume(throwing: CancellationError())

                            default:
                                break
                            }
                        }

                        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                        listener.start(queue: queue)

                        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
                            guard let self, let continuation = self.startContinuation else { return }

                            self.startContinuation = nil

                            continuation
                                .resume(throwing: ServerError("The local stream server could not start. Check local network permission."))

                            self.cancelOnQueue()
                        }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.queue.async { [self] in cancelOnQueue() }
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                cancelOnQueue()
                continuation.resume()
            }
        }
    }

    private func cancelOnQueue() {
        isStopped = true
        startContinuation?.resume(throwing: CancellationError())
        startContinuation = nil
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 16 else { connection.cancel()
            return
        }

        let id = UUID()
        connections[id] = connection

        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.close(id)
            }

            if case .cancelled = state {
                self?.connections.removeValue(forKey: id)
            }
        }

        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in self?.close(id) }
        receive(id, bytes: Data())
    }

    private func receive(_ id: UUID, bytes: Data) {
        guard let connection = connections[id] else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384 - bytes.count) { [weak self] data, _, complete, error in
            guard let self else { return }

            var bytes = bytes

            if let data {
                bytes.append(data)
            }

            if let header = Self.requestHeader(in: bytes) {
                self.respond(id, request: header)
            } else if complete || error != nil || bytes.count >= 16384 {
                self.close(id)
            } else {
                self.receive(id, bytes: bytes)
            }
        }
    }

    private func respond(_ id: UUID, request: Data) {
        guard let connection = connections[id] else { return }

        let response = Self.responseParts(to: request, directory: directory, token: token, encryption: encryption)

        connection.send(content: response.header, completion: .contentProcessed { [weak self] error in
            guard error == nil else { self?.close(id)
                return
            }

            self?.sendBody(id, body: response.body)
        })
    }

    private func sendBody(_ id: UUID, body: Body) {
        guard let connection = connections[id] else { return }
        guard let (data, rest) = body.nextChunk() else { close(id)
            return
        }

        // Yield to other connections while encrypting a prefix before a requested range.
        if data.isEmpty {
            queue.async { [weak self] in self?.sendBody(id, body: rest) }
            return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard error == nil else { self?.close(id)
                return
            }

            self?.sendBody(id, body: rest)
        })
    }

    private func close(_ id: UUID) {
        connections.removeValue(forKey: id)?.cancel()
    }
}

extension MPVHTTPMediaServer.ServerError: Error {}
