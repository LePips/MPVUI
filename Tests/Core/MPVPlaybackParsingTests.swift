import CMPV
import Foundation
import MPVCore
import Testing

@Suite(.tags(.unit))
struct MPVPlaybackParsingTests {

    @Test
    func `track source indices are independent of selection IDs and retain accessibility dispositions`() {
        let values = MPVSession.parseTracks(
            .array(
                [
                    .map(
                        [
                            "id": .integer(7),
                            "type": .string("audio"),
                            "ff-index": .integer(2),
                            "src-id": .integer(257),
                            "hearing-impaired": .bool(true),
                            "visual-impaired": .bool(true),
                            "commentary": .bool(true)
                        ]
                    ),
                    .map(["id": .integer(1), "type": .string("sub"), "ff-index": .integer(-1), "src-id": .integer(-1)]),
                    .map(
                        [
                            "id": .integer(2),
                            "type": .string("sub"),
                            "external": .bool(true),
                            "external-filename": .string("/tmp/captions.srt"),
                            "ff-index": .integer(0)
                        ]
                    )
                ]
            )
        )

        #expect(values.count == 3)
        #expect(values[0].mpvID == 7 && values[0].sourceStreamIndex == 2 && values[0].sourceID == 257)
        #expect(values[0].isHearingImpaired && values[0].isVisualImpaired && values[0].isCommentary)
        #expect(values[1].sourceStreamIndex == nil && values[1].sourceID == nil)
        #expect(!values[1].isHearingImpaired && !values[1].isVisualImpaired && !values[1].isCommentary)
        #expect(values[2].externalURL == URL(fileURLWithPath: "/tmp/captions.srt") && values[2].sourceStreamIndex == 0)
    }

    @Test(arguments: ["subrip", "SRT", "webvtt", "webvtt-webm", "ttml", "mov_text", "text"])
    func `query formats also support live semantic text`(codec: String) {
        let capabilities = MPVMediaTrack(id: 1, type: .subtitle, codec: codec).subtitleCapabilities

        #expect(capabilities?.supportsTimelineQueries == true)
        #expect(capabilities?.supportsLiveText == true)
        #expect(capabilities?.requiresNativeComposition == false)
    }

    @Test
    func `legacy text queries and native subtitle composition remain distinct`() {
        let legacy = MPVMediaTrack(id: 1, type: .subtitle, codec: "microdvd")

        #expect(legacy.subtitleCapabilities?.supportsLiveText == true)
        #expect(legacy.subtitleCapabilities?.supportsTimelineQueries == false)
        #expect(!legacy.requiresSubtitleRenderer)

        for codec in ["ass", "ssa", "hdmv_pgs_subtitle", "dvd_subtitle", "unknown"] {
            let track = MPVMediaTrack(id: 1, type: .subtitle, codec: codec)

            #expect(track.requiresSubtitleRenderer)
            #expect(track.subtitleCapabilities?.supportsLiveText == false)
            #expect(track.subtitleCapabilities?.supportsTimelineQueries == false)
        }
        let audio = MPVMediaTrack(id: 1, type: .audio, codec: "aac")

        #expect(audio.subtitleCapabilities == nil && !audio.requiresSubtitleRenderer)
    }

    @Test
    func `display suspension composes with user playback intent`() {
        #expect(MPVSession.pauseValue(playing: true, heldForDisplay: true) == "yes")
        #expect(MPVSession.pauseValue(playing: false, heldForDisplay: true) == "yes")
        #expect(MPVSession.pauseValue(playing: false, heldForDisplay: false) == "yes")
        #expect(MPVSession.pauseValue(playing: true, heldForDisplay: false) == "no")
    }

    @Test
    func `duration conversion preserves fractional and negative seconds`() {
        #expect(Duration(mpvSeconds: 1.25) == .milliseconds(1250))
        #expect(Duration(mpvSeconds: -0.5) == .milliseconds(-500))
        #expect(Duration.seconds(2.75).seconds == 2.75)
        #expect(Duration(mpvSeconds: .nan) == nil)
        #expect(Duration(mpvSeconds: .infinity) == nil)
    }

    @Test
    func `track parsing keeps cross type identities distinct`() {
        let tracks = MPVSession.parseTracks(
            .array([
                .map([
                    "id": .integer(1),
                    "type": .string("video"),
                    "codec": .string("hevc"),
                    "selected": .bool(true),
                ]),
                .map([
                    "id": .integer(1),
                    "type": .string("audio"),
                    "lang": .string("eng"),
                    "selected": .bool(true),
                ]),
            ])
        )

        #expect(tracks.count == 2)
        #expect(tracks[0].mpvID == 1)
        #expect(tracks[1].mpvID == 1)
        #expect(tracks[0].id != tracks[1].id)
        #expect(tracks[0].codec == "hevc")
        #expect(tracks[1].language == "eng")
        #expect(tracks[0].isSelected)
        #expect(tracks[1].isSelected)
    }

    @Test
    func `external tracks use the first descriptor matching both type and playback path`() throws {
        let local = URL(fileURLWithPath: "/tmp/extra tracks.mkv")
        let remote = try #require(URL(string: "https://example.org/captions.vtt?lang=fr"))
        var external: [MPVSession.ExternalTrack] = [
            .init(descriptor: .init(url: local, type: .subtitle, clientID: "first", title: "Captions")),
            .init(descriptor: .init(url: local, type: .audio, clientID: "audio")),
            .init(descriptor: .init(url: remote, type: .subtitle, clientID: "remote", language: "fr")),
            .init(descriptor: .init(url: local, type: .subtitle, clientID: "duplicate")),
        ]

        func track(_ id: Int64, _ type: String, _ path: String) -> MPVNodeValue {
            .map([
                "id": .integer(id),
                "type": .string(type),
                "external": .bool(true),
                "external-filename": .string(path),
                "title": .string("Native"),
                "lang": .string("en"),
            ])
        }

        let values = [
            track(1, "sub", remote.absoluteString),
            track(1, "audio", local.path),
            track(2, "sub", local.path),
            track(3, "sub", "/tmp/other.vtt"),
        ]
        let original = MPVSession.parseTrackList(values, externalTracks: external).tracks
        #expect(original.map(\.clientID) == ["remote", "audio", "first", nil])
        #expect(original.map(\.externalURL) == [remote, local, local, URL(fileURLWithPath: "/tmp/other.vtt")])
        #expect(original.map(\.title) == ["Native", "Native", "Captions", "Native"])
        #expect(original.map(\.language) == ["fr", "en", "en", "en"])

        let repeated = MPVSession.parseTrackList(values, externalTracks: external, reusing: original).tracks
        let reused = original.withUnsafeBufferPointer { prior in
            repeated.withUnsafeBufferPointer { $0.baseAddress == prior.baseAddress }
        }
        #expect(reused)

        external.swapAt(0, 3)
        let changed = MPVSession.parseTrackList(values, externalTracks: external, reusing: original).tracks
        #expect(changed.map(\.clientID) == ["remote", "audio", "duplicate", nil])
        #expect(original.map(\.clientID) == ["remote", "audio", "first", nil])
    }

    @Test
    func `unchanged track projections reuse storage without losing native metadata changes`() {
        func video(_ profile: Int64) -> MPVNodeValue {
            .map([
                "type": .string("video"),
                "id": .integer(1),
                "selected": .bool(true),
                "dolby-vision-profile": .integer(profile),
            ])
        }
        let audio = MPVNodeValue.map(["type": .string("audio"), "id": .integer(1)])
        let original = MPVSession.parseTrackList([video(5), audio])
        let updated = MPVSession.parseTrackList([video(8), .none, audio], reusing: original.tracks)
        let reused = original.tracks.withUnsafeBufferPointer { prior in
            updated.tracks.withUnsafeBufferPointer { $0.baseAddress == prior.baseAddress }
        }
        #expect(reused && updated.video == video(8))
        let selected = MPVNodeValue.map(["type": .string("audio"), "id": .integer(1), "selected": .bool(true)])
        let changed = MPVSession.parseTrackList([video(8), selected], reusing: updated.tracks)
        #expect(changed.audio == selected && changed.tracks.last?.isSelected == true)
        #expect(original.tracks.last?.isSelected == false)
        #expect(MPVSession.parseTrackList([], reusing: changed.tracks).tracks.isEmpty)
    }

    @Test
    func `main tracks supply current codecs and Dolby Vision metadata ahead of lavfi inputs`() {
        let video = MPVNodeValue.map([
            "id": .integer(2),
            "type": .string("video"),
            "codec": .string("hevc"),
            "selected": .bool(true),
            "main-selection": .integer(0),
            "dolby-vision-profile": .integer(8),
        ])
        let audio = MPVNodeValue.map([
            "id": .integer(2),
            "type": .string("audio"),
            "codec": .string("opus"),
            "selected": .bool(true),
            "main-selection": .integer(0),
        ])
        let inputs: [MPVNodeValue] = [
            .map(["id": .integer(1), "type": .string("video"), "selected": .bool(true), "codec": .string("h264")]),
            .map(["id": .integer(1), "type": .string("audio"), "selected": .bool(true), "codec": .string("aac")]),
        ]

        for list in [inputs + [video, audio], [audio, video] + inputs] {
            let result = MPVSession.parseTrackList(list)
            #expect(result.tracks.count == 4)
            #expect(result.video?.mapValue?["codec"] == .string("hevc"))
            #expect(result.audio?.mapValue?["codec"] == .string("opus"))
            #expect(MPVVideoSignalParser.parse(nil, track: result.video).dolbyVisionProfile == 8)
        }
    }

    @Test
    func `lavfi uses the first selected input of each type and disabled tracks stay absent`() {
        let inactive: [MPVNodeValue] = [
            .map(["id": .integer(1), "type": .string("video"), "selected": .bool(false)]),
            .map(["id": .integer(1), "type": .string("audio"), "selected": .bool(false)]),
            .map(["id": .integer(1), "type": .string("sub"), "selected": .bool(true), "main-selection": .integer(0)]),
        ]
        let disabled = MPVSession.parseTrackList(inactive)
        #expect(disabled.video == nil && disabled.audio == nil)

        let inputs: [MPVNodeValue] = [
            .map(["id": .integer(2), "type": .string("video"), "selected": .bool(true)]),
            .map(["id": .integer(2), "type": .string("audio"), "selected": .bool(true)]),
            .map(["id": .integer(3), "type": .string("video"), "selected": .bool(true), "codec": .string("av1")]),
            .map(["id": .integer(3), "type": .string("audio"), "selected": .bool(true), "codec": .string("aac")]),
        ]
        let result = MPVSession.parseTrackList(inactive + inputs)
        #expect(result.video == inputs[0])
        #expect(result.audio == inputs[1])
    }

    @Test
    func `chapter parsing uses next chapter as end time`() {
        let chapters = MPVSession.parseChapters(
            .array([
                .map(["title": .string("Opening"), "time": .double(0)]),
                .map(["title": .string("Feature"), "time": .double(30)]),
            ])
        )

        #expect(chapters.count == 2)
        #expect(chapters[0].endTime == .seconds(30))
        #expect(chapters[1].endTime == nil)
    }

    @Test
    func `chapter boundaries skip malformed times without changing identities or order`() {
        let chapters = MPVSession.parseChapters(.array([
            .map(["title": .string("Opening"), "time": .double(0)]),
            .none,
            .map(["title": .string("Unknown time")]),
            .map(["time": .double(.nan)]),
            .map(["title": .string("Feature"), "time": .double(30)]),
            .map(["time": .double(.infinity)]),
        ]))

        #expect(chapters.map(\.id) == [0, 2, 3, 4, 5])
        #expect(chapters.map(\.startTime) == [.zero, .zero, .zero, .seconds(30), .zero])
        #expect(chapters.map(\.endTime) == [.seconds(30), .seconds(30), .seconds(30), nil, nil])
        #expect(chapters[0].title == "Opening")
        #expect(chapters[3].title == "Feature")
    }

    @Test
    func `large chapter tables retain every boundary`() {
        let count = 10000

        let chapters = MPVSession.parseChapters(.array((0 ..< count).map {
            .map(["time": .double(Double($0))])
        }))

        #expect(chapters.count == count)

        for (index, chapter) in chapters.enumerated() {
            #expect(chapter.id == index)
            #expect(chapter.startTime == .seconds(index))
            #expect(chapter.endTime == (index + 1 < count ? .seconds(index + 1) : nil))
        }
    }

    @Test
    func `metadata parsing copies string values`() {
        let metadata = MPVSession.parseMetadata(
            .map([
                "title": .string("Example"),
                "track": .integer(3),
            ])
        )

        #expect(metadata == ["title": "Example"])
    }
}
