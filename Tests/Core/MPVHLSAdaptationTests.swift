import MPVCore
import Testing

@Suite(.tags(.unit))
struct MPVHLSAdaptationTests {

    @Test
    func hysteresis() {
        var policy = MPVHLSAdaptation()
        let start = ContinuousClock.now
        func step(_ id: Int, _ time: Int, stall: Bool = false, rate: Int64 = 100_000, ahead: Int = 6) -> MPVHLSAdaptation.Selection? {
            policy.select(
                tracks: variants(selected: id),
                state: stall ? .buffering : .playing,
                newCacheStall: stall,
                buffer: .init(bufferedDurationAhead: .seconds(ahead), inputRate: rate),
                playbackRate: 1,
                automaticAudio: true,
                at: start + .seconds(time)
            )
        }
        let firstDrop = step(3, 0, stall: true)
        #expect(firstDrop?.video == 2 && firstDrop?.audio == 5)
        #expect(step(2, 3, stall: true) == nil)
        let secondDrop = step(2, 9, stall: true)
        #expect(secondDrop?.video == 1 && secondDrop?.audio == 4)
        #expect(step(1, 20) == nil)
        #expect(step(1, 37, rate: 100, ahead: 1) == nil)
        #expect(step(1, 40) == nil)
        #expect(step(1, 59, rate: 0) == nil)
        let recovery = step(1, 60, rate: 0)
        #expect(recovery?.video == 2 && recovery?.audio == 5)
    }

    @Test
    func `only ambiguity at the closest compatible rate prevents a switch`() {
        func selection(_ tracks: [MPVMediaTrack]) -> MPVHLSAdaptation.Selection? {
            var policy = MPVHLSAdaptation()
            return policy.select(
                tracks: tracks,
                state: .buffering,
                newCacheStall: true,
                buffer: .empty,
                playbackRate: 1,
                automaticAudio: true
            )
        }

        let tracks = variants(selected: 3)
        let extras: [MPVMediaTrack] = [
            .init(id: 4, type: .video, codec: "hevc", hlsBitrate: 250_000),
            .init(id: 5, type: .video, codec: "h264", isExternal: true, hlsBitrate: 250_000),
            .init(id: 6, type: .video, codec: "h264", isStillImage: true, hlsBitrate: 250_000),
            .init(id: 7, type: .audio, language: "fr", codec: "aac", isCommentary: true, hlsBitrate: 200_000),
        ]
        let unambiguous = [tracks[0]] + tracks + extras
        let step = selection(unambiguous)
        #expect(step?.video == 2 && step?.audio == 5)
        #expect(selection(Array(unambiguous.reversed())) == step)
        #expect(selection(unambiguous + [tracks[2]]) == nil)
        #expect(selection(unambiguous + [.init(id: 1, type: .subtitle, isSelected: true, hlsBitrate: 300_000)]) == nil)
        #expect(selection(tracks.filter { $0.mpvID != 5 }) == nil)
    }

    @Test
    func `pinned and ambiguous audio`() {
        let tracks = variants(selected: 2)
        for auto in [true, false] {
            var policy = MPVHLSAdaptation()
            let result = policy.select(
                tracks: auto ? tracks + [tracks[1]] : tracks,
                state: .buffering,
                newCacheStall: true,
                buffer: .empty,
                playbackRate: 1,
                automaticAudio: auto
            )
            #expect(result == nil)
        }
    }

    private func variants(selected: Int) -> [MPVMediaTrack] {
        [1, 2, 3].flatMap { id in
            let bitrate = Int64(id * 100_000)
            return [
                MPVMediaTrack(id: id, type: .video, codec: "h264", isSelected: id == selected, hlsBitrate: bitrate),
                MPVMediaTrack(id: id + 3, type: .audio, language: "fr", codec: "aac", isSelected: id == selected, hlsBitrate: bitrate),
            ]
        }
    }
}
