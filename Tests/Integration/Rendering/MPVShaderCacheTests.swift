import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVShaderCacheTests {

    @Test
    func `metal players reuse shaders compiled by an earlier player`() async throws {
        let directory = try TemporaryTestDirectory()
        defer { directory.remove() }
        let options = ["gpu-shader-cache-dir": directory.url.path]

        try await render(options)
        let compiled = try contents(of: directory.url)
        #expect(!compiled.isEmpty)

        try await render(options)
        #expect(try contents(of: directory.url) == compiled)
    }

    @Test
    func `hosts can turn the default shader cache off`() throws {
        let expected = try #require(MPVShaderCache.directory?.path)

        for (options, isEnabled) in [([:], "yes"), (["gpu-shader-cache": "no"], "no")] {
            let engine = MPVSession(configuration: .init(
                additionalOptions: ["ao": "null"].merging(options) { $1 },
                videoOutput: .metal
            )) { _ in }
            defer { engine.shutdownSynchronously() }

            engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 1)

            engine.queue.sync {
                #expect(engine.getString("options/gpu-shader-cache-dir") == expected)
                #expect(engine.getString("options/gpu-shader-cache") == isEnabled)
            }
        }
    }

    private func render(_ options: [String: String]) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"].merging(options) { $1 },
            automaticallyPlays: false,
            hdrPolicy: .disabled,
            videoOutput: .metal
        ))
        defer { fixture.close() }

        try await fixture.loadPaused()
        #expect(fixture.player.lastError == nil)
    }

    private func contents(of directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }
}
