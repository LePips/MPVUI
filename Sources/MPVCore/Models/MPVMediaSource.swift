import Foundation

/// Media that a session can open and reopen for playback or as an external track.
/// Keep a copy to reuse the same resource in another player or track descriptor.
public struct MPVMediaSource: Hashable, Sendable {

    // A custom stream URL hides the cost and storage format of the underlying media from mpv.
    package enum StreamPolicy {

        case automatic
        case network
        case generatedVideo
        case generatedAudio
    }

    private final class DataReader: MPVSeekableStream {

        let data: Data
        var byteCount: Int64 {
            Int64(data.count)
        }

        init(_ data: Data) {
            self.data = data
        }

        func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            data.copyStreamBytes(at: Int(offset), into: buffer)
        }
    }

    package static let streamScheme = "mpvui"
    /// The address reported in snapshots. For app-supplied bytes, only a session holding this source can resolve it.
    public let url: URL
    /// The prepared playback position. An explicit start time at load takes precedence.
    public package(set) var startTime: Duration?
    package let open: (@Sendable () throws -> any MPVSeekableStream)?
    package var streamPolicy = StreamPolicy.automatic

    /// Creates a source backed by a regular file or network URL.
    public init(url: URL) {
        self.url = url
        open = nil
    }

    /// Supplies a fresh reader for each native open. The filename helps identify the container.
    /// Opens can run concurrently on native threads. Return promptly and put interruptible work in the reader.
    /// The factory and its readers must not call the owning session synchronously.
    public init(filename: String = "media", open: @escaping @Sendable () throws -> any MPVSeekableStream) {
        self.init(streamURL: Self.streamURL(filename: filename), open: open)
    }

    /// Creates a source from immutable container or subtitle bytes. A filename extension can help format detection.
    public init(data: Data, filename: String = "media") {
        self.init(filename: filename) { DataReader(data) }
    }

    // A prefetch handle keeps the same playback address across handoff, completion and replay.
    package init(streamURL: URL, open: @escaping @Sendable () throws -> any MPVSeekableStream) {
        self.open = open
        url = streamURL
    }

    /// Compares playback addresses. Each new reader factory has its own identity.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url
    }

    package static func streamURL(filename: String) -> URL {
        let name = ["", ".", ".."].contains(filename) ? "media" : filename
        return URL(string: "\(streamScheme)://stream/\(UUID().uuidString)")!.appending(component: name, directoryHint: .notDirectory)
    }

    /// Hashes the resource's stable playback address.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
    }
}

extension Data {

    // Stream offsets are relative to the start of the data, even for nonzero-based slices.
    func copyStreamBytes(at offset: Int, into buffer: UnsafeMutableRawBufferPointer) -> Int {
        let start = startIndex + offset
        let length = Swift.min(count - offset, buffer.count)
        return copyBytes(to: buffer, from: start ..< start + length)
    }
}

/// One open reader for a finite media resource. mpv serializes offset reads for this instance.
/// Callbacks execute on native threads and must not synchronously call the owning session.
public protocol MPVSeekableStream: AnyObject, Sendable {

    /// The resource length in bytes, fixed for this open reader.
    var byteCount: Int64 { get }

    /// Reads at an absolute byte offset. The nonempty buffer fits within the remaining resource.
    /// Return a positive byte count up to its capacity. Short reads are supported. Throw to fail this open and report the error to the
    /// player.
    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int

    /// Interrupts a pending read and returns promptly. May run concurrently with a read.
    func cancel()
}

public extension MPVSeekableStream {

    /// Readers whose operations finish promptly can use the default implementation.
    func cancel() {}
}
