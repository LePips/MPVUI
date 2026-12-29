#if os(macOS) || os(iOS)
import AVFoundation
#if os(macOS)
import CoreAudio
#endif
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.system), .serialized, .enabled(if:
    ProcessInfo.processInfo.environment["MPVUI_RUN_AIRPLAY_AUDIO_TESTS"] == "1"
))
@MainActor
struct MPVAirPlayAudioTests {

    private struct PlaybackProgress {

        let start = ContinuousClock.now
        var first: ContinuousClock.Instant?
        var last: ContinuousClock.Instant?
        var firstPosition = 0.0
        var lastPosition = 0.0
        var longestGap = Duration.zero

        mutating func observe(_ position: Double) {
            guard position > lastPosition + 0.01 else { return }

            let now = ContinuousClock.now
            if let last {
                longestGap = max(longestGap, last.duration(to: now))
            } else {
                first = now
                firstPosition = position
            }
            lastPosition = position
            last = now
        }

        func check(duration: Double, file: String, decoding: MPVAudioConfiguration.DolbyDecoding, path: String?) throws {
            let end = ContinuousClock.now
            let first = try #require(self.first, "No clock progress before EOF for \(file)")
            let last = try #require(self.last)
            let elapsed = first.duration(to: end).seconds
            let startup = start.duration(to: first)
            let gap = max(longestGap, last.duration(to: end))
            print(
                "AirPlay EOF",
                file,
                decoding,
                "path",
                path ?? "unknown",
                "startup",
                startup,
                "duration",
                duration,
                "last playing position",
                lastPosition,
                "longest clock gap",
                gap,
                "elapsed after first PTS",
                elapsed
            )
            // Measure from the first moving timestamp so route startup cannot hide an early drain.
            #expect(startup < .seconds(2))
            #expect(firstPosition <= 0.30, "Playback began after the opening samples")
            #expect(elapsed >= duration - firstPosition - 0.20)
            #expect(lastPosition >= duration - 0.30)
            #expect(gap < .seconds(1))
        }
    }

    // Each file contains continuous low-level tones. Leave the sink unmuted so
    // the same run can be heard or captured with an external microphone.
    @Test(arguments: [
        "audio-pcm-short.wav",
        "audio-pcm-mono.mka",
        "audio-pcm-stereo.mka",
        "audio-pcm-5.1.mka",
        "audio-pcm-7.1.mka",
        "audio-pcm-float-44100.wav",
        "audio-pcm-24bit-96000.wav",
        "audio-alac.m4a",
        "audio-flac.flac",
        "audio-adts.aac",
        "codecs-truehd.mka",
    ])
    func `pcm reaches natural end`(_ file: String) async throws {
        try await checkNaturalEnd(TestPaths.testMedia(file), requirePCM: true)
    }

    @Test(
        arguments: ["audio-eac3-256k-5.1.mka", "audio-eac3-768k-5.1.mka", "audio-ac3-stereo.mka"],
        MPVAudioConfiguration.DolbyDecoding.allCases
    )
    func `dolby reaches natural end`(_ file: String, decoding: MPVAudioConfiguration.DolbyDecoding) async throws {
        try await checkNaturalEnd(TestPaths.testMedia(file), decoding: decoding, requirePCM: decoding == .software)
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["MPVUI_DOLBY_AUDIO_REFERENCE"] != nil,
            "Set MPVUI_DOLBY_AUDIO_REFERENCE to an E-AC-3/JOC reference."
        ),
        arguments: MPVAudioConfiguration.DolbyDecoding.allCases
    )
    func `joc reaches natural end`(_ decoding: MPVAudioConfiguration.DolbyDecoding) async throws {
        try await checkNaturalEnd(TestPaths.dolbyAudioReference(), decoding: decoding, requirePCM: decoding == .software)
    }

    @Test(arguments: ["audio-pcm-stereo.mka", "audio-dts-multitrack.mkv"])
    func `repeated pause resume and paused seek`(_ file: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(automaticallyPlays: false, logLevel: .info))
        defer { fixture.close() }
        let player = fixture.player
        let route = try await openPaused(TestPaths.testMedia(file), on: player)
        var sampledPTS: Double?
        let marker = "AIRPLAY_AUDIO_PTS="
        player.logHandler = { message in
            let line = message.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix(marker) {
                sampledPTS = Double(line.dropFirst(marker.count))
            }
        }
        func audioPTS() async throws -> Double {
            sampledPTS = nil
            player.executeCommand("expand-properties", arguments: ["print-text", marker + "${=audio-pts}"])
            try await eventually("native audio timestamp", timeout: .seconds(1)) { sampledPTS != nil }
            return try #require(sampledPTS)
        }
        player.play()
        try await eventually("audio starts") { player.position > .milliseconds(300) }
        for cycle in 1 ... 3 {
            try checkRoute(route)
            let requested = ContinuousClock.now
            player.pause()
            try await eventually("pause acknowledgement", timeout: .seconds(1)) { player.state == .paused }
            let acknowledgement = requested.duration(to: .now)
            let held = try await audioPTS()
            try await Task.sleep(for: .milliseconds(350))
            let after = try await audioPTS()
            #expect(abs(after - held) < 0.08)
            let resumed = ContinuousClock.now
            player.play()
            try await eventually("resume advances the audio clock", timeout: .seconds(1)) {
                try await audioPTS() >= after + 0.1
            }
            print(
                "AirPlay transport cycle",
                cycle,
                "pause acknowledgement",
                acknowledgement,
                "resume to 100ms of audio progress",
                resumed.duration(to: .now)
            )
        }
        if file == "audio-dts-multitrack.mkv" {
            let alternate = try #require(player.audioTracks.first { !$0.isSelected })
            let position = player.position
            player.selectTrack(alternate.id)
            try await eventually("the stereo DTS track plays in sync with video") {
                player.audioTracks.first { $0.id == alternate.id }?.isSelected == true
                    && player.playbackDiagnostics.audio.sourceChannels == "stereo"
                    && player.playbackDiagnostics.audio.nativePath == "sample-buffer"
                    && abs(player.playbackDiagnostics.audioVideoDriftSeconds ?? 10) < 0.2
                    && player.position > position + .milliseconds(300)
            }
        }
        player.pause()
        try await eventually("paused before seek") { player.state == .paused }
        let destination = player.duration.seconds - 2
        player.seek(to: .seconds(destination))
        try await eventually("the paused seek lands") {
            player.state == .paused && abs(player.position.seconds - destination) < 0.15
        }
        player.play()
        try await eventually("audio advances from the seek destination") { try await audioPTS() > destination + 0.2 }
        try await eventually("EOF after seeking") { player.state == .ended }
        try checkRoute(route)
        #expect(player.lastError == nil)
    }

    @Test
    func `music movie music keeps the selected route`() async throws {
        let fixture = PlaybackFixture(configuration: .init(automaticallyPlays: false))
        defer { fixture.close() }
        let player = fixture.player
        var initialRoute: String?
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        var initialPolicy: AVAudioSession.RouteSharingPolicy?
        #endif
        for file in ["audio-flac.flac", "audio-dts-multitrack.mkv", "audio-alac.m4a"] {
            let route = try await openPaused(TestPaths.testMedia(file), on: player)
            if let initialRoute {
                #expect(route == initialRoute)
            } else {
                initialRoute = route
            }
            #if os(iOS)
            if let initialPolicy {
                #expect(session.routeSharingPolicy == initialPolicy)
            } else {
                initialPolicy = session.routeSharingPolicy
            }
            if session.routeSharingPolicy != .independent {
                let movie = file == "audio-dts-multitrack.mkv"
                #expect(session.category == .playback)
                #expect(session.mode == (movie ? .moviePlayback : .default))
            }
            #endif
            player.play()
            try await eventually("the selected route plays \(file)") {
                try self.checkRoute(route)
                return player.state == .playing && player.position > .milliseconds(350)
            }
        }
    }

    #if os(iOS)
    @Test
    func `external movie handoff keeps the selected HomePod audio route`() async throws {
        let fixture = PlaybackFixture(configuration: .init(automaticallyPlays: false))
        defer { fixture.close() }
        let player = fixture.player
        let route = try await openPaused(TestPaths.testMedia("audio-flac.flac"), on: player)
        let policy = AVAudioSession.sharedInstance().routeSharingPolicy
        _ = try await openPaused(TestPaths.baselineMedia, on: player)
        try checkRoute(route)

        player.disableTrack(.subtitle)
        let external = player.externalPlayback
        external.prepareForRouteSelection()
        try checkRoute(route)
        external.updateAirPlayRoute(isSelected: true)
        try await eventually("the movie is prepared on the selected speaker", timeout: .seconds(15)) {
            try self.checkRoute(route)
            try #require(external.lastError == nil)
            return external.isPrepared
        }
        #expect(external.preparationPlan?.method == .directPlayback)
        #expect(AVAudioSession.sharedInstance().routeSharingPolicy == policy)
        player.play()
        try await eventually("direct movie playback advances on the HomePod") {
            try self.checkRoute(route)
            return player.position > .milliseconds(350)
        }
        external.stop()
        try checkRoute(route)
    }
    #endif

    @Test
    func `acoustic probe plays the opening middle and closing tones`() async throws {
        let player = MPVPlayer(configuration: .init(automaticallyPlays: false))
        defer { player.stop() }
        let route = try await openPaused(TestPaths.testMedia("audio-airplay-probe.wav"), on: player)
        try await runAirPlayAcousticProbe(on: player) { try checkRoute(route) }
    }

    private func checkNaturalEnd(
        _ url: URL,
        decoding: MPVAudioConfiguration.DolbyDecoding = .automatic,
        requirePCM: Bool
    ) async throws {
        let player = MPVPlayer(configuration: .init(audio: .init(dolbyDecoding: decoding), automaticallyPlays: false))
        defer { player.stop() }
        var underruns: [String] = []
        player.logHandler = { message in
            if message.message.localizedCaseInsensitiveContains("audio device underrun") {
                underruns.append(message.message)
            }
        }

        let file = url.lastPathComponent
        let route = try await openPaused(url, on: player)
        let duration = player.duration.seconds
        let status = player.playbackDiagnostics.audio
        try checkAudioFormat(status, requirePCM: requirePCM)
        try #require(duration > 0)
        var progress = PlaybackProgress()
        let deadline = progress.start + .seconds(duration + 8)
        player.play()
        while true {
            try Task.checkCancellation()
            try checkRoute(route)
            try #require(player.lastError == nil, "\(file) \(String(describing: player.lastError))")
            // The terminal snapshot can set position to the duration even if the output dropped its tail.
            if player.state == .ended {
                break
            }
            progress.observe(player.position.seconds)
            let now = ContinuousClock.now
            try #require(now < deadline, "Timed out waiting for \(file) to reach natural EOF.")
            try await ContinuousClock().sleep(until: min(deadline, now + .milliseconds(20)))
        }
        try progress.check(duration: duration, file: file, decoding: decoding, path: status.nativePath)
        #expect(underruns.isEmpty, "\(underruns)")
    }

    private func checkAudioFormat(_ status: MPVAudioStatus, requirePCM: Bool) throws {
        #expect(status.output == "avfoundation")
        let format = try #require(status.outputFormat)
        if requirePCM || status.nativePath == "sample-buffer" {
            #expect(status.nativePath == "sample-buffer")
            #expect(!format.isEmpty && !format.contains("spdif"))
        } else {
            #expect(status.nativePath == "avplayer")
            let codec = try #require(status.codec)
            #expect(["ac3", "eac3"].contains(codec) && format == "spdif-\(codec)")
        }
    }

    private func openPaused(_ url: URL, on player: MPVPlayer) async throws -> String {
        let file = url.lastPathComponent
        player.setDiagnosticsEnabled(true)
        player.load(url, playAutomatically: false)
        try await eventually("paused audio renderer for \(file)", timeout: .seconds(10)) {
            try #require(player.lastError == nil, "\(String(describing: player.lastError))")
            return player.state == .paused && player.playbackDiagnostics.audio.nativePath != nil
        }
        #if os(macOS)
        let device = try currentAirPlayDevice()
        try print("AirPlay route", device.name, "rate", device.nominalSampleRate, "source", file)
        return try device.uid
        #else
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        let port = try #require(
            outputs.first { $0.portType == .airPlay },
            "Select the HomePod over AirPlay on the iPhone. Current outputs: \(outputs.map(\.portName))"
        )
        print("AirPlay route", port.portName, "output latency", session.outputLatency, "rate", session.sampleRate, "source", file)
        return port.uid
        #endif
    }

    #if os(macOS)
    private func currentAirPlayDevice() throws -> AudioHardwareDevice {
        let device = try #require(try AudioHardwareSystem.shared.defaultOutputDevice)
        let transport = try device.transportType
        let name = try device.name
        try #require(transport == kAudioDeviceTransportTypeAirPlay, "Select the HomePod in Sound settings. Current output: \(name)")
        return device
    }
    #endif

    private func checkRoute(_ uid: String) throws {
        #if os(macOS)
        let current = try currentAirPlayDevice().uid
        try #require(current == uid, "AirPlay output changed during playback")
        #else
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        try #require(
            outputs.contains { $0.portType == .airPlay && $0.uid == uid },
            "AirPlay output changed during playback to \(outputs.map(\.portName))"
        )
        #endif
    }
}
#endif
