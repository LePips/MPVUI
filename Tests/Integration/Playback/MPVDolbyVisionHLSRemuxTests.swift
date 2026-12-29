import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration, .dolbyVision), .serialized)
struct MPVDolbyVisionHLSRemuxTests {

    @Test(arguments: [
        ("p5-hls", "dvhe", 9, true),
        ("p5-hls", "dvhe", 8, false),
        ("p5-hls", "dvh1", 9, false),
        ("p5-hls", "hvc1", 3, false),
        ("p81-hls", "hvc1", 8, false),
        ("p84", "hvc1", 9, false),
    ])
    func `Dolby Vision remux stores complete parameter sets in the init segment and preserves every RPU`(
        variant: String,
        inputTag: String,
        level: Int,
        emptyConfiguration: Bool
    ) async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }

        let profile5 = variant == "p5-hls"
        let hlg = variant == "p84"
        let (bytes, units) = try inBandFixture(variant: variant, inputTag: inputTag, level: level, emptyConfiguration: emptyConfiguration)
        let source = files.url.appendingPathComponent("in-band.mp4")
        try bytes.write(to: source)
        let playlist = files.url.appendingPathComponent("media.m3u8")
        let packager = MPVMediaPackager()
        packager.start(source: source, playlist: playlist, startTime: .zero, options: .init())

        var finished = false
        for await update in packager.updates {
            switch update {
            case let .prepared(info):
                #expect(info.preparationPlan.method == .remuxing)
                #expect(!info.requiresForeground)
                #expect(info.dolbyVisionProfile == (profile5 ? 5 : 8))
                #expect(info.dolbyVisionLevel == level)
                #expect(info.videoRange == (hlg ? "HLG" : "PQ"))
                guard info.videoCopied else {
                    await packager.stop()
                    return
                }

                packager.setPaused(false)

            case let .failed(message):
                Issue.record("Dolby Vision packaging failed with \(message)")

            case .finished:
                finished = true
            }
        }
        try #require(finished)

        let header = try Data(contentsOf: files.url.appendingPathComponent("init.mp4"))
        let entry = try box(profile5 ? "dvh1" : "hvc1", in: header)
        let config = try box("hvcC", in: header)
        let record = profile5 ? "dvcC" : "dvvC"
        let dolby = try box(record, in: header)
        let color = try box("colr", in: header)
        let originalDolby = try box(record, in: bytes)
        #expect(entry.contains(config.lowerBound) && entry.contains(dolby.lowerBound))
        #expect(header[dolby].prefix(5) == bytes[originalDolby].prefix(5))
        let values: [UInt8] = profile5 ? [0, 2, 0, 2, 0, 2] : [0, 9, 0, hlg ? 18 : 16, 0, 9]
        #expect(header[color].prefix(10) == Data("nclx".utf8) + Data(values))
        try #require(config.count > 23 && header[config.lowerBound + 22] == 3)

        var arrays = Data()
        for type in UInt8(32) ... UInt8(34) {
            let unit = try #require(units.first { bytes[$0.lowerBound] >> 1 == type })
            arrays.append(contentsOf: [0x80 | type, 0, 1]) // Complete array with one NAL unit.
            withUnsafeBytes(of: UInt16(unit.count).bigEndian) { arrays.append(contentsOf: $0) }
            arrays.append(bytes[unit])
        }
        #expect(header[config].dropFirst(23) == arrays)

        // The generated input has one video track. Removing only VPS, SPS and PPS
        // leaves the exact expected sample bytes, including all RPU and SEI units.
        var expected = Data()
        var rpus = 0
        for unit in units {
            let type = bytes[unit.lowerBound] >> 1
            if (32 ... 34).contains(type) {
                continue
            }
            if type == 62 {
                rpus += 1
            }
            expected.append(bytes[(unit.lowerBound - 4) ..< unit.upperBound])
        }
        #expect(rpus > 1)
        let media = try String(contentsOf: playlist, encoding: .utf8)
        var actual = Data()
        for line in media.split(separator: "\n") where line.hasSuffix(".m4s") {
            let fragment = try Data(contentsOf: files.url.appendingPathComponent(String(line)))
            let payload = try box("mdat", in: fragment)
            actual.append(fragment[payload])
        }
        #expect(actual == expected)
    }

    @Test
    func `a missing first RPU prevents in-band Profile 5 remux`() async throws {
        let (fixture, units) = try inBandFixture()
        var bytes = fixture
        let rpu = try #require(units.first { bytes[$0.lowerBound] >> 1 == 62 })
        bytes[rpu.lowerBound] = 61 << 1 // Unknown NAL type, same packet size and intact coded picture.
        let plan = try await inspect(bytes)
        #expect(plan.method == .videoTranscoding)
        #expect(plan.requiresForeground)
    }

    @Test
    func `complete Profile 5 configuration permits absent but not conflicting in-band parameter sets`() async throws {
        let (fixture, units) = try inBandFixture(inputTag: "dvh1", emptyConfiguration: false)
        var bytes = fixture
        let parameters = units.filter { (32 ... 34).contains(fixture[$0.lowerBound] >> 1) }
        let first = try #require(parameters.first)
        bytes[first.lowerBound + 1] = 2 // A different NAL header than the one declared in hvcC.
        #expect(try await inspect(bytes).method == .videoTranscoding)

        // Replace all parameter sets with same-length HEVC filler units. The decoder
        // now gets the parameters exclusively from the sample description.
        for unit in parameters {
            try #require(unit.count >= 3)
            let filler: [UInt8] = [38 << 1, 1] + Array(repeating: UInt8.max, count: unit.count - 3) + [0x80]
            bytes.replaceSubrange(unit, with: filler)
        }
        #expect(try await inspect(bytes).method == .remuxing)
    }

    @Test(arguments: [true, false])
    func `higher Profile 8 levels require a configured and compatible HDR base`(emptyConfiguration: Bool) async throws {
        var bytes = try inBandFixture(variant: "p84", inputTag: "hvc1", emptyConfiguration: emptyConfiguration).0
        if !emptyConfiguration {
            let dolby = try box("dvvC", in: bytes)
            bytes[dolby.lowerBound + 4] = 1 << 4 // Claim HDR10 compatibility for an HLG picture.
        }
        #expect(try await inspect(bytes).method == .videoTranscoding)
    }

    @Test
    func `a changed Profile 8 parameter set requests fallback before writing an incompatible fragment`() async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let (fixture, units) = try inBandFixture(variant: "p81-hls", inputTag: "hvc1", emptyConfiguration: false)
        var bytes = fixture
        let repeated = try #require(units.filter { fixture[$0.lowerBound] >> 1 == 34 }.dropFirst().first)
        bytes[repeated.lowerBound + 1] = 2
        let source = files.url.appendingPathComponent("changed-pps.mp4")
        try bytes.write(to: source)
        let packager = MPVMediaPackager()
        packager.start(source: source, playlist: files.url.appendingPathComponent("media.m3u8"), startTime: .zero, options: .init())

        var failure: String?
        for await update in packager.updates {
            switch update {
            case let .prepared(info):
                #expect(info.isHighLevelDolbyVisionRemux)
                packager.setPaused(false)

            case let .failed(message):
                failure = message

            case .finished:
                Issue.record("A changed PPS was silently dropped")
            }
        }
        #expect(failure?.hasPrefix("Dolby Vision configuration changed") == true)
    }

    #if os(macOS)
    @MainActor
    @Test
    func `a receiver rejecting Level 9 retries in SDR at the paused source position`() async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let source = files.url.appendingPathComponent("in-band.mp4")
        try inBandFixture().0.write(to: source)
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "sid": "no", "user-agent": "MPVUI Tests"],
            automaticallyPlays: false,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        try await fixture.loadPaused(source)
        let playback = fixture.player.externalPlayback
        playback.systemPlayer.allowsExternalPlayback = false
        let layer = AVPlayerLayer(player: playback.systemPlayer)
        layer.frame = fixture.surface.bounds
        fixture.surface.layer?.addSublayer(layer)
        defer { layer.removeFromSuperlayer() }
        playback.allowsUnencryptedLocalStreaming = true
        try await playback.start()
        try #require(playback.preparationPlan?.method == .remuxing)
        let original = try #require(playback.systemPlayer.currentItem)
        let rejection = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.noCompatibleAlternatesForExternalDisplay.rawValue)
        func rejectOriginal() {
            NotificationCenter.default.post(
                name: AVPlayerItem.failedToPlayToEndTimeNotification,
                object: original,
                userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: rejection]
            )
        }
        rejectOriginal()
        try await eventually("the replacement item is ready", timeout: .seconds(20)) {
            try #require(playback.lastError == nil)
            return playback.isPrepared && playback.preparationPlan?.method == .videoTranscoding
        }
        let replacement = try #require(playback.systemPlayer.currentItem)
        #expect(replacement !== original)
        #expect(fixture.player.isPaused)
        #expect(abs(fixture.player.position.seconds - 1) < 0.2)
        #expect(playback.allowsUnencryptedLocalStreaming)
        rejectOriginal()
        await Task.yield()
        #expect(playback.systemPlayer.currentItem === replacement)
        #expect(playback.lastError == nil)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: replacement)
        try await eventually("a failed replacement hands back to local playback") {
            !playback.controlsPlayback && playback.systemPlayer.currentItem == nil && playback.lastError != nil
        }
    }
    #endif

    private func inspect(_ bytes: Data) async throws -> MPVExternalPlaybackPlan {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let source = files.url.appendingPathComponent("probe.mp4")
        try bytes.write(to: source)
        return try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: .init())
    }

    // The generated file already repeats its VPS, SPS and PPS at each keyframe.
    // Optionally turn the hvcC arrays into a free box so no sample or chunk offsets move.
    private func inBandFixture(
        variant: String = "p5-hls",
        inputTag: String = "dvhe",
        level: Int = 9,
        emptyConfiguration: Bool = true
    ) throws -> (Data, [Range<Int>]) {
        var bytes = try Data(contentsOf: TestPaths.testMedia("dolby-vision-\(variant).mp4"))
        let entry = try box("dvh1", in: bytes)
        let config = try box("hvcC", in: bytes)
        let dolby = try box(variant == "p5-hls" ? "dvcC" : "dvvC", in: bytes)
        try #require(config.count >= 31 && dolby.count >= 5)
        bytes.replaceSubrange((entry.lowerBound - 4) ..< entry.lowerBound, with: inputTag.utf8)
        bytes[dolby.lowerBound + 3] = (UInt8(level) << 3) | (bytes[dolby.lowerBound + 3] & 7)
        if emptyConfiguration {
            bytes.replaceSubrange((config.lowerBound - 8) ..< (config.lowerBound - 4), with: [0, 0, 0, 31])
            bytes[config.lowerBound + 22] = 0
            let free = config.lowerBound + 23
            withUnsafeBytes(of: UInt32(config.count - 23).bigEndian) { bytes.replaceSubrange(free ..< (free + 4), with: $0) }
            bytes.replaceSubrange((free + 4) ..< (free + 8), with: "free".utf8)
        }

        let media = try box("mdat", in: bytes)
        var offset = media.lowerBound
        var units: [Range<Int>] = []
        while offset < media.upperBound {
            try #require(media.upperBound - offset >= 4)
            let size = word(bytes, at: offset)
            offset += 4
            try #require(size >= 2 && size <= media.upperBound - offset)
            units.append(offset ..< (offset + size))
            offset += size
        }
        return (bytes, units)
    }

    private func box(_ name: String, in bytes: Data) throws -> Range<Int> {
        let type = try #require(bytes.range(of: Data(name.utf8), options: .backwards))
        try #require(type.lowerBound >= 4)
        let start = type.lowerBound - 4
        let size = word(bytes, at: start)
        try #require(size >= 8 && size <= bytes.count - start)
        return type.upperBound ..< (start + size)
    }

    private func word(_ bytes: Data, at offset: Int) -> Int {
        bytes[offset ..< (offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
    }
}
