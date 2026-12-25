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

    var scalar: MPVNodeValue {
        switch format {
        case MPV_FORMAT_DOUBLE, MPV_FORMAT_INT64, MPV_FORMAT_FLAG: MPVNodeValue(copying: self)
        default: .none
        }
    }

    var rangeNodes: UnsafeBufferPointer<mpv_node> {
        guard let node = field("seekable-ranges"), node.format == MPV_FORMAT_NODE_ARRAY,
              let list = node.u.list?.pointee, list.num > 0, let values = list.values
        else { return UnsafeBufferPointer(start: nil, count: 0) }

        return UnsafeBufferPointer(start: values, count: Int(list.num))
    }

    var seekableRange: ClosedRange<Duration>? {
        guard let start = field("start")?.scalar.doubleValue.flatMap(Duration.init(mpvSeconds:)),
              let end = field("end")?.scalar.doubleValue.flatMap(Duration.init(mpvSeconds:)),
              start <= end else { return nil }

        return start ... end
    }

    // Native maps are small. Search backwards to keep the same last-value
    // semantics as a copied dictionary, without allocating a string per key.
    func field(_ key: UnsafePointer<CChar>) -> mpv_node? {
        guard format == MPV_FORMAT_NODE_MAP, let list = u.list?.pointee, list.num > 0,
              let keys = list.keys, let values = list.values else { return nil }

        for index in (0 ..< Int(list.num)).reversed() {
            guard let name = keys[index], name.pointee == key.pointee else { continue }

            if strcmp(name, key) == 0 {
                return values[index]
            }
        }
        return nil
    }
}
