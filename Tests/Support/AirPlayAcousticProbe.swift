import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

enum AirPlayProbeCommand: String {

    case play = "PLAY"
    case pause = "PAUSE"
    case resume = "RESUME"
}

/// Drives a paused audio-airplay-probe.wav on an already verified output.
@MainActor
func runAirPlayAcousticProbe(
    on player: MPVPlayer,
    onCommand: (AirPlayProbeCommand) -> Void = { _ in },
    checkRoute: () throws -> Void
) async throws {
    try checkRoute()
    onCommand(.play)
    let play = Date().timeIntervalSince1970
    player.play()
    try await eventually("the probe reaches the middle tone") {
        try checkRoute()
        return player.position >= .seconds(2)
    }
    let position = player.position.seconds
    onCommand(.pause)
    let pause = Date().timeIntervalSince1970
    player.pause()
    try await eventually("the probe pauses") { player.state == .paused }
    try await Task.sleep(for: .seconds(3))
    try checkRoute()
    onCommand(.resume)
    let resume = Date().timeIntervalSince1970
    player.play()
    try await eventually("the probe finishes its closing tone", timeout: .seconds(10)) {
        try checkRoute()
        return player.state == .ended
    }
    let trace = ["play": play, "pause": pause, "resume": resume, "ended": Date().timeIntervalSince1970, "positionAtPause": position]
    let data = try JSONSerialization.data(withJSONObject: trace, options: .sortedKeys)
    print("AIRPLAY_ACOUSTIC_TRACE " + String(decoding: data, as: UTF8.self))
}
