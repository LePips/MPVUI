import MPVCore
import Testing

@Suite(.tags(.unit, .subtitles))
struct MPVTextSubtitleTimelineTests {

    @Test
    func `snapshots partition overlaps with inclusive starts exclusive ends and gaps`() throws {
        let snapshots = try #require(MPVTextSubtitleTimeline.snapshots(from: .array([
            cue(1, 5, "first"),
            cue(3, 6, "second"),
            cue(8, 8.001, "brief"),
        ])))

        #expect(snapshots.map(\.snapshot.text) == ["first", "first\nsecond", "second", "brief"])
        #expect(snapshots.map(\.startTime) == [.seconds(1), .seconds(3), .seconds(5), .seconds(8)])
        #expect(snapshots.map(\.endTime) == [.seconds(3), .seconds(5), .seconds(6), .milliseconds(8001)])
        #expect(snapshots.first { $0.contains(.seconds(3)) }?.snapshot.text == "first\nsecond")
        #expect(snapshots.first { $0.contains(.seconds(5)) }?.snapshot.text == "second")
        #expect(snapshots.first { $0.contains(.seconds(6)) } == nil)
        #expect(snapshots.first { $0.contains(.seconds(-1)) } == nil)
    }

    @Test
    func `point queries and intervals agree at exact native millisecond boundaries`() throws {
        let cues = MPVNodeValue.array([cue(0, 1.1, "first"), cue(1.1, 1.101, "brief"), cue(2, 3, "last")])
        let snapshots = try #require(MPVTextSubtitleTimeline.snapshots(from: cues))
        let boundary = Duration.milliseconds(1100)
        #expect(snapshots.first?.endTime == boundary)
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: boundary - .nanoseconds(1))?.text == "first")
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: boundary)?.text == "brief")
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: .milliseconds(1101))?.isEmpty == true)

        for time in [Duration.seconds(-1), boundary, .seconds(1.1), .milliseconds(1101), .seconds(2), .seconds(3)] {
            let expected = snapshots.first { $0.contains(time) }?.snapshot ?? TextSubtitleSnapshot()
            #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: time) == expected)
        }
    }

    @Test
    func `point queries floor negative fractions and handle timestamps beyond native limits`() {
        let cues = MPVNodeValue.array([cue(-1.001, -1, "first"), cue(-1, 0, "second")])
        let boundary = Duration.seconds(-1)
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: boundary - .nanoseconds(1))?.text == "first")
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: boundary)?.text == "second")
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: .nanoseconds(-1))?.text == "second")
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: .zero)?.isEmpty == true)
        for seconds in [Int64.min, Int64.max] {
            #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: .seconds(seconds))?.isEmpty == true)
        }
    }

    @Test
    func `point queries handle thousands of overlapping cues with distinct boundaries`() throws {
        let count = 2048
        let cues = MPVNodeValue.array((0 ..< count).map { cue(Double($0), Double($0 + count), String($0)) })
        let snapshot = try #require(MPVTextSubtitleTimeline.snapshot(from: cues, at: .seconds(count - 1)))
        #expect(snapshot.regions.count == count)
        #expect(snapshot.regions.first?.text == "0")
        #expect(snapshot.regions.last?.text == String(count - 1))
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: .seconds(2 * count - 2))?.text == String(count - 1))
    }

    @Test
    func `out of order cues retain decoder region order and WebVTT placement`() throws {
        var webVTT = try #require(cue(2, 5, "top").mapValue)
        webVTT["format"] = .string("webvtt")
        webVTT["settings"] = .string("line:10% position:20%")

        let cues = MPVNodeValue.array([.map(webVTT), cue(1, 5, "bottom")])
        let snapshots = try #require(MPVTextSubtitleTimeline.snapshots(from: cues))

        #expect(snapshots.map(\.snapshot.text) == ["bottom", "top\nbottom"])
        #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: .seconds(2)) == snapshots.last?.snapshot)

        guard case .webVTT = snapshots.last?.snapshot.regions.first?.placement else {
            Issue.record("WebVTT placement was lost")
            return
        }
    }

    @Test
    func `repeated WebVTT settings still resolve direction for each cue`() throws {
        let text = ["Hello", "שלום", "Again"]
        let cues = try MPVNodeValue.array(text.enumerated().map { index, line in
            var fields = try #require(cue(Double(index), Double(index + 2), line).mapValue)
            fields["format"] = .string("webvtt")
            fields["settings"] = .string("line:-1 align:start")
            return .map(fields)
        })
        let snapshots = try #require(MPVTextSubtitleTimeline.snapshots(from: cues))
        #expect(snapshots.count == 4)
        for interval in snapshots {
            let live = MPVTextSubtitleTimeline.snapshot(from: cues, at: interval.startTime)
            #expect(interval.snapshot == live)
        }
    }

    @Test
    func `late overlaps and reordered cues agree with independent point queries`() throws {
        let cues = MPVNodeValue.array([
            cue(0, 1, "same"),
            cue(1, 2, "same"),
            cue(3, 6, "third"),
            cue(4, 7, "fourth"),
            cue(5, 8, "fifth"),
            cue(4, 6, "sixth"),
            cue(1, 3, "last"),
        ])
        let snapshots = try #require(MPVTextSubtitleTimeline.snapshots(from: cues))
        for halfSecond in 0 ... 16 {
            let time = Duration.milliseconds(halfSecond * 500)
            let live = MPVTextSubtitleTimeline.snapshot(from: cues, at: time)
            let timeline = snapshots.first { $0.contains(time) }?.snapshot ?? TextSubtitleSnapshot()
            #expect(live == timeline)
        }
        #expect(snapshots.first { $0.contains(.seconds(5)) }?.snapshot.text == "third\nfourth\nfifth\nsixth")
    }

    @Test
    func `simultaneous starts and ends merge only identical full presentations`() throws {
        var positioned = try #require(cue(3, 4, "C").mapValue)
        positioned["format"] = .string("webvtt")
        positioned["settings"] = .string("line:30%")
        let cues = MPVNodeValue.array([
            cue(2, 4, "A"),
            cue(0, 2, "A"),
            cue(0, 4, "B"),
            cue(0, 2, "C"),
            .map(positioned),
            cue(2, 3, "C"),
        ])
        let snapshots = try #require(MPVTextSubtitleTimeline.snapshots(from: cues))
        #expect(snapshots.map(\.snapshot.text) == ["A\nB\nC", "A\nB\nC"])
        #expect(snapshots.first?.snapshot.regions.last?.placement == .automatic)
        #expect(snapshots.last?.snapshot.regions.last?.placement == .webVTT(MPVTextSubtitleParser.webVTTPlacement(from: "line:30%")))
        #expect(snapshots.map(\.startTime) == [.zero, .seconds(3)])
        #expect(snapshots.map(\.endTime) == [.seconds(3), .seconds(4)])
    }

    @Test
    func `dense overlapping cues match decoder order through repeated simultaneous changes`() throws {
        let cues = MPVNodeValue.array((0 ..< 256).map { index in
            let start = (index * 7) % 31
            return cue(Double(start), Double(start + 1 + index % 9), String(index))
        })
        let snapshots = try #require(MPVTextSubtitleTimeline.snapshots(from: cues))
        for second in 0 ... 40 {
            let time = Duration.seconds(second)
            let expected = MPVTextSubtitleTimeline.snapshot(from: cues, at: time)
            let actual = snapshots.first { $0.contains(time) }?.snapshot ?? TextSubtitleSnapshot()
            #expect(actual == expected)
        }
    }

    @Test
    func `collapsed presentations only retain storage for the displayed intervals`() throws {
        let count = 1024
        let adjacent = MPVNodeValue.array((0 ..< count).map { cue(Double($0), Double($0 + 1), "same") })
        let merged = try #require(MPVTextSubtitleTimeline.snapshots(from: adjacent))
        #expect(merged.count == 1 && merged.capacity < count)
        #expect(merged.first?.endTime == .seconds(count))

        let simultaneous = MPVNodeValue.array(Array(repeating: cue(0, 1, "same"), count: count))
        let overlapping = try #require(MPVTextSubtitleTimeline.snapshots(from: simultaneous))
        #expect(overlapping.count == 1 && overlapping.capacity < count)
        #expect(overlapping.first?.snapshot.regions.count == count)
    }

    @Test
    func `identical adjacent presentations merge but gaps remain`() throws {
        let snapshots = try #require(MPVTextSubtitleTimeline.snapshots(from: .array([
            cue(1, 2, "same"),
            cue(2, 3, "same"),
            cue(4, 5, "same"),
        ])))

        #expect(snapshots.count == 2)
        #expect(snapshots.first?.startTime == .seconds(1))
        #expect(snapshots.first?.endTime == .seconds(3))
    }

    @Test
    func `empty track is distinct from unavailable or malformed data`() {
        #expect(MPVTextSubtitleTimeline.snapshots(from: .array([])) == [])
        #expect(MPVTextSubtitleTimeline.snapshots(from: nil) == nil)
        #expect(MPVTextSubtitleTimeline.snapshot(from: .array([]), at: .zero) == TextSubtitleSnapshot())
        #expect(MPVTextSubtitleTimeline.snapshot(from: nil, at: .zero) == nil)

        for invalid in [
            cue(1, 1, "zero"),
            cue(2, 1, "reversed"),
            cue(.nan, 5, "nan"),
            cue(1, .infinity, "infinite"),
            cue(1, .greatestFiniteMagnitude, "overflow"),
            cue(6, 7, ""),
            .map([:])
        ] {
            let cues = MPVNodeValue.array([cue(1, 5, "valid"), invalid])
            #expect(MPVTextSubtitleTimeline.snapshots(from: cues) == nil)
            #expect(MPVTextSubtitleTimeline.snapshot(from: cues, at: .seconds(2)) == nil)
        }
    }

    private func cue(_ start: Double, _ end: Double, _ text: String) -> MPVNodeValue {
        .map(["start": .double(start), "end": .double(end), "text": .string(text)])
    }
}
