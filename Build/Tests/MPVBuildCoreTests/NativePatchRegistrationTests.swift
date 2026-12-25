import Foundation
@testable import MPVBuildCore
import Testing

/// Registration integrity only. Production HDR/Dolby behavior is exercised by
/// the sanitizer harness in Build/Tests/NativeHDR, not by this lock-file check.
struct NativePatchRegistrationTests {

    private var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test
    func `registered native patches match their locked bytes`() throws {
        try lock().validate(root: root)
    }

    @Test
    func `native TLS libraries include the audited fixes on every target`() throws {
        let native = try lock()
        let tls = try #require(native.apple.dependencies.first { $0.id == "gnutls" })
        #expect(tls.version.compare("3.8.13", options: .numeric) != .orderedAscending)
        #expect(tls.url.hasSuffix("/gnutls-\(tls.version).tar.xz"))
        for name in ["gnutls", "libtasn1"] {
            let source = try #require(native.apple.dependencies.first { $0.id == name })
            #expect(source.buildsFromSource && source.runtime.isEmpty)
            #expect(Set(source.slices) == Set(native.apple.slices.map(\.id)))
            #expect(source.libraries.map(\.target) == [name])
            #expect(source.consumers.contains("ffmpeg"))
        }

        let mbed = try #require(native.android.archives["mbedtls"])
        let filename = try #require(URL(string: mbed.url)?.lastPathComponent)
        #expect(filename.hasPrefix("mbedtls-3.6."))
        #expect(filename.compare("mbedtls-3.6.8.tar.bz2", options: .numeric) != .orderedAscending)
    }

    @Test
    func `encoding the shared lock preserves both platform sections`() throws {
        let original = try Data(contentsOf: root.appendingPathComponent("Build/Inputs.lock.json"))

        let before = try #require(JSONSerialization.jsonObject(with: original) as? NSDictionary)
        let after = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(lock())) as? NSDictionary)
        #expect(before == after)
    }

    @Test
    func `Apple build inputs exclude Android changes`() throws {
        let native = try lock()

        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(native)) as? [String: Any])
        var android = try #require(object["android"] as? [String: Any])
        android["recipe"] = String(repeating: "a", count: 40)
        object["android"] = android

        let changed = try JSONDecoder().decode(NativeLock.self, from: JSONSerialization.data(withJSONObject: object))

        #expect(try fingerprint(native.appleBuildInputs) == fingerprint(changed.appleBuildInputs))
        #expect(try fingerprint(native) != fingerprint(changed))
        let applePatches = try Set(native.source("ffmpeg").patches.map(\.path))
        let androidPatches = try Set(native.source("ffmpeg", platform: .android).patches.map(\.path))
        #expect(applePatches.allSatisfy { !$0.hasPrefix("Build/Android/") })
        #expect(applePatches.intersection(androidPatches) == [
            "Build/Patches/ffmpeg/0008-dash-live-seekability.patch",
            "Build/Patches/ffmpeg/0010-aiff-g726-codeword-alignment.patch",
            "Build/Patches/ffmpeg/0011-match-legacy-flv-video-tags.patch",
            "Build/Patches/ffmpeg/0012-stream-tls-options-and-seekability.patch",
            "Build/Patches/ffmpeg/0013-handle-mmst-end-of-stream.patch",
            "Build/Patches/ffmpeg/0014-preserve-rtmpts-transport.patch",
            "Build/Patches/ffmpeg/0015-preserve-dash-segment-list-sequence.patch",
            "Build/Patches/ffmpeg/0016-pad-rtmpe-shared-secret.patch",
            "Build/Patches/ffmpeg/0018-map-hls-timestamp-resets.patch",
            "Build/Patches/ffmpeg/0019-scope-http-requests.patch",
        ])
        #expect(androidPatches.subtracting(applePatches).allSatisfy { $0.hasPrefix("Build/Android/") })
    }

    @Test(arguments: ["mpv", "ffmpeg", "libplacebo"])
    func `changed patch bytes are rejected before building`(source: String) throws {
        let lock = try lock()
        let fixture = try copiedPatchTree()
        defer { try? FileManager.default.removeItem(at: fixture) }

        let patches = source == "libplacebo" ? lock.android.git[source]?.patches ?? [] : try lock.source(source).patches

        let patch = try #require(patches.first)
        let path = fixture.appendingPathComponent(patch.path)
        var bytes = try Data(contentsOf: path)
        bytes.append(contentsOf: "\nchanged\n".utf8)
        try bytes.write(to: path)

        do {
            try lock.validate(root: fixture)

            Issue.record("Modified patch bytes were accepted")
        } catch let error as BuildError {
            #expect(error.localizedDescription == "Patch checksum drift: \(patch.path)")
        }
    }

    @Test(arguments: ["mpv", "ffmpeg", "Android"])
    func `unregistered patches are rejected rather than silently omitted`(source: String) throws {
        let lock = try lock()
        let fixture = try copiedPatchTree()
        defer { try? FileManager.default.removeItem(at: fixture) }

        let directory = source == "Android" ? "Build/Android/Patches" : "Build/Patches/\(source)"
        try Data("unregistered patch".utf8).write(to: fixture.appendingPathComponent("\(directory)/unregistered.patch"))

        do {
            try lock.validate(root: fixture)

            Issue.record("An unregistered patch was accepted")
        } catch let error as BuildError {
            #expect(error.localizedDescription == "Missing or unexpected \(source) patches")
        }
    }

    private func lock() throws -> NativeLock {
        try JSONDecoder().decode(NativeLock.self, from: Data(contentsOf: root.appendingPathComponent("Build/Inputs.lock.json")))
    }

    private func copiedPatchTree() throws -> URL {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("native-patch-tests-\(UUID())")

        do {
            try FileManager.default.createDirectory(at: fixture.appendingPathComponent("Build"), withIntermediateDirectories: true)

            try FileManager.default.copyItem(
                at: root.appendingPathComponent("Build/Patches"),
                to: fixture.appendingPathComponent("Build/Patches")
            )

            try FileManager.default.createDirectory(at: fixture.appendingPathComponent("Build/Android"), withIntermediateDirectories: true)

            try FileManager.default.copyItem(
                at: root.appendingPathComponent("Build/Android/Patches"),
                to: fixture.appendingPathComponent("Build/Android/Patches")
            )

            return fixture
        } catch {
            try? FileManager.default.removeItem(at: fixture)
            throw error
        }
    }
}
