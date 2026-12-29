#if os(iOS)
import AVFoundation
@testable import MPVCore
@testable import MPVUI
import SwiftUI
import Testing
import UIKit

@Suite(.tags(.system), .serialized, .enabled(if: ProcessInfo.processInfo.environment["MPVUI_RUN_AIRPLAY_VIDEO_TESTS"] == "1"))
@MainActor
struct MPVAirPlayRoutePickerTests {

    private struct Screen: View {

        let player: MPVPlayer

        var body: some View {
            VStack {
                MPVVideoPlayer(player: player)
                if let url = player.mediaInformation.sourceURL {
                    Text(url.lastPathComponent)
                        .font(.headline)
                }
                Text("Select the Mac in AirPlay once. The test switches media automatically with sound muted.")
                    .multilineTextAlignment(.center)
                MPVRoutePicker(player: player)
                    .frame(width: 64, height: 64)
                    .disabled(player.mediaInformation.tracks.isEmpty)
            }
            .padding()
            .preferredColorScheme(.dark)
        }
    }

    @Test
    func `the selected video receiver survives album artwork and a return to the movie`() async throws {
        let scene = try #require(UIApplication.shared
            .connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousWindow = scene.keyWindow
        let session = AVAudioSession.sharedInstance()
        let category = session.category
        let mode = session.mode
        let policy = session.routeSharingPolicy
        let options = session.categoryOptions
        let multichannel = session.supportsMultichannelContent
        // Preserve a destination already selected by the route test host.
        let configure = policy != .independent &&
            !(category == .playback && session.currentRoute.outputs.contains { $0.portType == .airPlay })
        defer {
            if configure {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                try? session.setCategory(category, mode: mode, policy: policy, options: options)
                try? session.setSupportsMultichannelContent(multichannel)
            }
        }
        if configure {
            try session.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo)
            try session.setSupportsMultichannelContent(true)
        }
        try session.setActive(true)

        let player = MPVPlayer(configuration: .init(
            additionalOptions: ["sid": "no"],
            audio: .init(audioSession: .hostManaged, isLevelMeteringEnabled: true),
            videoOutput: .sampleBuffer,
            volume: 0
        ))
        player.setMuted(true)
        let external = player.externalPlayback
        let receiver = external.systemPlayer
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Screen(player: player))
        window.makeKeyAndVisible()
        defer {
            player.stop()
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        func play(_ url: URL, audioOnly: Bool, playAutomatically: Bool = true, remux: Bool = false) async throws {
            // Only the mounted picker and the real route notifications may initiate handoff.
            player.load(url, playAutomatically: playAutomatically)
            let timeout: Duration = playAutomatically ? .seconds(30) : .seconds(90)
            try await eventually("the selected route prepares \(url.lastPathComponent)", timeout: timeout) {
                try #require(player.lastError == nil && external.lastError == nil)
                return external.isPrepared && (remux || (receiver.currentItem?.asset as? AVURLAsset)?.url == url)
            }
            let item = try #require(receiver.currentItem)
            try #require(receiver.isMuted && external.isAudioOnly == audioOnly)
            if remux {
                try #require(!external.allowsUnencryptedLocalStreaming && external.preparationPlan?.method == .remuxing)
                let asset = try #require(item.asset as? AVURLAsset)
                let playlist = asset.url.deletingLastPathComponent().appendingPathComponent("media.m3u8")
                let (data, _) = try await URLSession.shared.data(from: playlist)
                try #require(String(decoding: data, as: UTF8.self).contains("#EXT-X-KEY:METHOD=AES-128"))
            }
            let artwork = player.videoTracks.first { $0.isStillImage }
            defer {
                print(
                    "AirPlay",
                    url.lastPathComponent,
                    "policy",
                    session.routeSharingPolicy.rawValue,
                    "ports",
                    session.currentRoute.outputs.map(\.portType.rawValue),
                    "external video",
                    receiver.isExternalPlaybackActive,
                    "time",
                    receiver.currentTime().seconds,
                    "status",
                    receiver.timeControlStatus.rawValue
                )
            }
            if !playAutomatically {
                try #require(player.isPaused)
                player.play()
            }
            try await eventually("AirPlay starts \(url.lastPathComponent)", timeout: .seconds(30)) {
                try #require(external.lastError == nil && receiver.currentItem === item)
                let routed = audioOnly
                    ? session.currentRoute.outputs.contains { $0.portType == .airPlay } || session.routeSharingPolicy == .independent
                    : external.isActive && receiver.isExternalPlaybackActive
                return routed && receiver.timeControlStatus == .playing && receiver.currentTime().seconds.isFinite
            }
            let initial = receiver.currentTime().seconds
            try await eventually("the receiver clock advances for \(url.lastPathComponent)") {
                try #require(receiver.currentItem === item && external.isPrepared)
                try #require(audioOnly || receiver.isExternalPlaybackActive)
                return receiver.currentTime().seconds >= initial + (remux ? 3 : 1) && player.state == .playing
            }
            if remux {
                try await eventually("the receiver plays encrypted video") { external.clearKeyCompatibility == .observedPlayback }
                #expect(external.unencryptedStreamingRequest == nil)
            }
            if audioOnly {
                let track = try #require(artwork)
                #expect(player.videoTracks.contains { $0.id == track.id && $0.isStillImage })
                #expect(player.sampleBufferDisplayLayer.isReadyForDisplay)
            }
        }

        let movie = try TestPaths.testMedia("video-h264-long-gop.mp4")
        try await play(movie, audioOnly: false, playAutomatically: false)
        #expect(external.clearKeyCompatibility == .unknown)
        try await play(TestPaths.testMedia("codecs-album.m4a"), audioOnly: true)
        try await play(TestPaths.multitrackMedia, audioOnly: false, remux: true)
        try await play(movie, audioOnly: false)

        player.pause()
        try await eventually("the receiver pauses") { receiver.timeControlStatus == .paused && player.isPaused }
        let seek = try await player.seekAndWait(to: .seconds(4), timeout: .seconds(30))
        #expect(abs(seek.position.seconds - 4) < 0.2)
        #expect(receiver.isExternalPlaybackActive && receiver.timeControlStatus == .paused)
        external.stop()
        try await eventually("the local player restores the paused position") {
            receiver.currentItem == nil && !external.isPrepared && player.state == .paused
                && abs((player.position - seek.position).seconds) < 0.2
        }
    }
}
#endif
