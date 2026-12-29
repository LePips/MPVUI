import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Synchronization
import Testing

private final class CountingReceiverPlayer: AVPlayer, @unchecked Sendable {

    private let installations = Mutex(0)
    private let active = Mutex(false)

    var itemCount: Int {
        installations.withLock { $0 }
    }

    override var isExternalPlaybackActive: Bool {
        active.withLock { $0 }
    }

    override func replaceCurrentItem(with item: AVPlayerItem?) {
        if item != nil {
            installations.withLock { $0 += 1 }
        }
        super.replaceCurrentItem(with: item)
    }

    func activateVideo() {
        willChangeValue(forKey: "externalPlaybackActive")
        active.withLock { $0 = true }
        didChangeValue(forKey: "externalPlaybackActive")
    }
}

@MainActor
@Suite(.tags(.integration), .serialized)
struct MPVClearKeyCompatibilityTests {

    #if !targetEnvironment(simulator)
    @Test
    func `only an advancing external video clock confirms encrypted playback`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = CountingReceiverPlayer()
        let playback = player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["A"])
        try await eventually("encrypted HLS is prepared", timeout: .seconds(10)) {
            try #require(playback.lastError == nil)
            return playback.isPrepared
        }
        let plan = try #require(playback.preparationPlan)
        try #require(plan.requiresLocalHLS && !playback.allowsUnencryptedLocalStreaming)
        player.play()
        try await eventually("local AVPlayer playback advances") { player.position > .seconds(1.3) }
        player.pause()
        #expect(playback.clearKeyCompatibility == .unknown)
        receiver.activateVideo()
        try await eventually("external video is active but paused") { playback.isActive && player.isPaused }
        #expect(playback.clearKeyCompatibility == .unknown)
        player.play()
        try await eventually("the encrypted receiver clock advances") { playback.clearKeyCompatibility == .observedPlayback }
        #expect(!playback.requiresUnencryptedStreamingConsent(for: plan))
    }

    @Test
    func `a network error during encrypted playback does not request a downgrade`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let playback = fixture.player.externalPlayback
        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["A"])
        try await eventually("encrypted HLS is ready", timeout: .seconds(10)) {
            try #require(playback.lastError == nil)
            return playback.isPrepared
        }
        let item = try #require(playback.systemPlayer.currentItem)
        let plan = try #require(playback.preparationPlan)
        try #require(plan.requiresLocalHLS && !playback.allowsUnencryptedLocalStreaming)
        NotificationCenter.default.post(
            name: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: URLError(.timedOut)]
        )
        try await eventually("the network failure ends the handoff") { playback.lastError != nil && !playback.controlsPlayback }
        #expect(playback.clearKeyCompatibility == .unknown)
        #expect(playback.unencryptedStreamingRequest == nil)
        #expect(!playback.requiresUnencryptedStreamingConsent(for: plan))
    }

    @Test
    func `a delayed encryption failure from the previous receiver cannot reject its replacement`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let playback = fixture.player.externalPlayback
        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["A"])
        try await eventually("the first receiver prepares encrypted HLS", timeout: .seconds(10)) {
            try #require(playback.lastError == nil)
            return playback.isPrepared
        }
        let original = try #require(playback.systemPlayer.currentItem)
        try #require(playback.preparationPlan?.requiresLocalHLS == true && !playback.allowsUnencryptedLocalStreaming)

        // The observer queues handling on the main actor. Switch before that task runs.
        postKeyRejection(for: original)
        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["B"])
        try await eventually("the new receiver prepares its own encrypted item", timeout: .seconds(10)) {
            try #require(playback.lastError == nil)
            return playback.isPrepared && playback.systemPlayer.currentItem !== original
        }
        let replacement = try #require(playback.systemPlayer.currentItem)
        postKeyRejection(for: original)
        await Task.yield()
        #expect(playback.isPrepared && playback.systemPlayer.currentItem === replacement)
        #expect(playback.clearKeyCompatibility == .unknown && !playback.allowsUnencryptedLocalStreaming)
        #expect(playback.lastError == nil && playback.unencryptedStreamingRequest == nil)
    }
    #endif

    @Test(arguments: [false, true])
    func `a manual handoff pauses after encryption rejection and preserves intent after approval`(pauseDuringPrompt: Bool) async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let player = fixture.player
        let playback = player.externalPlayback
        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["A"], automaticallyPrepare: false)
        player.play()
        try await eventually("local playback advances before manual handoff") {
            !playback.controlsPlayback && player.state == .playing && player.position > .seconds(1.2)
        }

        do {
            try await playback.start()
        } catch {
            guard (error as? MPVPlayerError) == MPVExternalPlaybackController.localStreamingPermissionRequired else { throw error }
        }
        try await rejectEncryptedItem(player)
        let request = try #require(playback.unencryptedStreamingRequest)
        #expect(player.state == .paused && player.isPaused)
        if pauseDuringPrompt {
            player.pause()
        }
        try await playback.startUnencrypted(for: request)
        try await eventually("approval honors the latest play intent") {
            playback.isPrepared && player.state == (pauseDuringPrompt ? .paused : .playing) && player.isPaused == pauseDuringPrompt
        }
        try await expectUnencryptedPlayback(playback)
    }

    @Test
    func `a rejected route asks before another local HLS item and still plays direct media`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = CountingReceiverPlayer()
        let playback = player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let plan = try await playback.makePreparationPlan()
        try #require(plan.requiresLocalHLS)
        #expect(playback.clearKeyCompatibility == .unknown)
        #expect(!playback.requiresUnencryptedStreamingConsent(for: plan))

        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["A"])
        try await rejectEncryptedItem(player)
        let first = try #require(playback.unencryptedStreamingRequest)
        #expect(receiver.itemCount == 1)
        #expect(playback.requiresUnencryptedStreamingConsent(for: plan))
        #expect(!playback.requiresUnencryptedStreamingConsent(for: .direct))

        // Reloading even the same URL invalidates the old prompt, but keeps the route evidence.
        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["A"])
        player.load(TestPaths.multitrackMedia, playAutomatically: false, startTime: .seconds(2))
        try await waitForConsent(player)
        let second = try #require(playback.unencryptedStreamingRequest)
        #expect(first != second)
        await #expect(throws: CancellationError.self) { try await playback.startUnencrypted(for: first) }
        #expect(playback.unencryptedStreamingRequest == second)
        #expect(receiver.itemCount == 1)

        player.load(TestPaths.baselineMedia, playAutomatically: false)
        try await eventually("the direct item bypasses the local streaming prompt") {
            try #require(playback.lastError == nil)
            return playback.isPrepared
        }
        #expect(playback.preparationPlan == .direct)
        #expect((receiver.currentItem?.asset as? AVURLAsset)?.url == TestPaths.baselineMedia)
        #expect(playback.unencryptedStreamingRequest == nil)
        #expect(playback.clearKeyCompatibility == .rejected)
        #expect(receiver.itemCount == 2)

        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["B"])
        #expect(playback.clearKeyCompatibility == .unknown)
        #expect(!playback.requiresUnencryptedStreamingConsent(for: plan))
    }

    @Test(arguments: [false, true])
    func `switching receivers during a consent prompt retries encryption with the new destination`(opaque: Bool) async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        let player = fixture.player
        let receiver = CountingReceiverPlayer()
        let playback = player.externalPlayback(using: { receiver })
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let outputs: Set<String> = opaque ? [] : ["A"]
        playback.updateAirPlayRoute(isSelected: true, outputIDs: outputs)
        try await rejectEncryptedItem(player)
        let request = try #require(playback.unencryptedStreamingRequest)

        // Dismissing the picker can repeat the selection while the prompt is open.
        playback.updateAirPlayRoute(isSelected: true, retry: true, outputIDs: outputs)
        await Task.yield()
        #expect(playback.unencryptedStreamingRequest == request)
        #expect(!playback.controlsPlayback && receiver.itemCount == 1)

        if opaque {
            playback.updateAirPlayRoute(isSelected: true, outputIDs: [], destinationMayHaveChanged: true)
        } else {
            playback.updateAirPlayRoute(isSelected: true, outputIDs: ["B"])
        }
        #expect(playback.clearKeyCompatibility == .unknown)
        #expect(playback.unencryptedStreamingRequest == nil && playback.lastError == nil)
        await #expect(throws: CancellationError.self) { try await playback.startUnencrypted(for: request) }
        try await rejectEncryptedItem(player)
        #expect(receiver.itemCount == 2)
        #expect(playback.unencryptedStreamingRequest != request)
    }

    @Test(arguments: [false, true])
    func `dismissal or disconnection invalidates an outstanding streaming request`(disconnect: Bool) async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let playback = fixture.player.externalPlayback
        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["A"])
        try await rejectEncryptedItem(fixture.player)
        let request = try #require(playback.unencryptedStreamingRequest)

        if disconnect {
            playback.updateAirPlayRoute(isSelected: false)
            #expect(playback.clearKeyCompatibility == .unknown)
        } else {
            playback.clearLastError()
            #expect(playback.clearKeyCompatibility == .rejected)
        }
        #expect(playback.unencryptedStreamingRequest == nil && playback.lastError == nil)
        await #expect(throws: CancellationError.self) { try await playback.startUnencrypted(for: request) }
        #expect(!playback.allowsUnencryptedLocalStreaming && !playback.controlsPlayback)
        #expect(playback.systemPlayer.currentItem == nil && fixture.player.isPaused)
    }

    @Test
    func `a confirmed request works once and a different destination needs its own approval`() async throws {
        let fixture = routeFixture()
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)
        let playback = fixture.player.externalPlayback
        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["A"])
        try await rejectEncryptedItem(fixture.player)
        let first = try #require(playback.unencryptedStreamingRequest)
        try await playback.startUnencrypted(for: first)
        let item = try #require(playback.systemPlayer.currentItem)
        try await expectUnencryptedPlayback(playback)
        await #expect(throws: CancellationError.self) { try await playback.startUnencrypted(for: first) }
        #expect(playback.systemPlayer.currentItem === item)

        playback.updateAirPlayRoute(isSelected: true, outputIDs: ["B"])
        #expect(!playback.allowsUnencryptedLocalStreaming)
        #expect(playback.clearKeyCompatibility == .unknown)
        #expect(playback.systemPlayer.currentItem !== item)
        try await rejectEncryptedItem(fixture.player)
        let second = try #require(playback.unencryptedStreamingRequest)
        #expect(second != first)
        try await playback.startUnencrypted(for: second)
        try await expectUnencryptedPlayback(playback)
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

    private func rejectEncryptedItem(_ player: MPVPlayer) async throws {
        let playback = player.externalPlayback
        try await eventually("the receiver handles the encrypted item", timeout: .seconds(10)) {
            playback.isPrepared || playback.lastError != nil
        }
        try #require(!playback.allowsUnencryptedLocalStreaming)
        // Simulator AVPlayer can reject the key URI before preparation completes.
        if playback.isPrepared {
            let item = try #require(playback.systemPlayer.currentItem)
            postKeyRejection(for: item)
        }
        try await waitForConsent(player)
    }

    private func postKeyRejection(for item: AVPlayerItem) {
        NotificationCenter.default.post(
            name: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: AVError(.contentIsProtected)]
        )
    }

    private func waitForConsent(_ player: MPVPlayer) async throws {
        let playback = player.externalPlayback
        try await eventually("streaming waits for consent with local playback paused") {
            playback.unencryptedStreamingRequest != nil && !playback.controlsPlayback && player.isPlaybackReady && player.isPaused
        }
        #expect(playback.lastError == MPVExternalPlaybackController.localStreamingPermissionRequired)
        #expect(playback.clearKeyCompatibility == .rejected)
        #expect(!playback.allowsUnencryptedLocalStreaming && playback.systemPlayer.currentItem == nil)
    }

    private func expectUnencryptedPlayback(_ playback: MPVExternalPlaybackController) async throws {
        #expect(playback.isPrepared && playback.allowsUnencryptedLocalStreaming)
        #expect(playback.unencryptedStreamingRequest == nil && playback.lastError == nil)
        let asset = try #require(playback.systemPlayer.currentItem?.asset as? AVURLAsset)
        let url = asset.url.deletingLastPathComponent().appendingPathComponent("media.m3u8")
        let (data, response) = try await URLSession.shared.data(from: url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let playlist = String(decoding: data, as: UTF8.self)
        #expect(playlist.contains("#EXTINF:") && !playlist.contains("#EXT-X-KEY"))
    }
}
