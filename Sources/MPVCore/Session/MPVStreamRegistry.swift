import CMPV
import Foundation

/// Feedback is scoped to the primary native open. Implementations cannot wait on I/O or the session.
package protocol MPVPlaybackAwareStream: MPVSeekableStream {

    func updatePlayback(_ sample: MPVStreamPlayback) -> MPVHTTPRangeStatus
    func prepareForSeek()
}

/// Only wait for a resource's length after mpv can interrupt the open via cancel_fn.
package protocol MPVDeferredStream: MPVSeekableStream {

    func prepare() throws
}

package struct MPVStreamPlayback: Sendable {

    package let buffer: MPVBufferStatus
    package let position: Duration
    package let duration: Duration
    package let rate: Double
    package let isActive: Bool
    package let isIdle: Bool
    package let isFillingInitialBuffer: Bool

    package init(
        buffer: MPVBufferStatus,
        position: Duration,
        duration: Duration,
        rate: Double,
        isActive: Bool,
        isIdle: Bool,
        isFillingInitialBuffer: Bool = false
    ) {
        self.buffer = buffer
        self.position = position
        self.duration = duration
        self.rate = rate
        self.isActive = isActive
        self.isIdle = isIdle
        self.isFillingInitialBuffer = isFillingInitialBuffer
    }
}

/// Bridges only the current session's sources. Native readers never acquire the playback queue.
final class MPVStreamRegistry: @unchecked Sendable {

    enum Role {

        case primary
        case external
    }

    final class Entry: @unchecked Sendable {

        let url: URL
        let open: @Sendable () throws -> any MPVSeekableStream
        private let onFailure: @Sendable (Entry) -> Void
        private let lock = NSLock()
        private var firstFailure: String?
        private weak var playbackStream: (any MPVPlaybackAwareStream)?

        var feedback: (any MPVPlaybackAwareStream)? {
            get { lock.withLock { playbackStream } }
            set { lock.withLock { playbackStream = newValue } }
        }

        var failure: String? {
            lock.withLock { firstFailure }
        }

        init(url: URL, open: @escaping @Sendable () throws -> any MPVSeekableStream, onFailure: @escaping @Sendable (Entry) -> Void) {
            self.url = url
            self.open = open
            self.onFailure = onFailure
        }

        func fail(_ message: String) {
            let first = lock.withLock {
                guard firstFailure == nil else { return false }

                firstFailure = MPVDiagnosticPrivacy.redact(message)
                return true
            }
            if first {
                onFailure(self)
            }
        }
    }

    /// mpv detaches and drains the cancellation callback before closing the cursor.
    private final class Cursor {

        let entry: Entry
        let stream: any MPVSeekableStream
        private(set) lazy var byteCount: Int64 = {
            do {
                try (stream as? any MPVDeferredStream)?.prepare()
                let count = stream.byteCount
                guard count >= 0 else { return fail("The stream reported a negative byte count.") }

                return count
            } catch {
                return fail(error.localizedDescription)
            }
        }()

        var offset: Int64 = 0
        var failed = false
        let cancellation = MPVOperationCancellation()

        init?(_ entry: Entry) {
            self.entry = entry
            do { stream = try entry.open() }
            catch {
                entry.fail(error.localizedDescription)
                return nil
            }
            if !(stream is any MPVDeferredStream), byteCount < 0 {
                return nil
            }

            entry.feedback = stream as? any MPVPlaybackAwareStream
        }

        func read(_ bytes: UnsafeMutablePointer<CChar>, count: UInt64) -> Int64 {
            guard !failed, !cancellation.isCancelled, byteCount >= 0 else { return -1 }

            let capacity = Int(min(UInt64(byteCount - offset), count, UInt64(Int.max)))
            guard capacity > 0 else { return 0 }

            do {
                let length = try stream.read(at: offset, into: .init(start: bytes, count: capacity))
                guard !cancellation.isCancelled else { return -1 }
                guard (1 ... capacity).contains(length) else {
                    return fail("The stream returned \(length) bytes for a \(capacity)-byte buffer at offset \(offset).")
                }

                offset += Int64(length)
                return Int64(length)
            } catch {
                return fail(error.localizedDescription)
            }
        }

        func seek(to position: Int64) -> Int64 {
            // mpv probes seekability at zero before wiring cancel_fn. Every valid stream permits this seek.
            guard !failed, !cancellation.isCancelled, position >= 0, position == 0 || position <= byteCount else { return -1 }

            offset = position
            return offset
        }

        func cancel() {
            if cancellation.cancel() {
                stream.cancel()
            }
        }

        private func fail(_ message: String) -> Int64 {
            failed = true
            if !cancellation.isCancelled {
                entry.fail(message)
            }
            return -1
        }
    }

    private struct Query {

        var reader: Entry?
    }

    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private var primary: Entry?
    private var queries: [UInt64: Query] = [:]

    var primaryFailure: String? {
        lock.withLock { primary }?.failure
    }

    var primaryFeedback: (any MPVPlaybackAwareStream)? {
        lock.withLock { primary }?.feedback
    }

    func bind(_ source: MPVMediaSource, as role: Role, onFailure: @escaping @Sendable (Entry) -> Void) -> URL {
        guard let open = source.open else { return source.url }

        // mpv identifies each demuxer by its address. Give the primary open a private
        // address so an external import of the same source has independent failures.
        let url = role == .primary ? MPVMediaSource.streamURL(filename: source.url.lastPathComponent) : source.url
        lock.withLock {
            if entries[url] == nil {
                entries[url] = Entry(url: url, open: open, onFailure: onFailure)
            }
            if role == .primary {
                primary = entries[url]
            }
        }
        return url
    }

    func entry(for url: URL) -> Entry? {
        lock.withLock { entries[url] }
    }

    func beginQuery(_ id: UInt64) {
        lock.withLock { queries[id] = Query() }
    }

    func finishQuery(_ id: UInt64) -> String? {
        let query = lock.withLock { queries.removeValue(forKey: id) }
        return query?.reader?.failure
    }

    func remove(_ url: URL) {
        _ = lock.withLock { entries.removeValue(forKey: url) }
    }

    func reset() {
        var retired: [URL: Entry] = [:]
        lock.withLock {
            primary = nil
            swap(&entries, &retired)
        }
    }

    func install(on handle: OpaquePointer) -> Int32 {
        mpv_stream_cb_add_ro(handle, MPVMediaSource.streamScheme, Unmanaged.passUnretained(self).toOpaque()) { context, uri, info in
            guard let context, let uri, let info, let url = URL(string: String(cString: uri)),
                  let entry = Unmanaged<MPVStreamRegistry>.fromOpaque(context).takeUnretainedValue().reader(for: url),
                  let cursor = Cursor(entry) else { return MPV_ERROR_LOADING_FAILED.rawValue }

            info.pointee.cookie = Unmanaged.passRetained(cursor).toOpaque()
            info.pointee.read_fn = { cookie, bytes, count in
                guard let cookie, let bytes else { return -1 }

                return Unmanaged<Cursor>.fromOpaque(cookie).takeUnretainedValue().read(bytes, count: count)
            }
            info.pointee.seek_fn = { cookie, position in
                guard let cookie else { return -1 }

                return Unmanaged<Cursor>.fromOpaque(cookie).takeUnretainedValue().seek(to: position)
            }
            info.pointee.size_fn = { cookie in
                guard let cookie else { return -1 }

                return Unmanaged<Cursor>.fromOpaque(cookie).takeUnretainedValue().byteCount
            }
            info.pointee.cancel_fn = { cookie in
                if let cookie {
                    Unmanaged<Cursor>.fromOpaque(cookie).takeUnretainedValue().cancel()
                }
            }
            info.pointee.close_fn = { cookie in
                if let cookie {
                    Unmanaged<Cursor>.fromOpaque(cookie).release()
                }
            }
            return 0
        }
    }

    // sub-text-cues appends the command ID only to its independent mpvui:// open.
    // A late open after cancellation must never fall back to the playback reader.
    private func reader(for url: URL) -> Entry? {
        guard let fragment = url.fragment else { return entry(for: url) }
        guard let id = UInt64(fragment), var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }

        components.fragment = nil
        guard let source = components.url else { return nil }

        return lock.withLock {
            guard let query = queries[id], let original = entries[source] else { return nil }

            if let reader = query.reader {
                return reader.url == source ? reader : nil
            }

            let reader = Entry(url: source, open: original.open) { _ in }
            queries[id]?.reader = reader
            return reader
        }
    }
}

extension MPVSession {

    func bindStream(_ source: MPVMediaSource, as role: MPVStreamRegistry.Role) -> URL {
        streams.bind(source, as: role) { [weak self, queue] entry in
            queue.async { [weak self] in
                guard let self, !isClosed, playbackRequestIsActive, streams.entry(for: entry.url) === entry,
                      let message = entry.failure else { return }

                if role == .primary {
                    endFailedStream()
                } else if activeExternalTrackRequest?.track.url != entry.url {
                    retireFailedExternalTracks(at: entry.url, message: message)
                }
            }
        }
    }
}
