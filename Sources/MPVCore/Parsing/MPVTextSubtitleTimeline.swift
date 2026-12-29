import CMPV

/// Builds complete presentations from native cue boundaries without sampling
/// time, which would miss short cues and cues containing a seek destination.
package enum MPVTextSubtitleTimeline {

    /// Scans cues in decoder order, keeping only the regions visible at one timestamp.
    package static func snapshot(from node: MPVNodeValue?, at timestamp: Duration) -> TextSubtitleSnapshot? {
        guard let values = node?.arrayValue else { return nil }

        let instant = millisecond(containing: timestamp)
        var regions: [TextSubtitleRegion] = []
        for value in values {
            guard let cue = MPVTextSubtitleParser.Cue(value), let range = cue.millisecondRange else { return nil }

            if let instant, range.contains(instant) {
                regions.append(cue.region())
            }
        }

        return TextSubtitleSnapshot(regions: regions)
    }

    package static func snapshots(from node: MPVNodeValue?) -> [TimedTextSubtitleSnapshot]? {
        guard let values = node?.arrayValue else {
            return nil
        }

        var cues: [(range: Range<Int64>, region: TextSubtitleRegion)] = []
        cues.reserveCapacity(values.count)
        var settings = MPVTextSubtitleParser.TimelineSettings()
        var ordered = true
        for value in values {
            guard let cue = MPVTextSubtitleParser.Cue(value), let range = cue.millisecondRange else { return nil }

            let region = settings.region(for: cue)
            if let previous = cues.last {
                // Consecutive decoder entries have no other region between
                // them in presentation order, even if a later cue overlaps.
                if previous.range.upperBound == range.lowerBound, previous.region == region {
                    cues[cues.count - 1].range = previous.range.lowerBound ..< range.upperBound
                    continue
                }
                if previous.range.upperBound > range.lowerBound {
                    ordered = false
                }
            }
            cues.append((range, region))
        }

        // Most subtitles arrive in presentation order with no overlap.
        // They need neither a sorted list of boundaries nor an active set.
        if ordered {
            return cues.map { cue in
                TimedTextSubtitleSnapshot(
                    startTime: .milliseconds(cue.range.lowerBound),
                    endTime: .milliseconds(cue.range.upperBound),
                    snapshot: TextSubtitleSnapshot(regions: [cue.region])
                )
            }
        }

        struct Boundary {

            let time: Int64
            let cue: Int
        }

        var boundaries: [Boundary] = []
        boundaries.reserveCapacity(cues.count * 2)
        for (index, cue) in cues.enumerated() {
            boundaries.append(Boundary(time: cue.range.lowerBound, cue: index))
            boundaries.append(Boundary(time: cue.range.upperBound, cue: index))
        }

        // Stable sorting keeps simultaneous changes in decoder order. Merge them
        // into the active indices instead of sorting all visible cues every time.
        boundaries.sort { $0.time < $1.time }

        var active: [Int] = []
        var nextActive: [Int] = []
        var result: [TimedTextSubtitleSnapshot] = []
        var index = 0

        while index < boundaries.count {
            let start = boundaries[index].time
            nextActive.removeAll(keepingCapacity: true)
            var remaining = active[...]

            repeat {
                let cue = boundaries[index].cue
                while let first = remaining.first, first < cue {
                    nextActive.append(remaining.removeFirst())
                }
                // Each cue has two distinct boundaries. An already active cue ends here.
                if remaining.first == cue {
                    remaining.removeFirst()
                } else {
                    nextActive.append(cue)
                }

                index += 1
            } while index < boundaries.count && boundaries[index].time == start

            nextActive.append(contentsOf: remaining)
            swap(&active, &nextActive)

            guard index < boundaries.count,
                  !active.isEmpty
            else {
                continue
            }

            let startTime = Duration.milliseconds(start)
            let endTime = Duration.milliseconds(boundaries[index].time)
            if let last = result.last, last.endTime == startTime,
               active.count == last.snapshot.regions.count,
               active.elementsEqual(last.snapshot.regions, by: { cues[$0].region == $1 })
            {
                result[result.count - 1] = TimedTextSubtitleSnapshot(startTime: last.startTime, endTime: endTime, snapshot: last.snapshot)
            } else {
                let snapshot = TextSubtitleSnapshot(regions: active.map { cues[$0].region })
                result.append(TimedTextSubtitleSnapshot(startTime: startTime, endTime: endTime, snapshot: snapshot))
            }
        }

        return result
    }

    static func copyReply(_ node: mpv_node, at timestamp: Duration?) -> MPVNodeValue {
        guard let timestamp else { return MPVNodeValue(copying: node) }
        guard let cues = node.borrowedArray else { return .none }

        // Even invisible cues must be valid. Copy only the matching maps
        // before the next mpv event invalidates the reply.
        let instant = millisecond(containing: timestamp)
        var matches: [MPVNodeValue] = []
        for cue in cues {
            guard let text = cue.field("text")?.borrowedString, text.pointee != 0,
                  let range = MPVTextSubtitleParser.Cue.millisecondRange(
                      start: cue.field("start")?.scalar.doubleValue,
                      end: cue.field("end")?.scalar.doubleValue
                  ) else { return .none }

            if let instant, range.contains(instant) {
                matches.append(MPVNodeValue(copying: cue))
            }
        }
        return .array(matches)
    }

    // Cue boundaries are integral milliseconds. Floor the query once, including
    // negative fractions. An out-of-range timestamp cannot match any valid cue.
    private static func millisecond(containing time: Duration) -> Int64? {
        let (seconds, attoseconds) = time.components
        let unit: Int64 = 1_000_000_000_000_000
        let fraction = attoseconds / unit - (attoseconds % unit < 0 ? 1 : 0)
        return Int64(exactly: Int128(seconds) * 1000 + Int128(fraction))
    }
}
