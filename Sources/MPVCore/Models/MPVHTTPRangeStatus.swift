/// Transport measurements for a single open cached HTTP source.
public struct MPVHTTPRangeStatus: Equatable, Sendable {

    /// What most recently changed or reset the request window.
    public enum Reason: Equatable, Sendable {

        /// The reader opened with its initial policy.
        case initial
        /// Download speed fell behind consumption as playable media ran low.
        case starvation
        /// More requests failed to improve aggregate throughput.
        case noImprovement
        /// Sustained buffer headroom allowed fewer requests.
        case stable
        /// The network path or the host's limit changed.
        case networkChanged
        /// The server or transport requested a slower retry.
        case backpressure
        /// The server returned a complete representation instead of a range.
        case sequentialFallback
    }

    /// Current request window, including the block being read. This counts requests, not connections.
    public package(set) var requestLimit: Int
    /// Smoothed aggregate response body bytes per active download second.
    public package(set) var downloadBytesPerSecond: Double = 0
    /// Estimated media bytes needed per wall-clock second at the current playback speed.
    public package(set) var consumptionBytesPerSecond: Double = 0
    /// The most recent window decision.
    public package(set) var reason: Reason = .initial

    package init(requestLimit: Int) {
        self.requestLimit = requestLimit
    }
}
