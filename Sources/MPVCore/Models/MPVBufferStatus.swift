/// Playback buffering state and statistics from the demuxer cache.
public struct MPVBufferStatus: Equatable, Sendable {

    /// Observed waits. A renderer can be waiting while the demuxer refills.
    public struct WaitReasons: OptionSet, Sendable {

        /// The demuxer is waiting for more input. The source may be local or remote.
        public static let cache = Self(rawValue: 1 << 0)
        /// The audio output clock has not started or stopped advancing.
        public static let audioOutput = Self(rawValue: 1 << 1)

        /// Combined wait flags.
        public let rawValue: UInt8

        /// Creates a set of wait flags.
        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }
    }

    /// A snapshot representing an unbuffered player.
    public static let empty = Self()

    /// All current buffering signals, including waits during startup.
    public let waitReasons: WaitReasons

    /// Demuxer-cache progress toward resuming playback, from `0...1`.
    public let progress: Double

    /// The amount of playable media buffered after the current position.
    public let bufferedDurationAhead: Duration

    /// The furthest buffered timeline position, when mpv reports one.
    public let bufferedEnd: Duration?

    /// The number of demuxed bytes available after the current position.
    public let bytesAhead: Int64

    /// Total demuxer-cache bytes, including retained data behind the current
    /// position. `nil` means the native cache did not report its allocation.
    public let totalBytes: Int64?

    /// The current input rate in bytes per second.
    public let inputRate: Int64

    /// Request and throughput estimates for the current cached HTTP reader, when available.
    public package(set) var httpRanges: MPVHTTPRangeStatus?

    /// The timeline ranges available for seeking in the current source.
    public let seekableRanges: [ClosedRange<Duration>]

    /// Whether playback is waiting for media data or for queued audio to begin advancing.
    public var isBuffering: Bool {
        !waitReasons.isEmpty
    }

    /// Creates a snapshot, clamping negative bytes, input rate, and buffered duration to zero.
    /// Clamps progress to `0...1` and replaces non-finite progress with zero.
    package init(
        waitReasons: WaitReasons = [],
        progress: Double = 0,
        bufferedDurationAhead: Duration = .zero,
        bufferedEnd: Duration? = nil,
        bytesAhead: Int64 = 0,
        totalBytes: Int64? = nil,
        inputRate: Int64 = 0,
        seekableRanges: [ClosedRange<Duration>] = []
    ) {
        self.waitReasons = waitReasons
        self.progress = Self.normalizedProgress(progress)
        self.bufferedDurationAhead = bufferedDurationAhead.clampPositiveOrZero
        self.bufferedEnd = bufferedEnd
        self.bytesAhead = max(0, bytesAhead)
        self.totalBytes = totalBytes.map { max(0, $0) }
        self.inputRate = max(0, inputRate)
        self.seekableRanges = seekableRanges
    }

    private static func normalizedProgress(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }

        return clamped(value, to: 0 ... 1)
    }
}
