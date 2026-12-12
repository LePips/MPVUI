#if os(iOS) && !targetEnvironment(simulator)
import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing
import UIKit

@Suite(.tags(.system), .serialized, .enabled(if:
    ProcessInfo.processInfo.environment["MPVUI_RUN_AIRPLAY_AUDIO_TESTS"] == "compare"
))
@MainActor
struct MPVAirPlayListenerComparisonTests {

    @MainActor
    private final class ListenerCues {

        private let label = UILabel()
        private var timer: Task<Void, Never>?

        init(window: UIWindow) {
            label.frame = window.bounds
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            label.backgroundColor = .black
            label.textAlignment = .center
            label.numberOfLines = 3
            label.font = .systemFont(ofSize: 56, weight: .bold)
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.6
            window.addSubview(label)
        }

        func show(_ phase: String, action: String, markSecond: Bool = false) {
            timer?.cancel()
            let text = phase + "\n" + action
            label.textColor = action == "PAUSE" ? .systemYellow : .white
            label.text = text + "\n "
            if markSecond {
                timer = Task { [weak label] in
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }

                    label?.text = text + "\n+1 SECOND"
                }
            }
        }

        func remove() {
            timer?.cancel()
            label.removeFromSuperview()
        }
    }

    @Test
    func `compare apple and MPV on the selected home pod`() async throws {
        let url = try TestPaths.testMedia("audio-airplay-probe.wav")
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || session.mode != .default || session.routeSharingPolicy != .longFormAudio {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        }
        try session.setActive(true)
        let port = try #require(
            session.currentRoute.outputs.first { $0.portType == .airPlay },
            "Select the HomePod on the iPhone before the listening comparison"
        )
        let volume = session.outputVolume
        print("AIRPLAY_LISTENER route", port.portName, "volume", volume, "output latency", session.outputLatency)
        func checkOutput() throws {
            try #require(
                session.currentRoute.outputs.contains { $0.portType == .airPlay && $0.uid == port.uid },
                "AirPlay receiver changed"
            )
            try #require(abs(session.outputVolume - volume) < 0.001, "Output volume changed during the comparison")
        }

        let scene = try #require(UIApplication.shared
            .connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let cues = try ListenerCues(window: #require(scene.keyWindow))
        defer { cues.remove() }
        for round in 1 ... 2 {
            try await playApple(url, round: round, cues: cues, checkOutput: checkOutput)
            cues.show("NEXT: MPV", action: "QUIET")
            try await Task.sleep(for: .seconds(4))
            try await playMPV(url, round: round, cues: cues, checkOutput: checkOutput)
            if round == 1 {
                cues.show("NEXT: APPLE", action: "QUIET")
                try await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func playApple(_ url: URL, round: Int, cues: ListenerCues, checkOutput: () throws -> Void) async throws {
        let reference = try AVAudioPlayer(contentsOf: url)
        defer { reference.stop() }
        try #require(reference.volume == 1 && reference.prepareToPlay())
        try checkOutput()
        print("AIRPLAY_LISTENER", round, "Apple uninterrupted start", Date().timeIntervalSince1970)
        cues.show("APPLE \(round)/2", action: "PLAY", markSecond: true)
        try #require(reference.play())
        try await eventually("the Apple reference clock starts") {
            try checkOutput()
            return reference.isPlaying && reference.currentTime > 0.05
        }
        var lastPosition = 0.0
        try await eventually("Apple plays the complete six-second reference", timeout: .seconds(12)) {
            try checkOutput()
            if reference.isPlaying {
                lastPosition = max(lastPosition, reference.currentTime)
                return false
            }
            return true
        }
        try #require(lastPosition >= reference.duration - 0.15, "Apple playback stopped at \(lastPosition)")
        print("AIRPLAY_LISTENER", round, "Apple end", Date().timeIntervalSince1970)
    }

    private func playMPV(_ url: URL, round: Int, cues: ListenerCues, checkOutput: () throws -> Void) async throws {
        let player = MPVPlayer(configuration: .init(automaticallyPlays: false))
        defer { player.stop() }
        player.setDiagnosticsEnabled(true)
        player.load(url, playAutomatically: false)
        try await eventually("the MPV native PCM renderer opens") {
            try #require(player.lastError == nil)
            return player.state == .paused && player.playbackDiagnostics.audio.output == "avfoundation"
                && player.playbackDiagnostics.audio.nativePath == "sample-buffer"
        }
        try #require(player.volume == 100 && !player.isMuted)
        try checkOutput()
        print("AIRPLAY_LISTENER", round, "MPV with three-second pause start", Date().timeIntervalSince1970)
        try await runAirPlayAcousticProbe(on: player, onCommand: { command in
            cues.show("MPV \(round)/2", action: command.rawValue, markSecond: true)
        }, checkRoute: checkOutput)
        print("AIRPLAY_LISTENER", round, "MPV end", Date().timeIntervalSince1970)
    }
}
#endif
