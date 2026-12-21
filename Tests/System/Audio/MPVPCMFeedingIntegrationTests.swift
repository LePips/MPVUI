#if os(macOS) || os(iOS) || os(tvOS)
import AVFoundation
#if os(macOS)
import CoreAudio
#else
import MediaPlayer
#endif
import Foundation
@testable import MPVUI
import Testing

@Suite(.tags(.system), .serialized, .enabled(if:
    ProcessInfo.processInfo.environment["MPVUI_RUN_NATIVE_AUDIO_TESTS"] == "1"
))
@MainActor
struct MPVPCMFeedingIntegrationTests {

    private var usesAirPlay: Bool {
        get throws {
            #if os(macOS)
            try AudioHardwareSystem.shared.defaultOutputDevice?.transportType == kAudioDeviceTransportTypeAirPlay
            #else
            AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
            #endif
        }
    }

    @Test(arguments: ["no", "yes"])
    func `PCM resumes after a paused load with either stream silence setting`(_ silence: String) async throws {
        let audio = try NativeAudioSession(options: ["audio-stream-silence": silence])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
        try #require(audio.string("current-ao") == "avfoundation")
        try await audio.wait("the paused PCM output has started") { audio.playbackRestarts > 0 && audio.string("pause") == "yes" }
        try audio.set("pause", "no")
        let airPlay = try usesAirPlay
        try await audio.wait("PCM advances after paused load with audio-stream-silence=\(silence)", timeout: airPlay ? 18 : 3) {
            audio.number("audio-pts") > 0.3
        }
    }

    @Test
    func `pcm route reload during final drain`() async throws {
        let audio = try NativeAudioSession()
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"))
        try await audio.wait("final second of PCM is queued for playback") {
            audio.logs.contains("audio draining") && audio.number("audio-pts") >= 5
        }
        let position = audio.number("audio-pts")
        let remaining = audio.number("duration") - position
        try #require(remaining > 0.65 && remaining <= 1.05)
        let opens = audio.outputOpens
        let start = ContinuousClock.now
        try audio.command(["ao-reload"])
        try await audio.wait("the reopened audio output resumes from the renderer's position") {
            audio.outputOpens > opens
                && audio.string("current-ao") == "avfoundation"
                && audio.number("audio-pts") >= position - 0.1
        }
        #expect(audio.number("audio-pts") < position + 0.3)
        // A new wireless renderer may need to prime even this subsecond tail.
        // Time its playback from the first actual advance on that output.
        let airPlay = try usesAirPlay
        try await audio.wait("the reopened renderer begins the queued tail", timeout: airPlay ? 18 : 3) {
            audio.number("audio-pts") >= position + 0.1
        }
        let first = audio.number("audio-pts")
        let playing = ContinuousClock.now
        try #require(first < position + 0.3)
        try await audio.wait("the reopened output plays the last 150ms", timeout: 1.5) {
            !audio.eof && audio.number("audio-pts") >= 5.85
        }
        #expect(abs(audio.number("audio-pts") - first - playing.duration(to: .now).seconds) < 0.2)
        try await audio.wait("natural EOF after reopening in the drain", timeout: airPlay ? 8 : 2) { audio.eof }
        #expect(start.duration(to: .now).seconds >= remaining - 0.15)
    }

    @Test
    func `pcm route reload preserves pending paused seek`() async throws {
        let audio = try NativeAudioSession()
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
        audio.drainEvents()
        let opens = audio.outputOpens
        try #require(opens > 0)
        // Execute both commands during the same mpv command-list dispatch.
        // The seek is still queued when ao-reload issues its refresh seek.
        try audio.commandString("seek 4.25 absolute+exact; ao-reload")
        try await audio.wait("reopened output keeps the pending user seek") {
            audio.outputOpens > opens
                && audio.string("current-ao") == "avfoundation" && audio.string("pause") == "yes"
                && abs(audio.number("time-pos") - 4.25) < 0.12
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(audio.string("pause") == "yes")
        #expect(abs(audio.number("time-pos") - 4.25) < 0.12)
        try audio.set("pause", "no")
        let airPlay = try usesAirPlay
        try await audio.wait("audio advances from the user's paused destination", timeout: airPlay ? 18 : 2) {
            audio.number("audio-pts") > 4.45 && audio.number("audio-pts") < 4.7
        }
        let playing = ContinuousClock.now
        let first = audio.number("audio-pts")
        try await audio.wait("the remaining PCM plays through its final packet", timeout: 2) {
            !audio.eof && audio.number("audio-pts") >= 5.85
        }
        #expect(abs(audio.number("audio-pts") - first - playing.duration(to: .now).seconds) < 0.2)
        try await audio.wait("reopened PCM reaches EOF", timeout: airPlay ? 8 : 3) { audio.eof }
    }

    @Test
    func `gapless PCM drains both short tracks before going idle`() async throws {
        let audio = try NativeAudioSession(options: ["gapless-audio": "yes"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-flac-gapless.m3u"), resume: false)
        try #require(audio.string("current-ao") == "avfoundation")
        try #require(audio.number("playlist-count") == 2)
        try await audio.wait("the short track has decoded to EOF while paused") { audio.logs.contains("audio draining") }
        try await Task.sleep(for: .milliseconds(150))
        try #require(
            audio.string("pause") == "yes" && audio.number("playlist-pos") == 0,
            "The playlist advanced before the first track could play."
        )
        let start = ContinuousClock.now
        try audio.set("pause", "no")
        try await audio.wait("the second FLAC track starts") { audio.number("playlist-pos") == 1 }
        try await audio.wait("the entire playlist drains") { audio.eof && audio.string("idle-active") == "yes" }
        // The two tracks contain 60,000 frames at 48 kHz. Both fit inside a
        // HomePod's preroll. Accept one polling interval plus scheduler jitter.
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(1200))
    }

    @Test
    func `stereo AAC start and seeks`() async throws {
        try await checkStereoAAC(audioSession: .automatic)
    }

    @Test(arguments: MPVAudioConfiguration.DolbyDecoding.allCases)
    func `repeated source underruns`(decoding: MPVAudioConfiguration.DolbyDecoding) async throws {
        try await checkSourceUnderruns(TestPaths.testMedia("audio-eac3-4k-video.mkv"), decoding: decoding)
    }

    @Test(.enabled(if: {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["MPVUI_DOLBY_AUDIO_REFERENCE"] else { return false }

        return environment["MPVUI_RUN_DOLBY_UNDERRUN_TESTS"] == "1" && !path.contains("://")
    }(), "Set MPVUI_RUN_DOLBY_UNDERRUN_TESTS=1 with a seekable local Dolby reference of at least ten seconds."))
    func `reference source underruns`() async throws {
        try await checkSourceUnderruns(TestPaths.dolbyAudioReference(), decoding: .automatic)
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["MPVUI_TRUEHD_REFERENCE"] != nil,
        "Set MPVUI_TRUEHD_REFERENCE to a local 4K MKV with TrueHD 7.1 and at least ten seconds of media."
    ))
    func `TrueHD recovery`() async throws {
        try await checkSourceUnderruns(TestPaths.audioReference("MPVUI_TRUEHD_REFERENCE"), decoding: .automatic, losslessCodec: "truehd")
    }

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["MPVUI_DTSHD_MA_REFERENCE"] != nil,
        "Set MPVUI_DTSHD_MA_REFERENCE to a local 4K MKV with DTS-HD MA 7.1 and at least ten seconds of media."
    ))
    func `DTS-HD MA recovery`() async throws {
        try await checkSourceUnderruns(TestPaths.audioReference("MPVUI_DTSHD_MA_REFERENCE"), decoding: .automatic, losslessCodec: "dts")
    }

    #if os(iOS) || os(tvOS)
    @Test
    func `host-managed AAC start and seeks`() async throws {
        let session = AVAudioSession.sharedInstance()
        let category = session.category
        let mode = session.mode
        let policy = session.routeSharingPolicy
        let options = session.categoryOptions
        let multichannel = session.supportsMultichannelContent
        defer {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(category, mode: mode, policy: policy, options: options)
            try? session.setSupportsMultichannelContent(multichannel)
        }
        try session.setCategory(.playback, mode: .moviePlayback, policy: .default, options: [])
        try session.setSupportsMultichannelContent(true)
        try session.setActive(true)
        try await checkStereoAAC(audioSession: .hostManaged)
    }
    #endif

    #if os(macOS)
    @Test
    func `short PCM lookahead`() async throws {
        let audio = try NativeAudioSession(options: ["audio-buffer": "0.08", "ao-avfoundation-max-lookahead": "0.08"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-aac-stereo-video.mkv"))
        try await audio.wait("the small PCM queue starts") { audio.number("audio-pts") >= 0.3 }
        let initial = audio.number("audio-pts")
        let start = ContinuousClock.now
        for _ in 0 ..< 12 {
            try await Task.sleep(for: .milliseconds(500))
            audio.drainEvents()
            #expect(abs(audio.number("audio-pts") - initial - start.duration(to: .now).seconds) < 0.2)
        }
        #expect(!audio.logs.contains("Audio device underrun detected"))
    }
    #endif

    @Test
    func `sustained DTS playback across track switch`() async throws {
        #if os(iOS) || os(tvOS)
        let session = AVAudioSession.sharedInstance()
        let category = session.category
        let mode = session.mode
        let routePolicy = session.routeSharingPolicy
        let options = session.categoryOptions
        let multichannel = session.supportsMultichannelContent
        defer {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(category, mode: mode, policy: routePolicy, options: options)
            try? session.setSupportsMultichannelContent(multichannel)
        }
        try session.setCategory(.playback, mode: .moviePlayback, policy: routePolicy, options: [])
        try session.setSupportsMultichannelContent(true)
        try session.setActive(true)
        print("DTS output route", session.currentRoute.outputs.map(\.portType.rawValue), "latency", session.outputLatency)
        #endif

        let fixture = PlaybackFixture(configuration: .init(audio: .init(audioSession: .hostManaged), logLevel: .info, volume: 0))
        defer { fixture.close() }
        let player = fixture.player
        player.setDiagnosticsEnabled(true)
        var audioPTS: Double?
        var messages: [String] = []
        let marker = "DTS_AUDIO_PTS="
        player.logHandler = { message in
            let line = message.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix(marker) {
                audioPTS = Double(line.dropFirst(marker.count))
            } else {
                messages.append("[\(message.prefix)] \(line)")
            }
        }
        var completed = false
        defer {
            if !completed {
                print("DTS playback", player.state, "position", player.position, "audio", player.playbackDiagnostics.audio)
                print(messages.suffix(30).joined(separator: "\n"))
            }
        }

        let url = try TestPaths.testMedia("audio-dts-multitrack.mkv")
        let start = ContinuousClock.now
        player.load(url)
        // HDMI frame-rate matching can pause the first few frames while the display switches modes.
        try await eventually("DTS advances after display matching", timeout: .seconds(12)) {
            player.state == .playing && player.hasVideoFrame && player.position >= .seconds(2)
                && player.playbackDiagnostics.audio.codec == "dts"
                && player.playbackDiagnostics.audio.output == "avfoundation"
                && player.playbackDiagnostics.audio.sourceChannels?.contains("5.1") == true
                && player.playbackDiagnostics.audio.nativePath == "sample-buffer"
        }
        var firstPosition = player.position
        var playing = ContinuousClock.now
        try #require(firstPosition < start.duration(to: playing) + .seconds(1))
        try #require(player.audioTracks.count == 2)
        let alternate = try #require(player.audioTracks.first { !$0.isSelected })

        // Sample both clocks against elapsed time. An advancing video position alone
        // would pass if audio stopped, or if both clocks jumped forward together.
        for second in stride(from: 4, through: 68, by: 2) {
            try await eventually("video reaches \(second) seconds", timeout: .seconds(4)) {
                player.position >= .seconds(second)
            }
            audioPTS = nil
            player.executeCommand("expand-properties", arguments: ["print-text", marker + "${=audio-pts}"])
            try await eventually("active DTS audio timestamp at \(second) seconds", timeout: .seconds(1)) { audioPTS != nil }
            let audio = try #require(audioPTS)
            let expected = firstPosition + playing.duration(to: .now)
            try #require(abs(audio - player.position.seconds) < 0.5, "A/V drift at \(second) s")
            try #require(abs(audio - expected.seconds) < 1.5, "Audio clock at \(second) s, expected \(expected)")

            if second == 34 {
                let beforeSwitch = player.position
                let airPlay = try usesAirPlay
                player.selectTrack(alternate.id)
                try await eventually("the stereo DTS track advances on its new renderer", timeout: .seconds(airPlay ? 18 : 4)) {
                    player.audioTracks.first { $0.id == alternate.id }?.isSelected == true
                        && player.playbackDiagnostics.audio.sourceChannels == "stereo"
                        && player.playbackDiagnostics.audio.nativePath == "sample-buffer"
                        && player.position > beforeSwitch + .milliseconds(150)
                }
                try #require(player.position < beforeSwitch + .milliseconds(650))
                firstPosition = player.position
                playing = .now
            }
        }
        #expect(player.lastError == nil)
        completed = true
    }

    @Test(arguments: [0.4, 6.4])
    func `paused DTS keeps its audio timestamp`(after seconds: Double) async throws {
        let audio = try NativeAudioSession(options: ["vid": "auto"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-dts-multitrack.mkv"))
        try await audio.wait("decoded DTS reaches the PCM renderer") {
            audio.string("current-ao") == "avfoundation" && audio.string("audio-codec-name") == "dts"
                && audio.number("audio-pts") > seconds
        }
        try audio.set("pause", "yes")
        try await audio.wait("player pauses") { audio.string("core-idle") == "yes" }
        let paused = audio.number("audio-pts")
        try #require(paused.isFinite)
        try await Task.sleep(for: .milliseconds(500))
        let held = audio.number("audio-pts")
        #expect(abs(held - paused) < 0.05, "PCM advanced while paused from \(paused) to \(held)")
        let airPlay = try usesAirPlay

        let resume = ContinuousClock.now
        var previousTime = resume
        var previousPTS = held
        var peakPTS = held
        var forwardJump = 0.0
        var backwardJump = 0.0
        var start: (time: ContinuousClock.Instant, pts: Double)?
        var clockDrift = 0.0
        try audio.set("pause", "no")
        try await audio.wait("resumed DTS presents a quarter second and keeps playing", timeout: 4) {
            let pts = audio.number("audio-pts")
            guard pts.isFinite else { return false }

            let now = ContinuousClock.now
            forwardJump = max(forwardJump, pts - previousPTS - previousTime.duration(to: now).seconds)
            backwardJump = max(backwardJump, peakPTS - pts)
            previousPTS = pts
            previousTime = now
            peakPTS = max(peakPTS, pts)

            if let start {
                let elapsed = start.time.duration(to: now).seconds
                clockDrift = max(clockDrift, abs(pts - start.pts - elapsed))
                return elapsed >= 1
            }
            if pts >= held + 0.25 {
                start = (now, pts)
            }
            return false
        }
        let started = try #require(start)
        let startup = resume.duration(to: started.time).seconds
        print(
            "DTS resume",
            "AirPlay",
            airPlay,
            "held PTS",
            held,
            "first quarter PTS",
            started.pts,
            "elapsed",
            startup,
            "forward jump",
            forwardJump,
            "backward jump",
            backwardJump,
            "clock drift",
            clockDrift
        )
        #expect(forwardJump < 0.15)
        #expect(backwardJump < 0.05)
        #expect(clockDrift < 0.15)
        if airPlay {
            // The wireless output can preroll after unpause. The first 100 ms
            // must advance within 1 s in the transport suite. Allow 150 ms more for 250 ms.
            #expect(startup < 1.15)
        } else {
            #expect(abs(started.pts - held - startup) < 0.15)
        }
    }

    @Test(arguments: [false, true])
    func transport(bounded: Bool) async throws {
        let audio = try NativeAudioSession(options: bounded ? ["ao-avfoundation-max-lookahead": "2"] : [:])
        defer { audio.close() }

        #if os(macOS)
        #expect(audio.number("options/ao-avfoundation-max-lookahead") == (bounded ? 2 : 0))
        #else
        #expect(audio.number("options/ao-avfoundation-max-lookahead") == 2)
        #endif

        try await audio.load(TestPaths.baselineMedia)

        try await audio.wait("PCM output and advancing audio clock") {
            audio.string("current-ao") == "avfoundation" && audio.number("audio-pts") > 0.25
        }

        #expect(!audio.string("audio-out-params/format").contains("spdif"))
        try await audio.pauseAndSeek(to: 0.6)
        #expect(audio.string("audio-output-waiting") == "no")
        try audio.set("pause", "no")
        try await audio.wait("PCM EOF") { audio.eof }
    }

    private func checkSourceUnderruns(
        _ media: URL,
        decoding: MPVAudioConfiguration.DolbyDecoding,
        losslessCodec: String? = nil
    ) async throws {
        try #require(media.isFileURL)
        let stream = try GatedMediaStream(media)
        let audio = try NativeAudioSession(options: MPVAudioConfiguration(dolbyDecoding: decoding).mpvOptions.merging([
            "vid": "auto",
            "hwdec": "videotoolbox-copy",
            "audio-buffer": "0.2",
            "cache": "no",
            "cache-pause": "no",
            "demuxer-readahead-secs": "0.2",
            "stream-buffer-size": "65536",
            "ao-avfoundation-compressed-lead": "2",
            "ao-avfoundation-max-lookahead": "1",
        ]) { _, new in new })
        defer {
            stream.resume()
            withExtendedLifetime(stream) { audio.close() }
        }
        try audio.register(stream)
        try await audio.load(#require(URL(string: "gated://video.mkv")), resume: false)
        if let losslessCodec {
            let tracks = try #require(audio.node("track-list")?.arrayValue)
            let match = tracks.compactMap(\.mapValue).first { track in
                track["type"]?.stringValue == "audio" && track["codec"]?.stringValue == losslessCodec
                    && track["demux-channel-count"]?.integerValue == 8
                    && (losslessCodec != "dts" || track["codec-profile"]?.stringValue?.hasPrefix("DTS-HD MA") == true)
            }
            let id = try #require(match?["id"]?.integerValue, "Missing 7.1 \(losslessCodec) track")
            try audio.set("aid", String(id))
            try await audio.wait("the selected 7.1 track reaches the output") {
                audio.number("aid") == Double(id) && audio.string("audio-codec-name") == losslessCodec
                    && audio.number("audio-params/channel-count") == 8 && audio.string("current-ao") == "avfoundation"
            }
            try audio.set("ao-mute", "yes")
            try #require(audio.string("ao-mute") == "yes")
        }
        try audio.set("pause", "no")
        try await audio.wait("audio clock begins advancing") { audio.number("audio-pts") > 0.5 }
        let hasVideo = audio.number("video-params/w").isFinite
        if media.lastPathComponent == "audio-eac3-4k-video.mkv" || losslessCodec != nil {
            try #require(audio.number("video-params/w") == 3840)
        }
        let selectedTrack = audio.string("aid")
        let outputChannels = audio.number("audio-out-params/channel-count")
        let duration = audio.number("duration")
        try #require(duration >= 10, "Repeated starvation and recovery require at least ten seconds of media")
        let afterRefill = min(18, duration * 0.65)
        let expectedPath = decoding == .automatic && losslessCodec == nil ? "avplayer" : "sample-buffer"
        try #require(audio.node("avfoundation-audio-spatialization")?.mapValue?["path"] == .string(expectedPath))
        let baselineSkew = audio.number("avsync")
        for cycle in 0 ..< 3 {
            // A refill can buffer the rest of a short lossless clip. Rewind
            // within the same session so each gate can block a fresh read.
            if cycle > 0, losslessCodec != nil, duration - audio.number("audio-pts") < 10 {
                let restarts = audio.playbackRestarts
                try audio.command(["seek", "0", "absolute+exact"])
                try await audio.wait("playback restarts near the beginning before the next interruption") {
                    audio.playbackRestarts > restarts && (0.5 ... 1.5).contains(audio.number("audio-pts"))
                }
                try #require(audio.string("ao-mute") == "yes")
            }
            let previousLogs = audio.logs.endIndex
            stream.hold(.read)
            try await audio.wait("the demuxer is waiting on the source read") { stream.isBlocked }
            var previousPTS = audio.number("audio-pts")
            var lastProgress = ContinuousClock.now
            try await audio.wait("the audio clock stops while the source remains blocked") {
                let pts = audio.number("audio-pts")
                if !previousPTS.isFinite || !pts.isFinite || abs(pts - previousPTS) > 0.01 {
                    previousPTS = pts
                    lastProgress = .now
                }
                return stream.isBlocked && pts.isFinite && lastProgress.duration(to: .now) >= .milliseconds(500)
            }
            let held = audio.number("audio-pts")
            if cycle == 0, decoding == .software {
                #expect(audio.logs[previousLogs...].contains("Audio device underrun detected"))
            }
            try #require(held.isFinite && !audio.eof)
            // An ordinary refill exercises start() with the old output still open.
            // The next two cycles seek during starvation and after a successful refill.
            let restarts = audio.playbackRestarts
            // Keep the frozen position outside the seek's acceptance window.
            let duringStall = min(9, losslessCodec != nil && held >= 3 ? held - 3 : duration / 3)
            if cycle == 1 {
                try audio.command(["seek", String(duringStall), "absolute+exact"])
            }
            stream.resume()
            let refill = cycle == 1 ? duringStall : held
            try await audio.wait("audio advances after refill") {
                (cycle != 1 || audio.playbackRestarts > restarts)
                    && (refill + 0.35 ... refill + 1.5).contains(audio.number("audio-pts"))
            }
            if cycle == 2 {
                let restartsAtRefill = audio.playbackRestarts
                try audio.command(["seek", String(afterRefill), "absolute+exact"])
                try await audio.wait("the seek after refill resolves and advances") {
                    audio.playbackRestarts > restartsAtRefill
                        && (afterRefill + 0.35 ... afterRefill + 1.5).contains(audio.number("audio-pts"))
                }
            }
            let start = ContinuousClock.now
            let first = audio.number("audio-pts")
            try await audio.wait("recovered video and audio keep playing") {
                audio.number("audio-pts") > first + 0.6
            }
            let last = audio.number("audio-pts")
            let skew = audio.number("avsync")
            let drift = last - first - start.duration(to: .now).seconds
            print(
                "4K source underrun",
                decoding,
                cycle + 1,
                "held PTS",
                held,
                "recovered PTS",
                last,
                "A/V skew",
                skew,
                "audio drift",
                drift
            )
            #expect(abs(drift) < 0.2)
            #expect(audio.string("aid") == selectedTrack)
            if losslessCodec != nil {
                #expect(audio.string("ao-mute") == "yes")
                #expect(audio.number("audio-out-params/channel-count") == outputChannels)
                #expect(audio.number("audio-params/channel-count") == 8)
            }
            if hasVideo {
                #expect(abs(skew - baselineSkew) < 0.2)
            }
            try #require(
                audio.node("avfoundation-audio-spatialization")?.mapValue?["path"] == .string(expectedPath),
                "Recovered output: \(audio.logs[previousLogs...])"
            )
        }
    }

    private func checkStereoAAC(audioSession: MPVAudioConfiguration.AudioSession) async throws {
        #if os(iOS) || os(tvOS)
        // Buffered AirPlay can change its preroll once an app publishes Now Playing.
        let center = MPNowPlayingInfoCenter.default()
        let previous = center.nowPlayingInfo
        center.nowPlayingInfo = [MPMediaItemPropertyTitle: "Stereo AAC", MPNowPlayingInfoPropertyPlaybackRate: 1]
        defer { center.nowPlayingInfo = previous }
        #endif

        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["cache": "no"],
            audio: .init(audioSession: audioSession),
            logLevel: .info,
            volume: 0
        ))
        defer { fixture.close() }
        let player = fixture.player
        player.setDiagnosticsEnabled(true)
        let marker = "AAC_CLOCKS="
        var clocks: [Double] = []
        player.logHandler = { message in
            let line = message.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix(marker) {
                clocks = line.dropFirst(marker.count).split(separator: "/").compactMap { Double($0) }
            }
        }
        func readClocks() async throws -> (audio: Double, video: Double) {
            clocks = []
            player.executeCommand("expand-properties", arguments: ["print-text", marker + "${=audio-pts}/${=time-pos}"])
            try await eventually("AAC audio and video timestamps", timeout: .seconds(1)) { clocks.count == 2 }
            return (clocks[0], clocks[1])
        }

        let media = try TestPaths.testMedia("audio-aac-stereo-video.mkv")
        for target in [0.0, 18.0, 4.0] {
            var buffered = false
            let requested = ContinuousClock.now
            if target == 0 {
                player.load(media)
            } else {
                player.seek(to: .seconds(target))
            }
            try await eventually("AAC plays from \(target) seconds", timeout: .seconds(20)) {
                buffered = buffered || (player.state == .buffering && player.bufferStatus.isBuffering)
                return player.state == .playing && player.hasVideoFrame && !player.bufferStatus.isBuffering
                    && player.position.seconds >= target + 0.6 && player.position.seconds < target + 3
                    && player.playbackDiagnostics.audio.output == "avfoundation"
                    && player.playbackDiagnostics.audio.nativePath == "sample-buffer"
                    && player.playbackDiagnostics.audio.codec == "aac"
            }
            let first = try await readClocks()
            let start = ContinuousClock.now
            var skew = 0.0
            var drift = 0.0
            for _ in 0 ..< 6 {
                try await Task.sleep(for: .milliseconds(500))
                let sample = try await readClocks()
                skew = max(skew, abs(sample.audio - sample.video))
                drift = max(drift, abs(sample.audio - first.audio - start.duration(to: .now).seconds))
            }
            #if os(iOS) || os(tvOS)
            let session = AVAudioSession.sharedInstance()
            print("AAC route", session.currentRoute.outputs.map(\.portType.rawValue), "latency", session.outputLatency)
            #endif
            print(
                "AAC target",
                target,
                "startup",
                requested.duration(to: start),
                "buffered",
                buffered,
                "A/V skew",
                skew,
                "audio clock drift",
                drift,
                "output drops",
                player.playbackDiagnostics.outputDroppedFrames ?? -1
            )
            #expect(skew < 0.5)
            #expect(drift < 0.5)
            if try usesAirPlay, requested.duration(to: start) > .seconds(1.5) {
                #expect(buffered, "The player should expose the wireless preroll")
            }
            if let drops = player.playbackDiagnostics.outputDroppedFrames {
                #expect(drops <= 2, "Dropped output frames through the seek to \(target) seconds")
            }
        }
        #expect(player.lastError == nil)
    }
}
#endif
