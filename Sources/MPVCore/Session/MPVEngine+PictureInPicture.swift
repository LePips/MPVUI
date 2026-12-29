import CMPV
import Foundation

// Supplies native overlays and completes picture-in-picture seek requests.
package extension MPVSession {

    /// Changes only the rendering route. AVKit startup never waits for a
    /// subtitle, a successful redraw, or even a live renderer. Queue order
    /// preserves the last transition through seeks and handle replacement.
    func setNativePictureInPictureComposition(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, self.videoOutput == .sampleBuffer else { return }

            self.nativePiPCompositionEnabled = enabled
            if self.handle != nil {
                _ = self.setPropertyImmediately("avfoundation-pip-active", to: enabled ? "yes" : "no")
            }
        }
    }

    /// ID 63 is reserved for MPVUI's PiP overlay. The native VO composites it
    /// with the remaining OSD groups in frame space, including paused redraws.
    func setPictureInPictureOverlay(_ bitmap: MPVVideoOverlayBitmap?) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, self.handle != nil else {
                    continuation.resume(returning: false)
                    return
                }
                guard let bitmap else {
                    continuation.resume(returning: self.runCommand(["overlay-remove", "63"]) >= 0)
                    return
                }
                guard self.videoOutput == .sampleBuffer,
                      let width = self.getInt64("osd-width"),
                      let height = self.getInt64("osd-height"),
                      width > 0,
                      height > 0,
                      width <= 16384,
                      height <= 16384
                else {
                    _ = self.runCommand(["overlay-remove", "63"])
                    continuation.resume(returning: false)
                    return
                }

                // runCommand is synchronous. This buffer remains pinned until
                // mpv copies every row; no pointer escapes withUnsafeBytes.
                let status = bitmap.bytes.withUnsafeBytes { bytes -> Int32 in
                    guard let address = bytes.baseAddress else {
                        return MPV_ERROR_INVALID_PARAMETER.rawValue
                    }

                    return self.runCommand(
                        [
                            "overlay-add",
                            "63",
                            "0",
                            "0",
                            "&\(UInt(bitPattern: address))",
                            "0",
                            "bgra",
                            String(bitmap.width),
                            String(bitmap.height),
                            String(bitmap.stride),
                            String(width),
                            String(height),
                        ]
                    )
                }

                if status < 0 {
                    _ = self.runCommand(["overlay-remove", "63"])
                }

                continuation.resume(returning: status >= 0)
            }
        }
    }

    func clearPictureInPictureOverlay() {
        queue.async { [weak self] in
            guard let self, self.handle != nil else { return }

            _ = self.runCommand(["overlay-remove", "63"])
        }
    }

    func seekForPictureInPicture(to time: Duration) async -> Bool {
        await (try? performSeek(.absolute(time), timeout: .seconds(8), pausesAfterEnd: true)) != nil
    }
}
