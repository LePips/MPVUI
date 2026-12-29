import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

/// Exercise the muted Apple output. Renderer and clock observations do not prove audible Atmos.
@Suite(.tags(.system), .serialized, .enabled(
    if: ProcessInfo.processInfo.environment["MPVUI_RUN_NATIVE_AUDIO_TESTS"] == "1"
))
@MainActor
struct MPVAudioEqualizerRouteTests {

    @Test(arguments: ["ac3", "eac3"])
    func `flat Dolby playback can engage multichannel PCM and return to compressed audio`(codec: String) async throws {
        var eq = MPVAudioEqualizer(isEnabled: true)
        let session = MPVSession(configuration: .init(
            audio: .init(equalizer: eq),
            automaticallyPlays: false,
            volume: 0
        )) { _ in }
        defer { session.shutdownSynchronously() }

        func checkRoute(compressed: Bool, status: MPVAudioEqualizer.Status) async throws {
            try await eventually("Apple audio route for \(status)") {
                if let error = session.snapshot.error {
                    throw error
                }
                guard session.snapshot.audioEqualizerStatus == status else { return false }

                return session.queue.sync {
                    guard session.getString("current-ao") == "avfoundation",
                          let format = session.getString("audio-out-params/format")
                    else { return false }

                    let path = session.getNode("avfoundation-audio-spatialization")?.mapValue?["path"]
                    if compressed {
                        return path == .string("avplayer") && format == "spdif-\(codec)"
                    }
                    return path == .string("sample-buffer") && !format.contains("spdif")
                        && session.getInt64("audio-out-params/channel-count") == 6
                }
            }
        }

        session.setMuted(true)
        try session.load(TestPaths.testMedia("audio-\(codec)-5.1.mka"), playAutomatically: false, startTime: nil, generation: 1)
        try await checkRoute(compressed: true, status: .flat)
        session.performPropertySet("ao-mute", value: "yes")
        try await eventually("the renderer is muted") {
            session.queue.sync { session.getString("ao-mute") == "yes" }
        }
        session.play()
        try await eventually("the compressed audio clock advances") { session.snapshot.position > .milliseconds(500) }

        eq.bands[0].gain = -2
        let position = session.snapshot.position
        session.setAudioEqualizer(eq)
        try await checkRoute(compressed: false, status: .active)
        try await eventually("decoded audio advances") { session.snapshot.position > position + .milliseconds(200) }
        #expect(session.snapshot.position < position + .seconds(2))

        eq.isEnabled = false
        let decodedPosition = session.snapshot.position
        session.setAudioEqualizer(eq)
        try await checkRoute(compressed: true, status: .disabled)
        try await eventually("the compressed clock resumes") { session.snapshot.position > decodedPosition + .milliseconds(200) }
        #expect(session.snapshot.position < decodedPosition + .seconds(2))
        #expect(session.snapshot.error == nil)
    }
}
