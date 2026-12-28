import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration, .nativePatch))
struct MPVNativeStartupOptionTests {

    static let options = [
        ("vo", "gpu-next"),
        ("gpu-api", "vulkan"),
        ("gpu-context", "moltenvk"),
        ("external-surface-size", "640x360"),
        ("target-colorspace-hint", "yes"),
        ("input-default-bindings", "no"),
        ("title", "mpv"),
        ("subs-match-os-language", "yes"),
        ("subs-fallback", "yes"),
        ("sub-text-intercept", "yes"),
        ("ao", "avfoundation,"),
        ("ao-avfoundation-accept-compressed", "yes"),
        ("ao-avfoundation-compressed-lead", "1"),
        ("ao-avfoundation-compressed-lead", "30"),
        ("ao-avfoundation-max-lookahead", "0"),
        ("ao-avfoundation-max-lookahead", "2"),
        ("ao-avfoundation-max-lookahead", "10"),
        ("avfoundation-native-dovi-profile7", "no"),
        ("avfoundation-native-dovi-profile7", "p8.1"),
        ("hwdec", "auto-safe"),
        ("hwdec", "videotoolbox,auto-safe"),
        ("hwdec-threads", "1"),
        ("hwdec-threads", "2"),
        ("swapchain-depth", "2"),
        ("gpu-shader-cache-dir", "/tmp"),
        ("hwdec-software-fallback", "auto"),
        ("hwdec-software-fallback", "yes"),
        ("hwdec-software-fallback", "no"),
        ("hwdec-software-fallback", "3"),
        ("cache", "auto"),
        ("cache-secs", "10"),
        ("cache-pause", "yes"),
        ("cache-pause-initial", "yes"),
        ("cache-pause-wait", "1"),
        ("loop-file", "no"),
        ("volume", "100"),
        ("speed", "1"),
        ("target-prim", "display-p3"),
        ("target-trc", "linear"),
        ("target-peak", "812"),
        ("target-contrast", "inf"),
        ("target-contrast", "auto"),
        ("target-peak", "203"),
        ("target-trc", "srgb"),
        ("target-peak", "auto"),
    ]

    @MainActor
    @Test(.serialized, arguments: ["aac", "msmpeg4v1", "msmpeg4v2", "msmpeg4v3", "webp", "webp_anim", "prores_raw"])
    func `bundled mpv exposes required media decoder`(codec: String) throws {
        let session = try NativePlaybackSession()
        defer { session.close() }

        let decoders = try #require(session.property("decoder-list")?.arrayValue)
        let names = Set(decoders.compactMap { $0.mapValue?["codec"]?.stringValue })

        #expect(names.contains(codec), "Missing decoder: \(codec)")
    }

    @Test(arguments: options)
    func `bundled mpv accepts required startup option`(name: String, value: String) throws {
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        #expect(mpv_set_option_string(handle, name, value) >= 0, "Bundled mpv rejected \(name)=\(value)")
    }

    @MainActor
    @Test(arguments: [nil, "${media-title}"])
    func `sessions use a constant window title unless a host sets one`(title: String?) {
        var options = ["ao": "null"]
        options["title"] = title
        let engine = MPVSession(configuration: .init(additionalOptions: options)) { _ in }
        defer { engine.shutdownSynchronously() }

        engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 1)

        engine.queue.sync {
            #expect(engine.getString("options/title") == title ?? "mpv")
        }
    }

    #if os(macOS)
    @Test(arguments: MPVBuiltInScripts.none.keys.sorted())
    func `bundled mpv accepts script option`(name: String) throws {
        let handle = try #require(mpv_create())
        defer { mpv_destroy(handle) }

        #expect(mpv_set_option_string(handle, name, "no") >= 0, "Bundled mpv rejected \(name)")
    }

    @MainActor
    @Test
    func `players skip interface scripts unless a host enables one`() {
        let engine = MPVSession(configuration: .init(additionalOptions: ["ao": "null", "load-stats-overlay": "yes"])) { _ in }
        defer { engine.shutdownSynchronously() }

        engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 1)

        engine.queue.sync {
            for name in MPVBuiltInScripts.withoutInterface.keys {
                #expect(engine.getString("options/\(name)") == (name == "load-stats-overlay" ? "yes" : "no"), "\(name)")
            }

            #expect(engine.getString("options/ytdl") == "yes")
        }
    }
    #endif
}
