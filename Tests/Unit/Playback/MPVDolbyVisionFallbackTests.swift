import AVFoundation
import Libmpv
@testable import MPVUI
import Testing

@MainActor
@Suite(.tags(.unit))
struct MPVDolbyVisionFallbackTests {

    @Test(arguments: [Int32(5), Int32(8)])
    func `only copied high level Dolby Vision video retries on receiver rejection`(_ profile: Int32) {
        let rejected = error(.noCompatibleAlternatesForExternalDisplay)
        for level: Int32 in [8, 9] {
            let info = media(profile: profile, level: level)
            #expect(MPVExternalPlaybackController.remuxFallback(info, failure: nil, error: rejected) == .video)
        }
        for info in [media(level: 7), media(level: 10), media(profile: 7), media(videoCopied: false)] {
            #expect(MPVExternalPlaybackController.remuxFallback(info, failure: nil, error: rejected) == nil)
        }
        let wrapped = error(.unknown, [NSUnderlyingErrorKey: error(.decodeFailed)])
        #expect(MPVExternalPlaybackController.remuxFallback(media(), failure: nil, error: wrapped) == .video)
    }

    @Test(arguments: ["fLaC", "alac"])
    func `a confirmed lossless audio rejection preserves the copied video`(_ codec: String) {
        let rejected = error(.formatUnsupported)
        let audioError = error(.decoderNotFound, [AVErrorMediaTypeKey: AVMediaType.audio.rawValue])
        let videoError = error(.decodeFailed, [AVErrorMediaTypeKey: AVMediaType.video.rawValue])
        let audioOnly = media(profile: 0, audio: codec)
        #expect(MPVExternalPlaybackController.remuxFallback(audioOnly, failure: nil, error: rejected) == .audio)
        #expect(MPVExternalPlaybackController.remuxFallback(audioOnly, failure: nil, error: videoError) == nil)

        let both = media(profile: 8, audio: codec)
        #expect(MPVExternalPlaybackController.remuxFallback(both, failure: nil, error: rejected) == nil)
        #expect(MPVExternalPlaybackController.remuxFallback(both, failure: nil, error: audioError) == .audio)
        #expect(MPVExternalPlaybackController.remuxFallback(both, failure: nil, error: videoError) == .video)
        for info in [media(audio: codec, audioCopied: false), media(audio: "ec-3"), media(audio: "mp4a.40.2")] {
            #expect(MPVExternalPlaybackController.remuxFallback(info, failure: nil, error: audioError) == nil)
        }
    }

    @Test
    func `network and route failures do not change either track`() {
        let timeout = URLError(.timedOut) as NSError
        let errors = [
            timeout,
            URLError(.cancelled) as NSError,
            error(.deviceWasDisconnected),
            error(.airPlayReceiverTemporarilyUnavailable),
            error(.formatUnsupported, [NSUnderlyingErrorKey: timeout]),
        ]
        for info in [media(), media(profile: 0, audio: "fLaC")] {
            for failure in errors {
                #expect(MPVExternalPlaybackController.remuxFallback(info, failure: nil, error: failure) == nil)
            }
            #expect(MPVExternalPlaybackController.remuxFallback(info, failure: nil, error: nil) == nil)
        }
    }

    @Test
    func `a changed in-band configuration invalidates only the copied video`() {
        let changed = "Dolby Vision configuration changed: Input changed"
        for info in [media(), media(level: 7), media(profile: 8, audio: "alac")] {
            #expect(MPVExternalPlaybackController.remuxFallback(info, failure: changed, error: nil) == .video)
        }
        #expect(MPVExternalPlaybackController.remuxFallback(media(videoCopied: false), failure: changed, error: nil) == nil)
        #expect(MPVExternalPlaybackController.remuxFallback(media(), failure: "Read media failed", error: error(.decodeFailed)) == nil)
    }

    private func media(
        profile: Int32 = 5,
        level: Int32 = 9,
        videoCopied: Bool = true,
        audio: String? = nil,
        audioCopied: Bool = true
    ) -> MPVMediaPackager.Info {
        var info = mpvui_hls_info()
        info.has_video = profile == 0 ? 0 : 1
        info.video_copied = videoCopied && info.has_video != 0 ? 1 : 0
        info.dolby_vision_profile = profile
        info.dolby_vision_level = level
        if let audio {
            info.has_audio = 1
            info.audio_copied = audioCopied ? 1 : 0
            withUnsafeMutableBytes(of: &info.audio_codec) { $0.copyBytes(from: audio.utf8) }
        }
        return MPVMediaPackager.Info(info)
    }

    private func error(_ code: AVError.Code, _ details: [String: Any] = [:]) -> NSError {
        NSError(domain: AVFoundationErrorDomain, code: code.rawValue, userInfo: details)
    }
}
