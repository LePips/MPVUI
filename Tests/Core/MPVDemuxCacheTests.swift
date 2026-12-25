import CMPV
import Foundation
import MPVCore
import Testing

@Suite(.tags(.unit))
struct MPVDemuxCacheTests {

    @Test
    func `cache fields preserve scalar conversions and last key wins`() {
        var integer = mpv_node()
        integer.format = MPV_FORMAT_INT64
        integer.u.int64 = 12
        var flag = mpv_node()
        flag.format = MPV_FORMAT_FLAG
        flag.u.flag = 1
        let values = [integer, double(0.5), integer, double(5.75), double(.infinity), integer, flag, double(2.5), integer]
        let keys = ["cache-end", "cache-duration", "raw-input-rate", "fw-bytes", "total-bytes", "eof", "idle", "cache-duration", nil]

        withList(values, keys: keys) { node in
            let cache = MPVDemuxCache(node)
            #expect(cache.duration == 2.5 && cache.end == .seconds(12))
            #expect(cache.bytesAhead == 5 && cache.totalBytes == nil)
            #expect(cache.inputRate == 12 && cache.isIdle)
            #expect(cache.seekableRanges.isEmpty)
        }
        withList([integer, integer, flag], keys: ["total-bytes", "eof", "fw-bytes"]) { node in
            let cache = MPVDemuxCache(node)
            #expect(cache.duration == nil && cache.end == nil)
            #expect(cache.totalBytes == 12 && cache.bytesAhead == 0 && cache.isIdle)
        }
    }

    @Test
    func `missing native storage never leaves stale seek ranges`() {
        let previous = [Duration.zero ... Duration.seconds(1)]
        var list = mpv_node_list()
        list.num = 1
        withUnsafeMutablePointer(to: &list) { pointer in
            var node = mpv_node()
            node.format = MPV_FORMAT_NODE_MAP
            node.u.list = pointer
            #expect(MPVDemuxCache(node, reusing: previous).seekableRanges.isEmpty)
            node.format = MPV_FORMAT_NODE_ARRAY
            withList([node], keys: ["seekable-ranges"]) { cache in
                #expect(!MPVDemuxCache.contains(.zero, in: cache))
                #expect(MPVDemuxCache(cache, reusing: previous).seekableRanges.isEmpty)
            }
        }
    }

    @Test
    func `invalid ranges are ignored and live probes include both boundaries`() {
        let previous: [ClosedRange<Duration>] = [.seconds(1.5) ... .seconds(4), .seconds(6) ... .seconds(6)]
        withCache([(1.5, 4), (8, 3), (5, nil), (.nan, 9), (6, 6)]) { node in
            let cache = MPVDemuxCache(node, reusing: previous)
            #expect(cache.seekableRanges == previous)
            let reused = previous.withUnsafeBufferPointer { old in
                cache.seekableRanges.withUnsafeBufferPointer { $0.baseAddress == old.baseAddress }
            }
            #expect(reused)
            for time in [1.5, 3, 4, 5, 6, 8] {
                let target = Duration.seconds(time)
                let expected = previous.contains { $0.contains(target) }
                #expect(MPVDemuxCache.contains(target, in: node) == expected)
            }
        }
    }

    @Test
    func `changed and truncated seek windows leave earlier snapshots intact`() {
        let first = Duration.seconds(1) ... Duration.seconds(2)
        let second = Duration.seconds(3) ... Duration.seconds(4)
        let prior = [first, second]
        withCache([(1, 2), (3, 5)]) { node in
            let newer = MPVDemuxCache(node, reusing: prior)
            #expect(newer.seekableRanges == [first, .seconds(3) ... .seconds(5)])
            #expect(MPVDemuxCache.contains(.seconds(5), in: node))
        }
        withCache([(1, 2)]) { node in
            #expect(MPVDemuxCache(node, reusing: prior).seekableRanges == [first])
            #expect(!MPVDemuxCache.contains(.seconds(4), in: node))
        }
        withCache([(3, 4), (1, 2), (3, 4)]) { node in
            #expect(MPVDemuxCache(node, reusing: prior).seekableRanges == [second, first, second])
        }
        withCache([]) { node in
            #expect(MPVDemuxCache(node, reusing: prior).seekableRanges.isEmpty)
        }
        #expect(prior == [first, second])
    }

    private func double(_ value: Double) -> mpv_node {
        var node = mpv_node()
        node.format = MPV_FORMAT_DOUBLE
        node.u.double_ = value
        return node
    }

    // Nest the lifetime of each map so all children remain valid until read returns.
    private func withCache(_ pairs: [(Double, Double?)], _ read: (mpv_node) -> Void) {
        var ranges: [mpv_node] = []
        func addRange() {
            guard ranges.count < pairs.count else {
                withList(ranges) { withList([$0], keys: ["seekable-ranges"], read) }
                return
            }

            let (start, end) = pairs[ranges.count]
            withList([double(start), double(end ?? 0)], keys: ["start", end == nil ? nil : "end"]) { range in
                ranges.append(range)
                addRange()
            }
        }
        addRange()
    }

    private func withList(_ entries: [mpv_node], keys: [String?]? = nil, _ read: (mpv_node) -> Void) {
        var values = entries
        var names = keys?.map { $0.flatMap { strdup($0) } } ?? []
        defer { names.forEach { free($0) } }

        names.withUnsafeMutableBufferPointer { fields in
            values.withUnsafeMutableBufferPointer { buffer in
                var list = mpv_node_list(num: Int32(buffer.count), values: buffer.baseAddress, keys: keys == nil ? nil : fields.baseAddress)
                withUnsafeMutablePointer(to: &list) { pointer in
                    var node = mpv_node()
                    node.format = keys == nil ? MPV_FORMAT_NODE_ARRAY : MPV_FORMAT_NODE_MAP
                    node.u.list = pointer
                    read(node)
                }
            }
        }
    }
}
