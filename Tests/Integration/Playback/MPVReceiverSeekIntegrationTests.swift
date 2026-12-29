import AVFoundation
@testable import MPVCore
@testable import MPVUI
import Synchronization
import Testing

/// AVPlayer owns the item and playback clock. The receiver controls only
/// whether a submitted seek lands and when its acknowledgement is delivered.
private final class DelayedReceiverPlayer: AVPlayer, @unchecked Sendable {

    private struct ReceiverState {

        var active = false
        var acceptsSeeks = true
        var callbacks: [@Sendable (Bool) -> Void] = []
    }

    private let receiver = Mutex(ReceiverState())

    override var isExternalPlaybackActive: Bool {
        receiver.withLock { $0.active }
    }

    var pendingCount: Int {
        receiver.withLock { $0.callbacks.count }
    }

    override func seek(
        to time: CMTime,
        toleranceBefore: CMTime,
        toleranceAfter: CMTime,
        completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        let accepts = receiver.withLock { state -> Bool? in
            guard state.active else { return nil }

            state.callbacks.append(completionHandler)
            return state.acceptsSeeks
        }
        guard let accepts else {
            super.seek(to: time, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter, completionHandler: completionHandler)
            return
        }

        if accepts {
            super.seek(to: time, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter) { _ in }
        }
    }

    func setRouteActive(_ active: Bool) {
        willChangeValue(forKey: "externalPlaybackActive")
        receiver.withLock { $0.active = active }
        didChangeValue(forKey: "externalPlaybackActive")
    }

    func stallSeeks(_ stalled: Bool = true) {
        receiver.withLock { $0.acceptsSeeks = !stalled }
    }

    func landWithoutAcknowledging(at seconds: Double) {
        super.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
    }

    func rejectOldestSeek() {
        let callback = receiver.withLock { $0.callbacks.removeFirst() }
        callback(false)
    }
}

@MainActor
@Suite(.tags(.integration), .serialized)
struct MPVReceiverSeekIntegrationTests {

    @Test
    func `receiver clock completes a seek and late acknowledgements cannot settle its successor`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        let landed = try await player.seekAndWait(to: .seconds(2))
        #expect(landed.target == .seconds(2))
        #expect(abs(landed.position.seconds - 2) < 0.01)
        #expect(abs(receiver.currentTime().seconds - 2) < 0.01)
        #expect(player.state == .paused)
        receiver.stallSeeks()
        let stalled = Task { try await player.seekAndWait(to: .seconds(5), timeout: .seconds(1)) }
        try await eventually("receiver holds both completions") { receiver.pendingCount == 2 }
        receiver.rejectOldestSeek()
        await #expect(throws: MPVPlayerError.seekTimedOut) { try await stalled.value }

        receiver.rejectOldestSeek()
        player.play()
        try await eventually("timeout releases playback at the actual landing") {
            player.state == .playing && player.position > .seconds(2) && player.position < .seconds(5)
        }
        #expect(player.externalPlayback.lastError == nil)
    }

    @Test
    func `receiver loss cancels an outstanding seek before returning playback to mpv`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        receiver.stallSeeks()
        let outstanding = Task { try await player.seekAndWait(to: .seconds(4)) }
        try await eventually("seek reaches the receiver") { receiver.pendingCount == 1 }
        receiver.setRouteActive(false)
        await #expect(throws: CancellationError.self) { try await outstanding.value }
        receiver.rejectOldestSeek()
        try await eventually("handback restores the accepted seek locally") {
            !player.externalPlayback.isPrepared && player.isPlaybackReady && player.isPaused && abs(player.position.seconds - 4) < 0.2
        }
        #expect(player.externalPlayback.lastError == nil)
    }

    @Test
    func `toggling twice while seeking preserves the original pause intent`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        receiver.stallSeeks()
        let seek = Task { try await player.seekAndWait(to: .seconds(4)) }
        try await eventually("the receiver holds the seek") { receiver.pendingCount == 1 }

        player.togglePlayback()
        #expect(!player.isPaused && player.state == .seeking)
        player.togglePlayback()
        #expect(player.isPaused && player.state == .seeking)
        receiver.landWithoutAcknowledging(at: 4)
        _ = try await seek.value
        #expect(player.state == .paused && receiver.rate == 0)
    }

    @Test
    func `receiver item failure interrupts a stalled seek with the playback error`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        receiver.stallSeeks()
        let seek = Task { try await player.seekAndWait(to: .seconds(4), timeout: .seconds(3)) }
        try await eventually("the receiver holds the seek") { receiver.pendingCount == 1 }

        receiver.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/missing-receiver-item.mp4")))
        do {
            _ = try await seek.value
            Issue.record("The failed item completed a seek")
        } catch let error as MPVPlayerError {
            guard case .externalPlaybackFailed = error else { throw error }

            #expect(player.externalPlayback.lastError == error)
        }
        #expect(!player.externalPlayback.controlsPlayback && receiver.currentItem == nil)
    }

    @Test(arguments: [false, true])
    func `a playing receiver can pause after seek timeout or task cancellation`(cancel: Bool) async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        player.play()
        try await eventually("the receiver starts playing") { player.state == .playing }
        receiver.stallSeeks()
        let seek = Task { try await player.seekAndWait(to: .seconds(5), timeout: cancel ? .seconds(8) : .milliseconds(500)) }
        try await eventually("the receiver holds the seek") { receiver.pendingCount == 1 }
        if cancel {
            seek.cancel()
            await #expect(throws: CancellationError.self) { try await seek.value }
        } else {
            await #expect(throws: MPVPlayerError.seekTimedOut) { try await seek.value }
        }
        player.pause()
        try await eventually("the player regains pause control", timeout: .seconds(1)) {
            player.state == .paused && receiver.rate == 0
        }
        receiver.rejectOldestSeek()
        await Task.yield()
        #expect(player.state == .paused && player.externalPlayback.lastError == nil)
    }

    @Test
    func `a late landing after timeout cannot complete the next keyframe seek`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        receiver.stallSeeks()
        await #expect(throws: MPVPlayerError.seekTimedOut) { try await player.seekAndWait(to: .seconds(9), timeout: .milliseconds(200)) }

        let successor = Task { try await player.seekAndWait(to: .seconds(4), precision: .keyframes, timeout: .seconds(1)) }
        try await eventually("both seeks are unacknowledged") { receiver.pendingCount == 2 }
        receiver.landWithoutAcknowledging(at: 9)
        try await eventually("the timed-out seek moves the receiver clock") { abs(receiver.currentTime().seconds - 9) < 0.01 }
        await #expect(throws: MPVPlayerError.seekTimedOut) { try await successor.value }
        #expect(player.state == .paused && abs(player.position.seconds - 9) < 0.01)
        #expect(player.externalPlayback.lastError == nil)
    }

    @Test
    func `a queued pause cannot make ordinary receiver progress confirm the next seek`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        player.play()
        try await eventually("receiver starts playing") { receiver.timeControlStatus == .playing }
        receiver.stallSeeks()
        player.seek(to: .seconds(5))
        try await eventually("the receiver holds the first seek") { receiver.pendingCount == 1 }

        // The requested pause waits behind the seek. The receiver is still playing.
        player.pause()
        let successor = Task { try await player.seekAndWait(to: .seconds(8), precision: .keyframes, timeout: .seconds(2)) }
        try await eventually("the receiver holds the successor") { receiver.pendingCount == 2 }
        let origin = receiver.currentTime().seconds
        try await eventually("the receiver advances without seeking") { receiver.currentTime().seconds > origin + 0.1 }
        receiver.pause()
        await #expect(throws: MPVPlayerError.seekTimedOut) { try await successor.value }
        #expect(player.state == .paused && player.position < .seconds(5))
    }

    @Test
    func `a paused keyframe seek can land between two superseded exact targets`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        receiver.stallSeeks()
        player.seek(to: .seconds(2))
        player.seek(to: .seconds(11))
        let successor = Task { try await player.seekAndWait(to: .seconds(8), precision: .keyframes, timeout: .seconds(2)) }
        try await eventually("the receiver holds all three seeks") { receiver.pendingCount == 3 }
        receiver.landWithoutAcknowledging(at: 10)
        let result = try await successor.value
        #expect(result.target == .seconds(8) && abs(result.position.seconds - 10) < 0.01)
        #expect(player.state == .paused)
    }

    @Test
    func `a rejected keyframe seek stops excluding later landings`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = try await startReceiver(in: fixture)
        receiver.stallSeeks()
        player.seek(to: .seconds(3), precision: .keyframes)
        let successor = Task { try await player.seekAndWait(to: .seconds(8), precision: .keyframes, timeout: .seconds(2)) }
        try await eventually("the receiver holds both keyframe seeks") { receiver.pendingCount == 2 }
        receiver.rejectOldestSeek()
        receiver.landWithoutAcknowledging(at: 10)
        let result = try await successor.value
        #expect(result.target == .seconds(8) && abs(result.position.seconds - 10) < 0.01)
        #expect(player.state == .paused && player.externalPlayback.lastError == nil)
    }

    @Test
    func `a paused receiver clock can confirm the initial handoff`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let receiver = DelayedReceiverPlayer()
        let external = fixture.player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mp4"), at: .seconds(4))
        receiver.setRouteActive(true)
        let start = Task { try await external.start() }
        defer {
            if receiver.pendingCount > 0 {
                receiver.rejectOldestSeek()
            }
            start.cancel()
        }
        try await eventually("the initial seek lands at 4 seconds and its callback is held") {
            receiver.pendingCount == 1 && abs(receiver.currentTime().seconds - 4) < 0.01 && receiver.timeControlStatus == .paused
        }
        try await eventually("clock confirmation completes the paused handoff", timeout: .seconds(2)) { external.isPrepared }
        try await start.value
        #expect(fixture.player.isPaused && abs(fixture.player.position.seconds - 4) < 0.01)
    }

    @Test
    func `a paused receiver clock can confirm a rebuilt HLS window`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = DelayedReceiverPlayer()
        let external = fixture.player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(8))
        player.disableTrack(.subtitle)
        external.allowsUnencryptedLocalStreaming = true
        try await external.start()
        let first = try #require(receiver.currentItem)
        receiver.setRouteActive(true)
        let result = try await player.seekAndWait(to: .seconds(2), precision: .keyframes, timeout: .seconds(30))
        #expect(receiver.currentItem !== first && receiver.pendingCount == 1)
        #expect(external.allowsUnencryptedLocalStreaming)
        #expect(abs(result.position.seconds - 2) < 0.2)
        #expect(external.isPrepared && player.isPaused)
    }

    @Test
    func `lossless audio rejection preserves a pending seek when retrying with AAC`() async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        let receiver = DelayedReceiverPlayer()
        receiver.allowsExternalPlayback = false
        let playback = player.externalPlayback(using: { receiver })
        try player.load(TestPaths.testMedia("audio-multitrack.m4a"), playAutomatically: false)
        try await eventually("both audio tracks are available") { player.state == .paused && player.audioTracks.count == 2 }
        playback.allowsUnencryptedLocalStreaming = true
        try await playback.start()
        try #require(playback.preparationPlan?.method == .remuxing)
        let original = try #require(receiver.currentItem)
        receiver.setRouteActive(true)
        receiver.stallSeeks()
        let seek = Task { try await player.seekAndWait(to: .seconds(2), timeout: .seconds(20)) }
        defer { seek.cancel() }
        try await eventually("the original audio item holds the seek") { receiver.pendingCount == 1 }
        receiver.stallSeeks(false)

        let rejection = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.formatUnsupported.rawValue)
        NotificationCenter.default.post(
            name: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: original,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: rejection]
        )
        try await eventually("the receiver gets the AAC replacement") {
            receiver.currentItem !== original && receiver.pendingCount == 2
        }
        receiver.rejectOldestSeek()
        let result = try await seek.value
        #expect(playback.preparationPlan?.method == .audioTranscoding)
        #expect(playback.lastError == nil && player.isPaused)
        #expect(abs(result.position.seconds - 2) < 0.2)
    }

    @Test
    func `a selected AirPlay route keeps the initial seek and play intent while video reconnects`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = DelayedReceiverPlayer()
        let external = player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mp4"), at: .seconds(4))
        receiver.setRouteActive(true)
        receiver.stallSeeks()
        external.updateAirPlayRoute(isSelected: true)
        try await eventually("the selected route holds the initial seek") {
            external.isPreparing && external.isActive && receiver.pendingCount == 1
        }
        let item = try #require(receiver.currentItem)
        player.play()
        receiver.setRouteActive(false)
        try await eventually("external video becomes inactive") { !external.isActive }
        try #require(external.isPreparing && external.controlsPlayback && receiver.currentItem === item)
        #expect(!player.isPaused)

        external.updateAirPlayRoute(isSelected: true, retry: true)
        receiver.setRouteActive(true)
        try await eventually("the same receiver regains video") { external.isActive }
        receiver.landWithoutAcknowledging(at: 4)
        try await eventually("the original seek lands and the receiver starts playing") {
            external.isPrepared && player.state == .playing && player.position > .seconds(4)
        }
        receiver.rejectOldestSeek()
        let position = player.position
        try await eventually("a late rejection does not interrupt playback") { player.position > position }
        #expect(receiver.currentItem === item && external.isActive && external.lastError == nil)

        player.pause()
        receiver.setRouteActive(false)
        try await eventually("the audio route keeps the paused item") {
            !external.isActive && external.isPrepared && player.state == .paused
        }
        #expect(receiver.currentItem === item && receiver.rate == 0)
        external.updateAirPlayRoute(isSelected: false)
        #expect(!external.controlsPlayback && receiver.currentItem == nil)
    }

    @Test(arguments: [false, true])
    func `a finished direct item replays on the selected audio route`(toggle: Bool) async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { player.stop() }
        let receiver = DelayedReceiverPlayer()
        let external = player.externalPlayback(using: { receiver })
        try player.load(TestPaths.testMedia("audio-pcm-short.wav"), playAutomatically: false)
        try await eventually("short audio is ready") { player.state == .paused && external.isAudioOnly }
        player.setMuted(true)
        external.updateAirPlayRoute(isSelected: true)
        try await eventually("the audio route prepares the direct item") { external.isPrepared && external.preparationPlan == .direct }
        let item = try #require(receiver.currentItem)
        player.play()
        try await eventually("the receiver finishes playing") { player.state == .ended && player.isPaused }
        let end = receiver.currentTime().seconds
        try #require(end > 0 && external.controlsPlayback)

        if toggle {
            player.togglePlayback()
        } else {
            player.play()
        }
        try await eventually("the receiver clock advances again from the start") {
            let time = receiver.currentTime().seconds
            return player.state == .playing && player.position > .zero && player.position.seconds < end && time > 0 && time < end
        }
        #expect(receiver.currentItem === item && external.isPrepared && external.lastError == nil)
    }

    @Test
    func `receiver loss during the initial seek promptly restores paused local playback`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = DelayedReceiverPlayer()
        let external = player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mp4"), at: .seconds(4))
        receiver.setRouteActive(true)
        receiver.stallSeeks()
        let start = Task { try await external.start() }
        defer { start.cancel() }
        try await eventually("the active receiver holds the initial seek") {
            external.isPreparing && external.isActive && receiver.pendingCount == 1
        }

        receiver.setRouteActive(false)
        try await eventually("receiver loss cancels preparation without an acknowledgement", timeout: .seconds(2)) {
            !external.controlsPlayback && receiver.currentItem == nil
        }
        await #expect(throws: CancellationError.self) { try await start.value }
        receiver.rejectOldestSeek()
        try await eventually("the original position is ready locally") {
            player.isPlaybackReady && player.state == .paused && abs(player.position.seconds - 4) < 0.2
        }
        #expect(!external.isActive && external.lastError == nil)
    }

    @Test
    func `cancelling a stalled initial seek does not need a receiver acknowledgement`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let receiver = DelayedReceiverPlayer()
        let external = fixture.player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mp4"), at: .seconds(4))
        receiver.setRouteActive(true)
        receiver.stallSeeks()
        let start = Task { try await external.start() }
        try await eventually("the receiver holds the initial seek") { receiver.pendingCount == 1 }
        start.cancel()
        try await eventually("cancellation returns control locally", timeout: .seconds(2)) { !external.controlsPlayback }
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(receiver.currentItem == nil && external.lastError == nil)
    }

    private func startReceiver(in fixture: PlaybackFixture) async throws -> DelayedReceiverPlayer {
        let receiver = DelayedReceiverPlayer()
        let external = fixture.player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mp4"))
        try await external.start()
        receiver.setRouteActive(true)
        try await eventually("the paused receiver is active") { external.isActive && receiver.timeControlStatus == .paused }
        return receiver
    }
}
