import CMPV
import Foundation

// Read just the fields used by playback. demuxer-cache-state also contains
// per-stream maps and debug values that would otherwise be copied every tick.
package struct MPVDemuxCache {

    package let duration: Double?
    package let end: Duration?
    package let bytesAhead: Int64
    package let totalBytes: Int64?
    package let inputRate: Int64
    package let isIdle: Bool
    package let seekableRanges: [ClosedRange<Duration>]

    package init(_ node: mpv_node, reusing previous: [ClosedRange<Duration>] = []) {
        duration = node.field("cache-duration")?.scalar.doubleValue
        end = node.field("cache-end")?.scalar.doubleValue.flatMap(Duration.init(mpvSeconds:))
        bytesAhead = node.field("fw-bytes")?.scalar.integerValue ?? 0
        totalBytes = node.field("total-bytes")?.scalar.integerValue
        inputRate = node.field("raw-input-rate")?.scalar.integerValue ?? 0
        isIdle = node.field("idle")?.scalar.boolValue == true || node.field("eof")?.scalar.boolValue == true
        seekableRanges = node.rangeNodes.compactMap(reusing: previous) { $0.seekableRange }
    }

    package static func contains(_ target: Duration, in node: mpv_node) -> Bool {
        node.rangeNodes.contains { $0.seekableRange?.contains(target) == true }
    }
}

private extension mpv_node {

    var rangeNodes: UnsafeBufferPointer<mpv_node> {
        field("seekable-ranges")?.borrowedArray ?? UnsafeBufferPointer(start: nil, count: 0)
    }

    var seekableRange: ClosedRange<Duration>? {
        guard let start = field("start")?.scalar.doubleValue.flatMap(Duration.init(mpvSeconds:)),
              let end = field("end")?.scalar.doubleValue.flatMap(Duration.init(mpvSeconds:)),
              start <= end else { return nil }

        return start ... end
    }
}
