import Foundation
import MPVCore
import Testing

@Suite(.tags(.unit))
struct MPVAudioCrossfadeTests {

    @Test
    func `unknown lengths and disabled fades never attenuate audio`() {
        let known = track(10, at: 9)
        let unknown = track(0)
        #expect(!MPVAudioCrossfade.canStart(requested: .seconds(5), outgoing: unknown, incoming: known))
        #expect(!MPVAudioCrossfade.canStart(requested: .seconds(5), outgoing: known, incoming: unknown))
        #expect(!MPVAudioCrossfade.canStart(requested: .zero, outgoing: known, incoming: known))
        #expect(MPVAudioCrossfade(outgoing: track(4, at: 4)) == nil)
    }

    @Test
    func `adjacent transitions cannot consume the same half of a short item`() throws {
        let upcoming = track(12, at: 8)
        func canStart(_ current: MPVSessionSnapshot) -> Bool {
            MPVAudioCrossfade.canStart(requested: .seconds(5), outgoing: current, incoming: upcoming)
        }

        #expect(!canStart(track(10, at: 7.9)))
        #expect(!canStart(track(2, at: 0.9)))
        #expect(canStart(track(2, at: 1)))
        let late = try #require(MPVAudioCrossfade(outgoing: track(10, at: 9)))
        #expect(late.length == .seconds(1))
        #expect(late.progress(at: .seconds(8)) == 0)
        #expect(late.progress(at: .seconds(9.5)) == 0.5)
        #expect(late.progress(at: .seconds(11)) == 1)
    }

    @Test
    func `equal power ramps preserve user volume and silence at the endpoints`() {
        for master in [0.0, 30, 100] {
            let start = MPVAudioCrossfade.volumes(master: master, progress: 0)
            let end = MPVAudioCrossfade.volumes(master: master, progress: 1)
            #expect(start.outgoing == master && start.incoming == 0)
            #expect(end.outgoing == 0 && end.incoming == master)
            var previous = start
            for step in 1 ... 100 {
                let pair = MPVAudioCrossfade.volumes(master: master, progress: Double(step) / 100)
                #expect(pair.outgoing <= previous.outgoing && pair.incoming >= previous.incoming)
                let power = pow(pair.outgoing / 100, 6) + pow(pair.incoming / 100, 6)
                #expect(abs(power - pow(master / 100, 6)) < 1e-12)
                previous = pair
            }
        }
    }

    @Test
    func `audio policies reach the native client and respect explicit mpv options`() {
        let audio = MPVAudioConfiguration(gaplessPlayback: .enabled, prefetchesNextPlaylistEntry: true, replayGain: .album)
        for override in [false, true] {
            let options = override ? ["gapless-audio": "no", "prefetch-playlist": "no", "replaygain": "track"] : [:]
            let session = MPVSession(settings: .init(additionalOptions: options, audio: audio), platform: .init())
            defer { session.close() }
            session.queue.sync {
                session.createHandle()
                #expect(session.getString("gapless-audio") == (override ? "no" : "yes"))
                #expect(session.getFlag("prefetch-playlist") == !override)
                #expect(session.getString("replaygain") == (override ? "track" : "album"))
            }
        }
    }

    private func track(_ duration: Double, at position: Double = 0) -> MPVSessionSnapshot {
        var snapshot = MPVSessionSnapshot()
        snapshot.duration = .seconds(duration)
        snapshot.position = .seconds(position)
        return snapshot
    }
}
