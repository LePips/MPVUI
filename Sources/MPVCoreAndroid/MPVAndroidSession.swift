import CMPV
import Foundation
import MPVCore

/// Factory methods for shared playback sessions with Android video and audio options.
public enum MPVAndroidSession {

    /// Consumes one retained C session reference supplied by an Android adapter.
    /// The adapter and Swift UI then address the same session and native client.
    ///
    /// - Parameter address: A session address with one retained reference transferred to this call.
    ///   Pass each retained reference only once. Zero returns `nil`.
    public static func consumeRetainedHandle(_ address: Int64) -> MPVSession? {
        guard let pointer = UnsafeMutableRawPointer(bitPattern: Int(truncatingIfNeeded: address)) else { return nil }

        return Unmanaged<MPVSession>.fromOpaque(pointer).takeRetainedValue()
    }

    /// Creates a session with Android playback services.
    /// A platform adapter supplies content access and surfaces separately.
    ///
    /// - Parameters:
    ///   - configuration: Playback defaults and requested output policies.
    ///   - isLowPowerModeEnabled: Whether automatic rendering quality uses the battery preset.
    public static func makeSession(
        configuration: MPVSessionConfiguration = .init(videoOutput: .gpu),
        isLowPowerModeEnabled: Bool = false
    ) -> MPVSession {
        makeSession(configuration: configuration, isLowPowerModeEnabled: isLowPowerModeEnabled, prepareHandle: { _ in 0 })
    }

    /// Creates an audio queue for a Swift host that manages Android audio focus.
    @MainActor
    public static func makeAudioQueue(
        configuration: MPVSessionConfiguration = .init(videoOutput: .gpu),
        crossfadeDuration: Duration = .zero
    ) -> MPVAudioQueue {
        MPVAudioQueue(settings: configuration, platform: platformServices(), crossfadeDuration: crossfadeDuration)
    }

    package static func makeSession(
        configuration: MPVSessionConfiguration,
        isLowPowerModeEnabled: Bool,
        prepareHandle: @escaping @Sendable (OpaquePointer) -> Int32
    ) -> MPVSession {
        var platform = platformServices()
        platform.lowPowerMode = { isLowPowerModeEnabled }
        platform.prepareHandle = prepareHandle
        return MPVSession(settings: configuration, platform: platform)
    }

    private static func platformServices() -> MPVPlatformServices {
        var platform = MPVPlatformServices()
        platform.mediaPath = { url in
            let path = url.isFileURL ? url.path : url.absoluteString

            if url.scheme == "content" {
                return "mpvui-content" + path.dropFirst("content".count)
            }

            if url.scheme == "asset" {
                return "mpvui-asset://" + path.dropFirst("asset:".count).drop(while: { $0 == "/" })
            }

            return path
        }

        platform.videoOutputName = { $0 == .nativeSurface ? "mediacodec_embed" : "gpu-next" }

        platform.initialOptions = { settings, target, output in
            let display = target?.displayCapabilities ?? .unknown

            return [
                ("ao", "audiotrack,opensles,"),
                ("hwdec", MPVAndroidOutputPolicy.hardware(settings, output: output)),
                ("vd-lavc-o", MPVAndroidOutputPolicy.decoderOptions(settings, output: output, display: display)),
                ("hwdec-software-fallback", "1"),
                ("config", "no"),
                ("terminal", "no"),
                ("idle", "yes"),
                ("keep-open", "yes"),
                ("gpu-api", "opengl"),
                ("gpu-context", "android"),
                ("opengl-es", "yes"),
                ("target-colorspace-hint", "no"),
                ("target-prim", "bt.709"),
                ("target-trc", "bt.1886"),
                ("tls-verify", "yes"),
                ("sub-fonts-dir", "/system/fonts"),
                ("osd-level", "0"),
                ("input-vo-keyboard", "no"),
                ("input-default-bindings", "no")
            ]
        }

        return platform
    }
}
