import MPVCore
@testable import MPVUI
import Testing

@MainActor
@Suite(.tags(.unit))
struct MPVExternalPlaybackPlanTests {

    @Test
    func `peak bandwidth counts short fragments only in a valid segment window`() {
        let segments = [(duration: 2.0, bits: 200.0), (duration: 0.25, bits: 75.0), (duration: 0.75, bits: 125.0)]
        #expect(MPVHLSStream.peakBitRate(segments, targetDuration: 2) == 200)
        #expect(MPVHLSStream.peakBitRate([(10, 3000), (2, 720)], targetDuration: 10) == 310)
    }

    @Test
    func `automatic HLS variants can play directly while pinned video is preserved`() {
        var options = MPVMediaPackagingOptions()
        options.videoIndex = 1
        let variants = [
            MPVMediaTrack(id: 1, type: .video, sourceStreamIndex: 0, hlsBitrate: 500_000),
            MPVMediaTrack(id: 2, type: .video, isSelected: true, sourceStreamIndex: 1, hlsBitrate: 1_000_000),
        ]
        #expect(MPVExternalPlaybackController.requiresTrackPackaging(variants, options: options))
        options.allowsAutomaticHLSVideo = true
        #expect(!MPVExternalPlaybackController.requiresTrackPackaging(variants, options: options))
        options.videoIndex = -2
        #expect(MPVExternalPlaybackController.requiresTrackPackaging(variants, options: options))
    }

    @Test
    func `only embedded moving video tracks count toward video selection`() {
        var options = MPVMediaPackagingOptions()
        options.videoIndex = 1
        var tracks = [
            MPVMediaTrack(id: 1, type: .video, isStillImage: true),
            MPVMediaTrack(id: 2, type: .video, isSelected: true, sourceStreamIndex: 1),
            MPVMediaTrack(id: 3, type: .video, isExternal: true),
        ]
        #expect(!MPVExternalPlaybackController.requiresTrackPackaging(tracks, options: options))

        tracks.insert(.init(id: 4, type: .video, sourceStreamIndex: 0), at: 0)
        #expect(MPVExternalPlaybackController.requiresTrackPackaging(tracks, options: options))
    }
}
