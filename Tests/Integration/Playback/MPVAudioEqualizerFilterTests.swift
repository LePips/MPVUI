import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVAudioEqualizerFilterTests {

    @Test
    func `a pending edit reaches the persisted graph before the seek`() async throws {
        let session = MPVSession(configuration: .init(additionalOptions: ["ao": "null"])) { _ in }
        defer { session.shutdownSynchronously() }
        var curve = MPVAudioEqualizer(isEnabled: true, bands: [.init(frequency: 440, gain: -1)])
        session.setAudioEqualizer(curve)
        try session.load(TestPaths.testMedia("audio-flac.flac"), playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("paused audio is filtered") {
            session.snapshot.isPlaybackReady && session.snapshot.audioEqualizerStatus == .active
        }
        curve.bands[0].gain = -9
        session.setAudioEqualizer(curve)
        session.seek(to: .seconds(1))
        let filters = session.queue.sync { session.getString("af") }
        #expect(filters?.contains("g=-9") == true)
        try await eventually("seek settles") { session.snapshot.state == .paused && session.snapshot.position >= .milliseconds(950) }
        #expect(session.snapshot.audioEqualizer == curve)
    }

    @Test
    func `client filters changed during playback survive stop without duplicating private filters`() async throws {
        let session = MPVSession(configuration: .init(additionalOptions: ["ao": "null"])) { _ in }
        defer { session.shutdownSynchronously() }
        let curve = MPVAudioEqualizer(isEnabled: true, bands: [], preamp: -3)
        session.setAudioEqualizer(curve)
        let source = try TestPaths.testMedia("audio-flac.flac")
        session.load(source, playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("audio loads") { session.snapshot.isPlaybackReady }

        func checkFilters(_ user: String, processing: Bool) {
            let list = session.queue.sync { session.getNode("af")?.arrayValue?.compactMap { $0.mapValue?["label"]?.stringValue } ?? [] }
            #expect(list.filter { $0.hasPrefix("mpvui_eq_") }.count == (processing ? 1 : 0))
            #expect(list.filter { !$0.hasPrefix("mpvui_eq_") } == [user])
        }

        session.performCommand("af", arguments: ["add", "@mpvui_eq:lavfi=[volume=0.5]"])
        checkFilters("mpvui_eq", processing: true)
        session.stop()
        try await eventually("the old client retires") { session.queue.sync { session.handle == nil } }
        session.play()
        try await eventually("a new client is ready") { session.snapshot.isPlaybackReady }
        checkFilters("mpvui_eq", processing: true)

        session.performPropertySet("options/af", value: "@custom:lavfi=[volume=0.9]")
        checkFilters("custom", processing: true)
        session.performPropertySet("file-local-options/af", value: "@temporary:lavfi=[volume=0.8]")
        checkFilters("temporary", processing: true)
        session.setAudioEqualizer(.init())
        try await eventually("the private filter is detached") { session.snapshot.audioEqualizerStatus == .disabled }
        checkFilters("temporary", processing: false)
        session.load(source, playAutomatically: false, startTime: nil, generation: 2)
        try await eventually("the file-local override expires") { session.snapshot.generation == 2 && session.snapshot.isPlaybackReady }
        checkFilters("custom", processing: false)
        #expect(session.snapshot.error == nil)
    }
}
