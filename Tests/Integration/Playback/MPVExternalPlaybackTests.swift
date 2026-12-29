import AVFoundation
import CoreMedia
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVExternalPlaybackTests {

    enum SeekInterruption: CaseIterable {

        case cancel
        case supersede
        case timeout
    }

    // The simulator checks HDR metadata and compressed packets.
    // HDR playback and GPU tone mapping need capabilities available on physical hardware.
    private nonisolated static let playbackMedia = [
        "video-vp9.mkv",
        "video-vp9-opus.mkv",
        "video-av1-10bit.mkv",
        "color-hdr10.mkv",
        "color-hlg.mkv",
        "dolby-vision-p5-hls.mp4",
        "dolby-vision-p81-hls.mp4",
        "dolby-vision-p84.mp4",
        "dolby-vision-p5.mp4",
        "dolby-vision-p81.mp4",
    ].filter { name in
        #if targetEnvironment(simulator)
        name.hasPrefix("video-")
        #else
        true
        #endif
    }

    #if os(iOS) || os(tvOS)
    private var selectedAirPlayPolicy: AVAudioSession.RouteSharingPolicy? {
        let session = AVAudioSession.sharedInstance()
        guard session.category == .playback else { return nil }

        if session.routeSharingPolicy == .independent || session.currentRoute.outputs.contains(where: { $0.portType == .airPlay }) {
            return session.routeSharingPolicy
        }
        return nil
    }
    #endif

    @Test
    func `unprepared external playback cannot create a session and does not retain its owner`() async throws {
        weak var owner: MPVPlayer?

        var controller: MPVExternalPlaybackController?

        do {
            let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
            owner = player
            controller = player.externalPlayback

            await #expect(throws: MPVPlayerError.self) {
                try await player.externalPlayback.makePreparationPlan()
            }

            do {
                try await player.externalPlayback.start()
                Issue.record("External playback accepted an unloaded source")
            } catch {
                guard case .externalPlaybackFailed = error as? MPVPlayerError else { throw error }
            }

            #expect(!player.externalPlayback.controlsPlayback)
            #expect(player.externalPlayback.preparationPlan == nil)
            #expect(!player.externalPlayback.isTranscoding)
            #expect(player.externalPlayback.lastError == nil)
            #expect(await player.lifecycleDiagnostics().handlesCreated == 0)
        }

        try await eventually("external controller releases its playback owner") { owner == nil }

        let retained = try #require(controller)
        retained.updateAudio()
        await #expect(throws: MPVPlayerError.seekUnavailable) {
            try await retained.seekAndWait(.absolute(.seconds(1)), precision: .keyframes, timeout: .seconds(1))
        }
        retained.seek(.absolute(.seconds(1)))
        retained.setPlaying(true)
        retained.stop()
        #expect(!retained.controlsPlayback && retained.systemPlayer.currentItem == nil)
        controller = nil
    }

    @Test(arguments: playbackMedia)
    func `incompatible codecs convert and compatible HDR remuxes into playable system video`(_ name: String) async throws {
        let stream = try MPVHLSStream(startTime: .seconds(1), allowsUnencryptedStreaming: true)
        let fixture = PlaybackFixture()
        defer { fixture.close() }

        do {
            let plan = try await MPVMediaPackager().inspect(
                source: TestPaths.testMedia(name),
                startTime: .seconds(1),
                options: .init(mpv: ["sid": "no"])
            )

            let url = try await stream.start(
                source: TestPaths.testMedia(name),
                options: ["sid": "no"],
                toneMapHDR: name.hasPrefix("color-"),
                advertisedHost: "127.0.0.1"
            )

            let highRateDolbyVision = name == "dolby-vision-p5.mp4" || name == "dolby-vision-p81.mp4"
            #expect(stream.packagingInfo?.videoCopied == (!name.hasPrefix("video-") && !highRateDolbyVision))
            #expect(stream.packagingInfo?.requiresForeground == highRateDolbyVision)
            #expect(stream.preparationPlan == plan)

            if highRateDolbyVision {
                // The 120 fps fixtures must still deliver 30 fps SDR after frame reduction and tone mapping.
                let file = try await downloadFirstFragment(from: url)
                defer { try? FileManager.default.removeItem(at: file) }
                let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)
                let track = try #require(tracks.first)
                let (rate, descriptions) = try await track.load(.nominalFrameRate, .formatDescriptions)
                let format = try #require(descriptions.first)
                #expect(abs(rate - 30) < 0.1)
                #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264)
                let transfer = CMFormatDescriptionGetExtension(
                    format,
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction
                ) as? String
                #expect(transfer == kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
            }

            let native = AVPlayer(url: url)
            let layer = AVPlayerLayer(player: native)
            layer.frame = fixture.surface.bounds
            #if os(macOS)
            fixture.surface.layer?.addSublayer(layer)
            #else
            fixture.surface.layer.addSublayer(layer)
            #endif
            defer {
                native.pause()
                native.replaceCurrentItem(with: nil)
                layer.removeFromSuperlayer()
            }

            native.isMuted = true
            native.play()

            do {
                try await eventually("converted video advances", timeout: .seconds(15)) { native.currentTime().seconds > 0.3 }
            } catch {
                Issue
                    .record(
                        """
                        System player status=\(String(describing: native.currentItem?.status)), \
                        error=\(String(describing: native.currentItem?.error)), \
                        waiting=\(String(describing: native.reasonForWaitingToPlay)), \
                        log=\(String(describing: native.currentItem?.errorLog()?.events.map(\.errorComment)))
                        """
                    )

                throw error
            }

            #expect(native.currentItem?.status == .readyToPlay)
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test
    func `local streaming encrypts by default and plaintext consent is revocable`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        fixture.player.disableTrack(.subtitle)
        let playback = fixture.player.externalPlayback

        #expect(!playback.allowsUnencryptedLocalStreaming)
        #expect(try await playback.makePreparationPlan().requiresLocalHLS)
        #if targetEnvironment(simulator)
        // Simulator AVPlayer passes the key URI to the network stack instead of ClearKey.
        await #expect(throws: MPVExternalPlaybackController.localStreamingPermissionRequired) {
            try await playback.start()
        }
        #expect(!playback.controlsPlayback && playback.systemPlayer.currentItem == nil)
        #else
        try await playback.start()
        let secureAsset = try #require(playback.systemPlayer.currentItem?.asset as? AVURLAsset)
        let path = secureAsset.url.deletingLastPathComponent().appendingPathComponent("media.m3u8")
        let (playlist, _) = try await URLSession.shared.data(from: path)
        #expect(String(decoding: playlist, as: UTF8.self).contains("#EXT-X-KEY:METHOD=AES-128"))
        #expect(!playback.allowsUnencryptedLocalStreaming && playback.isPrepared)
        playback.stop()
        #endif
        try await eventually("local playback recovers after encrypted handoff") { fixture.player.isPlaybackReady }

        playback.allowsUnencryptedLocalStreaming = true
        try await playback.start()
        let asset = try #require(playback.systemPlayer.currentItem?.asset as? AVURLAsset)
        let clearPath = asset.url.deletingLastPathComponent().appendingPathComponent("media.m3u8")
        let (clear, _) = try await URLSession.shared.data(from: clearPath)
        #expect(!String(decoding: clear, as: UTF8.self).contains("#EXT-X-KEY"))
        let request = URLRequest(url: asset.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)

        playback.allowsUnencryptedLocalStreaming = false
        #expect(!playback.controlsPlayback && playback.systemPlayer.currentItem == nil)
        try await eventually("revocation closes the stream") {
            await (try? URLSession.shared.data(for: request)) == nil
        }
    }

    @Test(arguments: [false, true])
    func `converted handoff preserves source time and can seek before its first segment`(_ remux: Bool) async throws {
        let fixture = PlaybackFixture()
        defer {
            fixture.close()
        }

        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(8))

        let player = fixture.player

        if remux {
            player.disableTrack(.subtitle)
        }

        let plan = try await player.externalPlayback.makePreparationPlan()

        #expect(plan.method == (remux ? .remuxing : .rendering))
        #expect(plan.requiresLocalHLS)
        #expect(plan.renderingReasons.contains(.subtitles) == !remux)
        #expect(player.isPaused && abs(player.position.seconds - 8) < 0.2)
        #expect(player.externalPlayback.preparationPlan == nil)
        #expect(player.externalPlayback.systemPlayer.currentItem == nil)

        #if targetEnvironment(simulator)
        player.externalPlayback.allowsUnencryptedLocalStreaming = true
        #endif
        try await player.externalPlayback.start()

        #if !targetEnvironment(simulator)
        func keyTag() async throws -> String {
            let asset = try #require(player.externalPlayback.systemPlayer.currentItem?.asset as? AVURLAsset)
            let url = remux ? asset.url.deletingLastPathComponent().appendingPathComponent("media.m3u8") : asset.url
            let (data, _) = try await URLSession.shared.data(from: url)
            let playlist = String(decoding: data, as: UTF8.self)
            let tag = try #require(playlist.split(separator: "\n").first { $0.hasPrefix("#EXT-X-KEY:METHOD=AES-128,") })
            return try String(#require(tag.split(separator: ",").first { $0.hasPrefix("URI=") }))
        }
        let firstKey = try await keyTag()
        #endif
        #expect(player.externalPlayback.preparationPlan == plan)
        #expect(player.externalPlayback.isTranscoding == !remux)
        #expect(player.isPaused)

        #expect(
            abs(player.position.seconds - 8) < 0.2,
            """
            Source position: \(player.position), system time: \(player.externalPlayback.systemPlayer.currentTime()), ranges: \
            \(String(describing: player.externalPlayback.systemPlayer.currentItem?.seekableTimeRanges))
            """
        )

        for target in [Duration.seconds(4), .seconds(2)] {
            let seek = if target == .seconds(4) {
                try await player.seekAndWait(to: target, timeout: .seconds(30))
            } else {
                try await player.seekAndWait(by: target - player.position, precision: .keyframes, timeout: .seconds(30))
            }
            #expect(abs((seek.target - target).seconds) < 0.05)
            #expect(
                abs((seek.position - target).seconds) < 0.2,
                """
                Seek result: \(seek), system time: \(player.externalPlayback.systemPlayer.currentTime()), ranges: \
                \(String(describing: player.externalPlayback.systemPlayer.currentItem?.seekableTimeRanges))
                """
            )
            #expect(player.externalPlayback.isPrepared && player.isPaused)
        }

        #if !targetEnvironment(simulator)
        #expect(try await keyTag() != firstKey)
        #expect(!player.externalPlayback.allowsUnencryptedLocalStreaming)
        #endif
        #expect(player.currentChapterIndex == 0)
        player.setMuted(true)
        player.play()
        try await eventually("converted source advances", timeout: .seconds(15)) {
            player.position.seconds > 2.4
        }
        player.pause()

        let position = player.position

        player.externalPlayback.stop()

        #expect(player.externalPlayback.preparationPlan == nil)

        #expect(!player.externalPlayback.allowsUnencryptedLocalStreaming)
        try await eventually("conversion handed back to mpv") {
            player.isPaused && abs(player.position.seconds - position.seconds) < 0.2
        }
    }

    @Test
    func `missing source during an external seek reports the restart failure and restores local control`() async throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let source = files.url.appendingPathComponent("movie.mkv")
        try FileManager.default.copyItem(at: TestPaths.multitrackMedia, to: source)

        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(source, at: .seconds(8))
        player.disableTrack(.subtitle)
        let playback = player.externalPlayback
        playback.allowsUnencryptedLocalStreaming = true
        try await playback.start()
        try #require(playback.preparationPlan?.requiresLocalHLS == true)
        try FileManager.default.removeItem(at: source)

        // Seeking before the packaged window must reopen the source.
        do {
            _ = try await player.seekAndWait(to: .seconds(2), precision: .keyframes)
            Issue.record("Rebuilding the window succeeded after its source disappeared")
        } catch let error as MPVPlayerError {
            guard case .externalPlaybackFailed = error else { throw error }

            #expect(playback.lastError == error)
        }
        #expect(!playback.controlsPlayback && playback.systemPlayer.currentItem == nil)
    }

    @Test(arguments: SeekInterruption.allCases)
    func `external seek interruption preserves the latest requested window`(_ interruption: SeekInterruption) async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(8))
        player.disableTrack(.subtitle)
        let playback = player.externalPlayback
        playback.allowsUnencryptedLocalStreaming = true
        try await playback.start()

        let target = Duration.seconds(4)
        let seek = Task {
            try await player.seekAndWait(
                to: target,
                precision: .keyframes,
                timeout: interruption == .timeout ? .nanoseconds(1) : .seconds(30)
            )
        }
        if interruption == .timeout {
            await #expect(throws: MPVPlayerError.seekTimedOut) { try await seek.value }
        } else {
            try await eventually("seek starts rebuilding the HLS window", pollInterval: .milliseconds(1)) { playback.isPreparing }
            if interruption == .cancel {
                seek.cancel()
            } else {
                let replacement = try await player.seekAndWait(by: .seconds(-1), precision: .keyframes, timeout: .seconds(30))
                #expect(replacement.target == .seconds(3))
            }
            await #expect(throws: CancellationError.self) { try await seek.value }
        }

        // Canceling the wait leaves the accepted seek in effect. Only a newer seek changes the target.
        let expected = interruption == .supersede ? .seconds(3) : target
        try await eventually("the latest window is prepared at its source time", timeout: .seconds(30)) {
            playback.isPrepared && player.isPaused && abs((player.position - expected).seconds) < 0.2
        }
        #expect(playback.lastError == nil)
    }

    @Test
    func `cancelling preparation restores local playback`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        let task = Task { try await player.externalPlayback.start() }
        task.cancel()

        do {
            try await task.value

            Issue.record("Cancelled preparation succeeded")
        } catch is CancellationError {} catch { throw error }

        #expect(!player.externalPlayback.isPreparing)
        #expect(!player.externalPlayback.isPrepared)
        #expect(player.externalPlayback.systemPlayer.currentItem == nil)
        #expect(player.externalPlayback.lastError == nil)
        #expect(player.externalPlayback.preparationPlan == nil)
        try await eventually("cancelled handoff restored") { player.isPaused && abs(player.position.seconds - 1) < 0.2 }
    }

    @Test
    func `an already cancelled alternate preparation leaves a prepared item alone`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mp4"))
        let playback = fixture.player.externalPlayback
        try await playback.start()
        let item = try #require(playback.systemPlayer.currentItem)
        let task = Task { try await playback.start(using: TestPaths.baselineMedia) }
        task.cancel()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(playback.isPrepared && playback.systemPlayer.currentItem === item)
        #expect(playback.lastError == nil)
    }

    @Test
    func `failed alternate rendition restores the original source`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player

        do {
            try await player.externalPlayback.start(using: URL(fileURLWithPath: "/missing-external-playback.mp4"))

            Issue.record("Missing rendition succeeded")
        } catch { #expect(error is MPVPlayerError) }

        #expect(!player.externalPlayback.isPrepared)
        #expect(player.externalPlayback.lastError != nil)
        #expect(player.externalPlayback.preparationPlan == nil)
        try await eventually("failed handoff restored") { player.isPaused && abs(player.position.seconds - 1) < 0.2 }

        #expect(player.mediaInformation.sourceURL == TestPaths.baselineMedia)
        player.externalPlayback.clearLastError()
        #expect(player.externalPlayback.lastError == nil)
        #expect(!player.externalPlayback.isPrepared)
    }

    @Test(arguments: [false, true])
    func `route selection defers packaging and disconnect restores custom playback`(videoActivityChangesFirst: Bool) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            logLevel: .info,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(8))
        fixture.player.disableTrack(.subtitle)

        let playback = fixture.player.externalPlayback
        playback.allowsUnencryptedLocalStreaming = true
        playback.updateAirPlayRoute(isSelected: false, retry: true)
        await Task.yield()

        #expect(!playback.isPreparing && !playback.isPrepared)
        #expect(playback.systemPlayer.currentItem == nil)

        playback.updateAirPlayRoute(isSelected: true)
        playback.updateAirPlayRoute(isSelected: true, retry: true)
        try await eventually("selected route prepares media", timeout: .seconds(30)) { playback.isPrepared }

        let item = try #require(playback.systemPlayer.currentItem)

        #expect(!playback.isTranscoding)
        #expect(fixture.player.isPaused)
        playback.updateAirPlayRoute(isSelected: true, retry: true)
        await Task.yield()

        #expect(playback.systemPlayer.currentItem === item)

        // Move outside the initial HLS window, then disconnect while paused.
        // The local renderer is still parked at eight seconds until handback.
        _ = try await fixture.player.seekAndWait(to: .seconds(2), timeout: .seconds(30))
        let window = try #require(playback.systemPlayer.currentItem)
        try await eventually("rebuilt HLS window includes the next second") {
            window.seekableTimeRanges.contains { $0.timeRangeValue.duration.seconds > 1 }
        }
        let landed = try await fixture.player.seekAndWait(to: .seconds(3), timeout: .seconds(30)).position
        try #require(abs(landed.seconds - 3) < 0.2)
        try #require(playback.systemPlayer.currentItem === window)
        playback.updateExternalVideoActivity(isActive: true)
        let marker = "LOCAL_PAUSED_POSITION="
        var localPosition: Double?
        fixture.player.logHandler = { message in
            let text = message.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix(marker) {
                let fields = text.dropFirst(marker.count).split(separator: "/")
                if fields.count == 3, fields[0] == "yes", fields[1] == "no" {
                    localPosition = Double(fields[2])
                }
            }
        }
        // AVPlayer switches back to its local clock when the receiver leaves.
        // Deliver both notification orders without requiring a receiver on CI.
        playback.systemPlayer.replaceCurrentItem(with: AVPlayerItem(asset: window.asset))
        try #require(abs(playback.systemPlayer.currentTime().seconds) < 0.05)
        if videoActivityChangesFirst {
            playback.updateExternalVideoActivity(isActive: false)
            playback.updateAirPlayRoute(isSelected: false)
        } else {
            playback.updateAirPlayRoute(isSelected: false)
            playback.updateExternalVideoActivity(isActive: false)
        }

        #expect(!playback.isPreparing && !playback.isPrepared)
        #expect(playback.systemPlayer.currentItem == nil)

        try await eventually("paused mpv has completed the seek to the receiver's position") {
            fixture.player.executeCommand("expand-properties", arguments: ["print-text", marker + "${pause}/${seeking}/${=time-pos}"])
            return fixture.player.isPlaybackReady && fixture.player.state == .paused
                && abs(fixture.player.position.seconds - landed.seconds) < 0.2
                && localPosition.map { abs($0 - landed.seconds) < 0.2 } == true
        }
    }

    @Test(arguments: ["audio-pcm.wav", "audio-alac.m4a", "audio-adts.aac", "codecs-album.m4a"])
    func `audio only route handoff keeps playable music direct and resumes from pause`(_ name: String) async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        let source = try TestPaths.testMedia(name)
        player.load(source, playAutomatically: false)
        try await eventually("headless audio is paused and ready") {
            player.state == .paused && player.audioTracks.contains(where: \.isSelected)
        }

        let playback = player.externalPlayback
        #expect(playback.isAudioOnly)
        if name == "codecs-album.m4a" {
            #expect(player.videoTracks.contains { $0.isStillImage })
        }
        #expect(try await playback.makePreparationPlan() == .direct)
        player.setMuted(true)
        #if os(iOS) || os(tvOS)
        let expectedPolicy = selectedAirPlayPolicy ?? .longFormAudio
        #endif
        playback.updateAirPlayRoute(isSelected: true)
        try await eventually("audio route prepares the original asset") { playback.isPrepared }
        #expect(playback.preparationPlan == .direct)
        #expect((playback.systemPlayer.currentItem?.asset as? AVURLAsset)?.url == source)
        #if os(iOS) || os(tvOS)
        #expect(AVAudioSession.sharedInstance().routeSharingPolicy == expectedPolicy)
        #endif
        player.play()
        try await eventually("direct audio clock advances") { player.position > .milliseconds(300) }
        player.pause()
        let paused = player.position
        #expect(player.isPaused)
        #expect(playback.systemPlayer.rate == 0)
        player.play()
        try await eventually("direct audio resumes") { player.position > paused + .milliseconds(300) }
        player.pause()
        let resumePosition = player.position
        playback.updateAirPlayRoute(isSelected: false)
        try await eventually("mpv resumes the same music paused") {
            player.state == .paused && abs((player.position - resumePosition).seconds) < 0.2
        }
    }

    @Test
    func `external audio navigates fractional chapter boundaries and publishes the source chapter`() async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        try player.load(TestPaths.testMedia("codecs-album.m4a"), playAutomatically: false)
        try await eventually("album chapters are available") {
            player.state == .paused && player.isSeekable && player.mediaInformation.chapters.count == 3
        }
        try await player.externalPlayback.start()
        try await eventually("the system player can seek in the album") {
            player.isSeekable && player.state == .paused && player.currentChapterIndex == 0
        }
        let chapters = player.mediaInformation.chapters
        #expect(player.externalChapterIndex(at: chapters[1].startTime - .nanoseconds(1)) == 0)
        #expect(player.externalChapterIndex(at: chapters[1].startTime) == 1)

        let events = player.makeEventStream()
        var changes: [Int?] = []
        let observer = Task {
            for await event in events {
                if case let .chapterChanged(index) = event.change {
                    changes.append(index)
                }
            }
        }
        defer { observer.cancel() }

        func expectChapter(_ index: Int) async throws {
            try await eventually("external playback reaches chapter \(index)") {
                player.state == .paused && player.currentChapterIndex == index
                    && abs((player.position - chapters[index].startTime).seconds) < 0.01
            }
        }

        player.seekToPreviousChapter()
        #expect(player.state == .paused && player.currentChapterIndex == 0)
        player.seekToNextChapter()
        try await expectChapter(1)
        player.seekToNextChapter()
        try await expectChapter(2)
        player.seekToNextChapter()
        #expect(player.state == .paused && player.currentChapterIndex == 2)
        player.seekToPreviousChapter()
        try await expectChapter(1)
        try await eventually("chapter events follow navigation") { changes == [1, 2, 1] }
        var replay = player.makeEventStream().makeAsyncIterator()
        guard case let .snapshot(snapshot) = await replay.next()?.change else {
            Issue.record("Missing external playback snapshot")
            return
        }

        #expect(snapshot.currentChapterIndex == 1 && snapshot.isPaused)
        #expect(player.lastError == nil)
    }

    @Test(arguments: ["vid", "video"])
    func `audio only handoff preserves disabled video in an otherwise playable movie`(_ option: String) async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: [option: "no", "sid": "no", "ao": "null"]))
        defer { player.stop() }
        player.load(TestPaths.baselineMedia, playAutomatically: false)
        try await eventually("the movie loads headless as audio") {
            player.state == .paused && !player.videoTracks.isEmpty && player.audioTracks.contains(where: \.isSelected)
        }
        let playback = player.externalPlayback
        #expect(playback.isAudioOnly)
        let options = await player.externalPlaybackOptions()
        #expect(options.videoIndex == -2)
        #expect(try await playback.makePreparationPlan().method == .remuxing)
        let stream = try MPVHLSStream(startTime: .zero)
        do {
            _ = try await stream.start(source: TestPaths.baselineMedia, packaging: options, advertisedHost: "127.0.0.1")
            #expect(stream.packagingInfo?.hasVideo == false)
            #expect(stream.packagingInfo?.audioCopied == true)
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test
    func `video only handoff preserves disabled audio in an otherwise playable movie`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.baselineMedia)
        try #require(player.audioTracks.contains { $0.isSelected })
        player.disableTrack(.subtitle)
        player.setAudioDelay(.milliseconds(250))
        player.disableTrack(.audio)
        try await eventually("audio is disabled locally") { !player.audioTracks.contains { $0.isSelected } }
        let playback = player.externalPlayback
        #expect(try await playback.makePreparationPlan().method == .remuxing)
        playback.allowsUnencryptedLocalStreaming = true
        try await playback.start()
        #expect(playback.preparationPlan?.method == .remuxing)
        let item = try #require(playback.systemPlayer.currentItem)
        let enabledAudio = item.tracks.filter { $0.assetTrack?.mediaType == .audio && $0.isEnabled }
        #expect(enabledAudio.isEmpty)
    }

    @Test(arguments: [false, true])
    func `movie handoff packages a choice between embedded audio tracks`(hasVideo: Bool) {
        var tracks = [MPVMediaTrack(id: 1, type: .audio, isSelected: true)]
        if hasVideo {
            tracks.append(.init(id: 1, type: .video, isSelected: true))
        }
        let options = MPVMediaPackagingOptions()
        #expect(!MPVExternalPlaybackController.requiresTrackPackaging(tracks, options: options))
        tracks.append(.init(id: 2, type: .audio, isExternal: true))
        #expect(!MPVExternalPlaybackController.requiresTrackPackaging(tracks, options: options))
        tracks.append(.init(id: 3, type: .audio))
        #expect(MPVExternalPlaybackController.requiresTrackPackaging(tracks, options: options))
    }

    @Test(arguments: [false, true])
    func `audio only handoff plays the selected track in a multilingual music file`(alternate: Bool) async throws {
        let source = try TestPaths.testMedia("audio-multitrack.m4a")
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        player.load(source, playAutomatically: false)
        try await eventually("the music file exposes both languages") { player.state == .paused && player.audioTracks.count == 2 }
        if alternate {
            let track = try #require(player.audioTracks.first { $0.codec == "aac" && !$0.isSelected })
            player.selectTrack(track.id)
            try await eventually("alternate audio selection is active") { player.audioTracks.first { $0.isSelected }?.id == track.id }
        }
        #expect(try await player.externalPlayback.makePreparationPlan().method == .remuxing)
        let options = await player.externalPlaybackOptions()
        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)
        do {
            let url = try await stream.start(source: source, packaging: options, advertisedHost: "127.0.0.1")
            let file = try await downloadFirstFragment(from: url)
            defer { try? FileManager.default.removeItem(at: file) }
            let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio)
            let track = try #require(tracks.first)
            let description = try #require(try await track.load(.formatDescriptions).first)
            let audio = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
            #expect(audio.mFormatID == (alternate ? kAudioFormatMPEG4AAC : kAudioFormatAppleLossless))
            #expect(audio.mChannelsPerFrame == (alternate ? 1 : 2))
            #expect(stream.packagingInfo?.audioCopied == true)
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test(arguments: [false, true])
    func `a route selected before or during a load waits for the paused source`(beforeLoad: Bool) async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        let player = fixture.player
        let playback = player.externalPlayback
        if beforeLoad {
            playback.updateAirPlayRoute(isSelected: true)
        }

        player.load(TestPaths.baselineMedia, playAutomatically: false, startTime: .seconds(2))
        if !beforeLoad {
            playback.updateAirPlayRoute(isSelected: true)
        }
        #expect(!playback.controlsPlayback)
        try await expectDirectHandoff(player, source: TestPaths.baselineMedia, paused: true)
        #expect(abs(player.position.seconds - 2) < 0.2)
    }

    @Test(arguments: [false, true])
    func `a stopped source ignores queued and late route selections until replay`(lateSelection: Bool) async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()
        let player = fixture.player
        let playback = player.externalPlayback
        if !lateSelection {
            playback.updateAirPlayRoute(isSelected: true)
        }
        player.stop()
        if lateSelection {
            playback.updateAirPlayRoute(isSelected: true)
        }

        // Stopping retains the source and tracks. Neither should trigger a handoff.
        try await Task.sleep(for: .milliseconds(200))
        #expect(player.state == .stopped)
        #expect(!playback.controlsPlayback && playback.systemPlayer.currentItem == nil)
        #expect(playback.lastError == nil)

        player.play()
        try await expectDirectHandoff(player, source: TestPaths.baselineMedia, paused: false)
    }

    @Test
    func `duplicate route notifications and local readiness do not retry denied streaming`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let player = fixture.player
        let playback = player.externalPlayback
        playback.updateAirPlayRoute(isSelected: true)
        try await rejectEncryptedItem(playback)
        try await eventually("the permission request returns playback to mpv") {
            playback.lastError == MPVExternalPlaybackController.localStreamingPermissionRequired
                && !playback.controlsPlayback && player.isPlaybackReady && player.isPaused
        }

        let generation = player.generation
        playback.updateAirPlayRoute(isSelected: true)
        _ = try await player.seekAndWait(to: .seconds(2))
        playback.updateAirPlayRoute(isSelected: true)
        // Another failed handoff would start another local playback generation.
        try await Task.sleep(for: .milliseconds(200))
        #expect(player.generation == generation)
        #expect(!playback.controlsPlayback && playback.systemPlayer.currentItem == nil)
        #expect(playback.lastError == MPVExternalPlaybackController.localStreamingPermissionRequired)
        playback.updateAirPlayRoute(isSelected: false)
        #expect(playback.lastError == nil)
    }

    @Test(arguments: [false, true])
    func `streaming consent preserves the latest intent without starting local audio`(pauseBeforeAllowing: Bool) async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        let player = fixture.player
        let playback = player.externalPlayback
        playback.updateAirPlayRoute(isSelected: true)
        player.load(TestPaths.multitrackMedia, playAutomatically: true)
        try await rejectEncryptedItem(playback)
        try await eventually("only the receiver may autoplay after permission") {
            playback.lastError == MPVExternalPlaybackController.localStreamingPermissionRequired
                && !playback.controlsPlayback && player.isPlaybackReady && player.isPaused
        }

        if pauseBeforeAllowing {
            player.pause()
        } else {
            playback.clearLastError()
            player.play()
            #expect(playback.lastError == MPVExternalPlaybackController.localStreamingPermissionRequired)
            #expect(player.isPaused && !playback.controlsPlayback)
        }
        playback.clearLastError()
        playback.allowsUnencryptedLocalStreaming = true
        try await playback.start()
        try await eventually("the receiver honors the latest transport request") {
            playback.isPrepared && player.state == (pauseBeforeAllowing ? .paused : .playing)
        }
        #expect(player.isPaused == pauseBeforeAllowing)
    }

    @Test
    func `receiver failure pauses locally and Play retries the selected route`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        let player = fixture.player
        let playback = player.externalPlayback
        let movie = try TestPaths.testMedia("video-h264-long-gop.mp4")
        playback.updateAirPlayRoute(isSelected: true)
        player.load(movie, playAutomatically: true)
        try await expectDirectHandoff(player, source: movie, paused: false)

        let item = try #require(playback.systemPlayer.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        try await eventually("the failed receiver leaves local playback paused") {
            playback.lastError != nil && !playback.controlsPlayback && player.isPlaybackReady && player.state == .paused
        }
        #expect(player.isPaused && playback.systemPlayer.currentItem == nil)

        playback.clearLastError()
        player.play()
        try await expectDirectHandoff(player, source: movie, paused: false)
        #expect(playback.systemPlayer.currentItem !== item)
    }

    @Test(arguments: [false, true])
    func `disconnect cancels queued or running route preparation`(_ running: Bool) async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)

        let playback = fixture.player.externalPlayback
        playback.allowsUnencryptedLocalStreaming = true
        playback.updateAirPlayRoute(isSelected: true)

        if running {
            try await eventually("route preparation starts") { playback.isPreparing || playback.isPrepared }
        }

        playback.updateAirPlayRoute(isSelected: false)

        // Allow queued cancellation and teardown updates to arrive before checking the final state.
        try await Task.sleep(for: .milliseconds(200))

        #expect(!playback.isPreparing && !playback.isPrepared)
        #expect(playback.systemPlayer.currentItem == nil)
        #expect(playback.lastError == nil)
        #expect(fixture.player.isPaused)
    }

    @Test
    func `media replacement redirects a queued handoff to the new source`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mp4"))

        let player = fixture.player
        player.externalPlayback.updateAirPlayRoute(isSelected: true)
        player.load(TestPaths.baselineMedia, playAutomatically: true)
        try await expectDirectHandoff(player, source: TestPaths.baselineMedia, paused: false)
    }

    @Test
    func `one route follows album artwork to moving video and back`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        let player = fixture.player
        let playback = player.externalPlayback
        let album = try TestPaths.testMedia("codecs-album.m4a")
        player.load(album, playAutomatically: false)
        try await eventually("the album is ready") { player.isPlaybackReady }
        playback.updateAirPlayRoute(isSelected: true)
        try await expectDirectHandoff(player, source: album, paused: true)
        #expect(playback.isAudioOnly && player.videoTracks.contains { $0.isStillImage })

        player.load(TestPaths.baselineMedia, playAutomatically: true)
        try await expectDirectHandoff(player, source: TestPaths.baselineMedia, paused: false)
        #expect(!playback.isAudioOnly)

        player.load(album, playAutomatically: false)
        try await expectDirectHandoff(player, source: album, paused: true)
        #expect(playback.isAudioOnly)
    }

    @Test
    func `Matroska remuxes to fragmented MP4 HLS with playable segments`() async throws {
        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)

        do {
            let url = try await stream.start(
                source: TestPaths.multitrackMedia,
                options: ["sid": "no", "cookies": "no"],
                advertisedHost: "127.0.0.1"
            )
            let (data, response) = try await URLSession.shared.data(from: url)

            #expect((response as? HTTPURLResponse)?.statusCode == 200)

            let playlist = String(decoding: data, as: UTF8.self)

            #expect(playlist.hasPrefix("#EXTM3U"))
            #expect(playlist.components(separatedBy: "AVERAGE-BANDWIDTH=").count == 2)
            #expect(stream.packagingInfo?.videoCopied == true)
            #expect(stream.packagingInfo?.audioCopied == true)
            #expect(!stream.isTranscoding)

            let mediaURL = url.deletingLastPathComponent().appendingPathComponent("media.m3u8")
            let (mediaData, _) = try await URLSession.shared.data(from: mediaURL)
            let mediaPlaylist = String(decoding: mediaData, as: UTF8.self)

            #expect(mediaPlaylist.contains("#EXT-X-MAP:URI=\"init.mp4\""))

            let name = try #require(mediaPlaylist.split(separator: "\n").first { $0.hasSuffix(".m4s") })
            let segment = try #require(URL(string: String(name), relativeTo: url))
            let (bytes, segmentResponse) = try await URLSession.shared.data(from: segment)

            #expect((segmentResponse as? HTTPURLResponse)?.statusCode == 200)
            #expect(bytes.count > 188)
            #expect(String(decoding: bytes[4 ..< 8], as: UTF8.self) == "styp")

            let asset = AVURLAsset(url: url)

            #expect(try await asset.load(.isPlayable))
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test(arguments: ["audio-alac.m4a", "audio-flac.flac"], [false, true])
    func `lossless audio remuxes unless the receiver needs AAC`(_ name: String, forceAAC: Bool) async throws {
        let source = try TestPaths.testMedia(name)
        var options = MPVMediaPackagingOptions()
        if forceAAC {
            options.input["mpvui-force-audio-transcode"] = "1"
        }
        let plan = try await MPVMediaPackager().inspect(source: source, startTime: .zero, options: options)
        #expect(plan.method == (forceAAC ? .audioTranscoding : .remuxing))

        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)
        do {
            let url = try await stream.start(source: source, packaging: options, advertisedHost: "127.0.0.1")
            #expect(stream.preparationPlan == plan)
            #expect(stream.packagingInfo?.isLosslessAudioRemux == !forceAAC)

            let flac = name.hasSuffix(".flac")
            let codec = forceAAC ? "mp4a.40.2" : (flac ? "fLaC" : "alac")
            let (master, _) = try await URLSession.shared.data(from: url)
            #expect(String(decoding: master, as: UTF8.self).contains("CODECS=\"\(codec)\""))

            let file = try await downloadFirstFragment(from: url)
            defer { try? FileManager.default.removeItem(at: file) }
            let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio)
            let track = try #require(tracks.first)
            let description = try #require(try await track.load(.formatDescriptions).first)
            let audio = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
            let losslessFormat = flac ? kAudioFormatFLAC : kAudioFormatAppleLossless
            #expect(audio.mFormatID == (forceAAC ? kAudioFormatMPEG4AAC : losslessFormat))
            #expect(audio.mSampleRate == 48000 && audio.mChannelsPerFrame == 2)
            #expect(try await AVURLAsset(url: url).load(.isPlayable))
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test(arguments: [
        ("audio-adts.aac", "mp4a.40.2", Data([0x11, 0x90])),
        ("codecs-he-aac.aac", "mp4a.40.5", Data([0x13, 0x10, 0x56, 0xE5, 0x98])),
        ("codecs-he-aac-v2.aac", "mp4a.40.29", Data([0x13, 0x08, 0x56, 0xE5, 0x9D, 0x48, 0x80])),
    ])
    func `ADTS remux signals the AAC profile and preserves the compressed payload`(
        _ name: String,
        codec: String,
        configuration: Data
    ) async throws {
        let source = try TestPaths.testMedia(name)
        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)
        do {
            let url = try await stream.start(source: source, options: [:], advertisedHost: "127.0.0.1")
            #expect(stream.preparationPlan?.method == .remuxing)
            let (master, _) = try await URLSession.shared.data(from: url)
            #expect(String(decoding: master, as: UTF8.self).contains("CODECS=\"\(codec)\""))

            let file = try await downloadFirstFragment(from: url)
            defer { try? FileManager.default.removeItem(at: file) }
            let bytes = try Data(contentsOf: file)
            let descriptor = try #require(bytes.range(of: Data("esds".utf8)))
            let payload = try #require(bytes.range(of: Data("mdat".utf8)))
            try #require(descriptor.upperBound <= payload.lowerBound)
            // HE-AAC uses the same SBR and parametric stereo sync extensions as the paired M4A fixtures.
            #expect(bytes[descriptor.upperBound ..< payload.lowerBound].range(of: configuration) != nil)

            // The fixtures have seven-byte ADTS headers. Compare the entire first AAC frame without that header.
            let input = try Data(contentsOf: source)
            try #require(input.count >= 7)
            let length = (input[3 ... 5].reduce(0) { ($0 << 8) | Int($1) } >> 5) & 0x1FFF
            try #require(length > 7 && length <= input.count)
            #expect(bytes[payload.upperBound...].starts(with: input[7 ..< length]))
            #expect(try await AVURLAsset(url: url).load(.isPlayable))
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test
    func `unsupported selected audio converts while video stays compressed`() async throws {
        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)

        do {
            var options = MPVMediaPackagingOptions(mpv: ["sid": "no"])
            options.audioIndex = 2 // Stream 2 contains the second audio track, encoded as Opus.

            let plan = try await MPVMediaPackager().inspect(source: TestPaths.multitrackMedia, startTime: .zero, options: options)
            let url = try await stream.start(source: TestPaths.multitrackMedia, packaging: options, advertisedHost: "127.0.0.1")

            #expect(plan.method == .audioTranscoding)
            #expect(stream.preparationPlan == plan)
            #expect(stream.packagingInfo?.videoCopied == true)
            #expect(stream.packagingInfo?.audioCopied == false)

            let file = try await downloadFirstFragment(from: url)
            defer { try? FileManager.default.removeItem(at: file) }

            let audio = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio)

            let track = try #require(audio.first)
            let descriptions = try await track.load(.formatDescriptions)

            #expect(try CMFormatDescriptionGetMediaSubType(#require(descriptions.first)) == kAudioFormatMPEG4AAC)
            #expect(try await AVURLAsset(url: url).load(.isPlayable))
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test
    func `unsupported video converts while Dolby surround stays compressed`() async throws {
        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)

        do {
            let url = try await stream.start(
                source: TestPaths.testMedia("video-vp9-ac3.mkv"),
                options: ["sid": "no"],
                advertisedHost: "127.0.0.1"
            )

            #expect(stream.packagingInfo?.videoCopied == false)
            #expect(stream.packagingInfo?.audioCopied == true)
            #expect(stream.preparationPlan?.method == .videoTranscoding)

            let file = try await downloadFirstFragment(from: url)
            defer { try? FileManager.default.removeItem(at: file) }

            let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio)

            let track = try #require(tracks.first)
            let descriptions = try await track.load(.formatDescriptions)

            let format = try #require(descriptions.first)
            let audio = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee)
            #expect(audio.mChannelsPerFrame == 6)
            #expect(audio.mFormatID == kAudioFormatAC3)
            #expect(try await AVURLAsset(url: url).load(.isPlayable))
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test(arguments: ["audio-ac3-5.1.mka", "audio-eac3-5.1.mka", "audio-pcm-5.1.mka", "audio-pcm-7.1.mka"])
    func `surround audio is copied or converted without a stereo downmix`(_ name: String) async throws {
        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)

        do {
            let url = try await stream.start(source: TestPaths.testMedia(name), options: ["sid": "no"], advertisedHost: "127.0.0.1")

            #expect(stream.packagingInfo?.audioCopied == !name.contains("pcm"))

            let file = try await downloadFirstFragment(from: url)
            defer { try? FileManager.default.removeItem(at: file) }

            let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .audio)

            let track = try #require(tracks.first)
            let descriptions = try await track.load(.formatDescriptions)

            let format = try #require(descriptions.first)
            let audio = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee)
            #expect(audio.mChannelsPerFrame == (name.contains("7.1") ? 8 : 6))

            let codec: AudioFormatID = name.contains("pcm") ? kAudioFormatMPEG4AAC : name
                .contains("eac3") ? kAudioFormatEnhancedAC3 : kAudioFormatAC3

            #expect(audio.mFormatID == codec)
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test(arguments: ["color-hdr10.mkv", "color-hlg.mkv", "dolby-vision-p5-hls.mp4", "dolby-vision-p81-hls.mp4", "dolby-vision-p84.mp4"])
    func `HEVC remux preserves HDR signaling`(_ name: String) async throws {
        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)

        do {
            let url = try await stream.start(source: TestPaths.testMedia(name), options: ["sid": "no"], advertisedHost: "127.0.0.1")

            #expect(stream.packagingInfo?.videoCopied == true)
            #expect(!stream.isTranscoding)

            let (data, _) = try await URLSession.shared.data(from: url)
            let master = String(decoding: data, as: UTF8.self)
            let hlg = name.contains("hlg") || name.contains("p84")

            #expect(master.contains("VIDEO-RANGE=\(hlg ? "HLG" : "PQ")"))

            let file = try await downloadFirstFragment(from: url)
            defer { try? FileManager.default.removeItem(at: file) }

            let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)

            let track = try #require(tracks.first)
            let descriptions = try await track.load(.formatDescriptions)

            let format = try #require(descriptions.first)
            let profile5 = name.contains("p5")
            let codec = profile5 ? kCMVideoCodecType_DolbyVisionHEVC : kCMVideoCodecType_HEVC
            #expect(CMFormatDescriptionGetMediaSubType(format) == codec)

            if !profile5 {
                let transfer = CMFormatDescriptionGetExtension(
                    format,
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction
                ) as? String

                #expect(transfer ==
                    (hlg ? kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG :
                        kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ) as String)
            }

            let bytes = try Data(contentsOf: file)

            if name == "color-hdr10.mkv" {
                #expect(bytes.range(of: Data("mdcv".utf8)) != nil)
                #expect(bytes.range(of: Data("clli".utf8)) != nil)
            }

            if name.hasPrefix("dolby-") {
                #expect(bytes.range(of: Data((profile5 ? "dvcC" : "dvvC").utf8)) != nil)
                #expect(master.contains(profile5 ? "CODECS=\"dvh1.05." : "CODECS=\"hvc1."))
                #expect(master.contains("SUPPLEMENTAL-CODECS=\"dvh1.08.") == !profile5)
            }

            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test
    func `paused native packaging can be cancelled without waiting for playback`() async throws {
        let packager = MPVMediaPackager()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        packager.start(
            source: TestPaths.multitrackMedia,
            playlist: directory.appendingPathComponent("media.m3u8"),
            startTime: .zero,
            options: .init()
        )

        for await update in packager.updates {
            if case .prepared = update {
                break
            }

            if case let .failed(message) = update {
                Issue.record("Preparation failed: \(message)")
                await packager.stop()
                return
            }
        }

        let start = ContinuousClock.now

        await packager.stop()

        #expect(ContinuousClock.now - start < .seconds(3))
    }

    @Test(arguments: ["baseline.mp4", "dolby-vision-p84.mp4"])
    func `remux copies compressed video packets exactly`(_ name: String) async throws {
        let stream = try MPVHLSStream(startTime: .zero, allowsUnencryptedStreaming: true)

        do {
            let url = try await stream.start(source: TestPaths.testMedia(name), options: ["sid": "no"], advertisedHost: "127.0.0.1")
            let file = try await downloadFirstFragment(from: url)
            defer { try? FileManager.default.removeItem(at: file) }

            let original = try await compressedSamples(from: TestPaths.testMedia(name))
            let remuxed = try await compressedSamples(from: file)

            #expect(original.count == 5)
            #expect(original == remuxed)
            await stream.stop()
        } catch {
            await stream.stop()
            throw error
        }
    }

    @Test
    func `direct handoff preserves controls and returns to the original source`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        player.disableTrack(.subtitle)

        let plan = try await player.externalPlayback.makePreparationPlan()
        #expect(plan.method == .directPlayback && !plan.requiresLocalHLS && !plan.isTranscoding)
        #expect(!plan.requiresForeground && plan.renderingReasons.isEmpty)
        #expect(!player.externalPlayback.controlsPlayback)
        #if os(iOS)
        // A movie opened on a local route should discover shared video receivers.
        let expectedPolicy = selectedAirPlayPolicy ?? .longFormVideo
        #endif
        try await player.externalPlayback.start()
        #if os(iOS)
        #expect(AVAudioSession.sharedInstance().routeSharingPolicy == expectedPolicy)
        #endif

        #expect(player.externalPlayback.preparationPlan == plan)
        #expect(player.externalPlayback.isPrepared)
        #expect(!player.externalPlayback.isTranscoding)
        #expect(player.isPaused)
        player.setVolume(23)
        player.setMuted(true)

        #expect(player.externalPlayback.systemPlayer.volume == 0.23)
        #expect(player.externalPlayback.systemPlayer.isMuted)
        let target = Duration.seconds(3.5)
        let seek = try await player.seekAndWait(to: target, precision: .keyframes)
        #expect(seek.target == target)
        #expect(abs(seek.position.seconds - player.externalPlayback.systemPlayer.currentTime().seconds) < 0.2)
        player.seek(to: .seconds(2))
        try await eventually("system seek") { abs(player.position.seconds - 2) < 0.2 && player.state == .paused }
        player.externalPlayback.stop()
        try await eventually("local playback restored") { player.isPaused && abs(player.position.seconds - 2) < 0.2 }

        #expect(!player.externalPlayback.isPrepared)
        #expect(player.mediaInformation.sourceURL == TestPaths.baselineMedia)
    }

    @Test
    func `audio controls honor a receiver pause before the next clock sample`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        player.setMuted(true)
        try await fixture.loadPaused()
        try await player.externalPlayback.start(using: TestPaths.baselineMedia)
        let systemPlayer = player.externalPlayback.systemPlayer
        player.play()
        try await eventually("external player is running") { player.state == .playing }

        // Deliver the remote pause and the local settings before monitoring runs.
        systemPlayer.pause()
        player.setVolume(28)
        player.setMuted(true)
        player.setPlaybackRate(1.25)
        #expect(systemPlayer.rate == 0)
        try await eventually("receiver pause is reflected locally") { player.isPaused && player.state == .paused }
        systemPlayer.play()
        #expect(systemPlayer.rate == 1.25)
        player.setPlaybackRate(1.5)
        #expect(systemPlayer.rate == 1.5)
    }

    @Test
    func `receiver clock updates keep timing and event replay in sync`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        player.setMuted(true)
        try await fixture.loadPaused()
        try await player.externalPlayback.start(using: TestPaths.baselineMedia)

        let events = player.makeEventStream()
        var volumes: [Double] = []
        let observer = Task {
            for await event in events {
                if case let .audioChanged(volume, _, _) = event.change {
                    volumes.append(volume)
                }
            }
        }
        defer { observer.cancel() }
        var timing = player.makeTimingStream().makeAsyncIterator()
        let duration = player.duration + .seconds(1)
        for second in [1, 2, 2] {
            player.updateExternalPlayback(position: .seconds(second), duration: duration, seekable: true, paused: true, state: .paused)
        }
        let latest = await timing.next()
        #expect(latest?.position == .seconds(2))
        #expect(latest?.duration == duration)
        #expect(player.mediaInformation.duration == duration)
        var replay = player.makeEventStream().makeAsyncIterator()
        guard case let .snapshot(snapshot) = await replay.next()?.change else {
            Issue.record("Missing external playback snapshot")
            return
        }

        #expect(snapshot.position == .seconds(2))
        #expect(snapshot.mediaInformation.duration == duration)
        player.setVolume(17)
        player.setVolume(17)
        player.setVolume(29)
        try await eventually("distinct volume changes arrive in order between clock samples") { volumes == [17, 29] }
    }

    @Test
    func `direct keyframe seeks respect signed offsets and accumulate pending requests`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mp4"), at: .seconds(1))
        try await player.externalPlayback.start()
        #expect(player.externalPlayback.preparationPlan == .direct)

        await #expect(throws: MPVPlayerError.seekTimedOut) {
            try await player.seekAndWait(by: .seconds(2), precision: .keyframes, timeout: .zero)
        }
        let held = try await player.seekAndWait(by: .zero, precision: .keyframes)
        #expect(abs(held.target.seconds - 1) < 0.1)
        #expect(abs((held.position - held.target).seconds) < 0.05)

        // Queue both requests in the same turn before AVPlayer completes the first.
        player.seek(to: .seconds(2))
        player.seek(by: .seconds(2), precision: .keyframes)
        #expect(player.position == .seconds(4))
        try await eventually("forward external seek lands at or after four seconds") {
            player.isPaused && player.state == .paused && player.position.seconds >= 4 - 0.05
        }

        let origin = player.position
        let back = try await player.seekAndWait(by: .seconds(-1), precision: .keyframes)
        #expect(abs((back.target - (origin - .seconds(1))).seconds) < 0.05)
        #expect(back.position <= back.target + .milliseconds(50))
        #expect(abs(back.position.seconds - player.externalPlayback.systemPlayer.currentTime().seconds) < 0.05)
        #expect(player.isPaused)
    }

    @Test(arguments: [
        ("multitrack.mkv", MPVExternalPlaybackPlan.Method.remuxing),
        ("video-vp9.mkv", .videoTranscoding),
        ("video-vp9-opus.mkv", .audioAndVideoTranscoding),
        ("audio-pcm-5.1.mka", .audioTranscoding),
        ("audio-ac3-5.1.mka", .remuxing),
    ])

    func `inspection distinguishes processing for absent and incompatible tracks`(
        _ name: String,
        method: MPVExternalPlaybackPlan.Method
    ) async throws {
        let plan = try await MPVMediaPackager().inspect(
            source: TestPaths.testMedia(name),
            startTime: .zero,
            options: .init(mpv: ["sid": "no"])
        )
        #expect(plan.method == method)
        #expect(plan.requiresLocalHLS)
        #expect(plan.isTranscoding == (method != .remuxing))
        #expect(!plan.requiresForeground && plan.renderingReasons.isEmpty)
    }

    @Test
    func `inspection failures and cancellation leave local playback untouched`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let playback = fixture.player.externalPlayback

        await #expect(throws: MPVPlayerError.self) {
            try await playback.makePreparationPlan(using: URL(fileURLWithPath: "/missing-airplay-plan.mp4"))
        }

        let task = Task { try await playback.makePreparationPlan() }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(playback.preparationPlan == nil && playback.lastError == nil)
        #expect(!playback.controlsPlayback && playback.systemPlayer.currentItem == nil)
        #expect(fixture.player.isPaused && abs(fixture.player.position.seconds - 1) < 0.2)
    }

    @Test
    func `native inspection preserves errors and cancellation without starting output`() async throws {
        let missing = URL(fileURLWithPath: "/missing-native-inspection.mp4")

        await #expect(throws: MPVPlayerError.self) {
            try await MPVMediaPackager().inspect(source: missing, startTime: .zero, options: .init())
        }

        let packager = MPVMediaPackager()

        let task = Task {
            try await packager.inspect(source: TestPaths.multitrackMedia, startTime: .zero, options: .init())
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await packager.stop()
    }

    @Test
    func `playback options require rendering even for a directly playable source`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()
        fixture.player.disableTrack(.subtitle)
        fixture.player.setAudioDelay(.milliseconds(250))

        let plan = try await fixture.player.externalPlayback.makePreparationPlan()
        #expect(plan.method == .rendering && plan.renderingReasons == [.audioDelay])

        let alternate = try await fixture.player.externalPlayback.makePreparationPlan(using: TestPaths.baselineMedia)
        #expect(alternate.method == .directPlayback)
        #expect(fixture.player.externalPlayback.preparationPlan == nil)
    }

    @Test
    func `replacing media retires an external session and rejects its observations`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        player.disableTrack(.subtitle)
        try await player.externalPlayback.start()
        player.load(TestPaths.multitrackMedia, playAutomatically: false)

        #expect(!player.externalPlayback.isPrepared)
        #expect(player.externalPlayback.systemPlayer.currentItem == nil)

        try await eventually("replacement media") {
            player.state == .paused && player.mediaInformation.sourceURL == TestPaths.multitrackMedia
        }
    }

    @Test
    func `inspection rejects visible external subtitles and honors pending visibility changes`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let player = fixture.player
        #expect(player.subtitleTracks.contains { $0.isSelected && $0.isExternal })
        await #expect(throws: MPVPlayerError.self) { try await player.externalPlayback.makePreparationPlan() }
        player.setSubtitlesVisible(false)
        #expect(try await player.externalPlayback.makePreparationPlan().method == .directPlayback)
        player.setSubtitlesVisible(true)
        await #expect(throws: MPVPlayerError.self) { try await player.externalPlayback.makePreparationPlan() }
        player.disableTrack(.subtitle)
        #expect(try await player.externalPlayback.makePreparationPlan().method == .directPlayback)
        #expect(player.externalPlayback.lastError == nil && player.externalPlayback.preparationPlan == nil)
        #expect(player.isPaused)
    }

    private func rejectEncryptedItem(_ playback: MPVExternalPlaybackController) async throws {
        try await eventually("the selected destination accepts or rejects the key", timeout: .seconds(10)) {
            playback.isPrepared || playback.lastError != nil
        }
        try #require(!playback.allowsUnencryptedLocalStreaming)
        if playback.lastError == MPVExternalPlaybackController.localStreamingPermissionRequired {
            return
        }

        let item = try #require(playback.systemPlayer.currentItem)
        NotificationCenter.default.post(
            name: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: AVError(.contentIsProtected)]
        )
    }

    private func routeFixture() -> PlaybackFixture {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "sid": "no"],
            automaticallyPlays: false,
            videoOutput: .sampleBuffer
        ))
        fixture.player.setMuted(true)
        return fixture
    }

    private func expectDirectHandoff(_ player: MPVPlayer, source: URL, paused: Bool) async throws {
        let playback = player.externalPlayback
        try await eventually("system playback of \(source.lastPathComponent)") {
            try #require(playback.lastError == nil)
            return playback.isPrepared && player.state == (paused ? .paused : .playing)
        }
        #expect(playback.preparationPlan == .direct)
        #expect((playback.systemPlayer.currentItem?.asset as? AVURLAsset)?.url == source)
        #expect(player.isPaused == paused)
    }

    private func downloadFirstFragment(from url: URL) async throws -> URL {
        let base = url.deletingLastPathComponent()
        let (data, _) = try await URLSession.shared.data(from: base.appendingPathComponent("media.m3u8"))
        let playlist = String(decoding: data, as: UTF8.self)

        let name = try #require(playlist.split(separator: "\n").first { $0.hasSuffix(".m4s") })
        var (bytes, _) = try await URLSession.shared.data(from: base.appendingPathComponent("init.mp4"))
        let (fragment, _) = try await URLSession.shared.data(from: base.appendingPathComponent(String(name)))
        bytes.append(fragment)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("packaging-test-\(UUID()).mp4")
        try bytes.write(to: file)

        return file
    }

    private func compressedSamples(from url: URL) async throws -> [Data] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)

        let track = try #require(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        try #require(reader.startReading())
        defer { reader.cancelReading() }

        var samples: [Data] = []

        while samples.count < 5, let sample = output.copyNextSampleBuffer() {
            // Empty edit markers have no compressed packet to compare.
            guard let buffer = CMSampleBufferGetDataBuffer(sample) else { continue }

            var bytes = Data(count: CMBlockBufferGetDataLength(buffer))

            let status = bytes.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }
            try #require(status == noErr)
            samples.append(bytes)
        }

        return samples
    }
}
