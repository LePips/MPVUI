import Foundation
import MPVCore
import Testing

struct MPVDiagnosticPrivacyTests {

    @Test(arguments: [
        "Failed to open https://secret:secret@host/secret?sig=secret#secret",
        "Opening 'rtsp://secret@host/' after https://host/secret",
        "request: GET /secret/segment.ts?signature=secret HTTP/1.1\r\nHost: localhost",
        "redirect: /segment.ts?custom=secret",
        "aUtHoRiZaTiOn: Digest username=\"secret\"",
        "Proxy-Authorization: Basic secret",
        "Cookie: session=secret; other=secret",
        "Set-Cookie: session=secret; HttpOnly",
        "Setting option 'http-header-fields' = 'X-Client: secret,Api-Key: secret'",
        "headers = User-Agent: custom\r\nX-Playback: secret\r\nCookie: secret",
        "X-Api-Key: secret",
        "Bearer secret"
    ])
    func `redacts credentials across diagnostic surfaces`(_ text: String) {
        let log = MPVLogMessage(prefix: "ffmpeg", level: .trace, message: text)
        let error = MPVPlayerError.externalPlaybackFailed(text)
        #expect(log.message.contains("[redacted]"))
        #expect(!log.message.contains("secret"))
        #expect(!error.message.contains("secret"))
        #expect(!error.localizedDescription.contains("secret"))
    }

    @Test
    func `preserves diagnostic context`() {
        let log = MPVLogMessage(
            prefix: "ffmpeg",
            level: .error,
            message: "Failed to open https://user:password@host/video?sig=value (issuer unknown)\n"
        )
        #expect(log.prefix == "ffmpeg")
        #expect(log.level == .error)
        #expect(log.message == "Failed to open https://[redacted] (issuer unknown)\n")
        let diagnostic = "hevc: MPVUI_DECODER: profile=5 format=420"
        #expect(MPVLogMessage(prefix: "ffmpeg/video", level: .info, message: diagnostic).message == diagnostic)
    }
}
