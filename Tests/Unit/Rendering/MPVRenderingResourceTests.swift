import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit))
struct MPVRenderingResourceTests {

    @Test(arguments: [MPVRenderingQuality.LUT.Domain.native, .normalized])
    func `readable local LUT and ordered shaders survive option resolution`(domain: MPVRenderingQuality.LUT.Domain) throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }

        let first = try files.write("first shader.glsl", contents: "//!HOOK MAIN\n")
        let second = try files.write("second.glsl", contents: "//!HOOK OUTPUT\n")
        let lut = try files.write("grade.cube", contents: "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n")

        let result = MPVRenderingOptions.resolve(
            .init(lut: .init(url: lut, domain: domain), shaders: [first, second]),
            backend: .metal,
            lowPowerMode: false
        )

        #expect(result.shaderPaths == [first.path, second.path])
        #expect(result.options["lut"] == lut.path)
        #expect(result.options["lut-type"] == domain.rawValue)
        #expect(result.unsupportedFeatures.isEmpty)
    }

    @Test
    func `inline shaders use ordered in-memory sources without retaining previous edits`() throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }
        let local = try files.write("grade:one.glsl", contents: "//!HOOK MAIN\n")
        let first = "//!HOOK LUMA\n"
        let last = "//!HOOK OUTPUT\n"
        let quality = MPVRenderingQuality(shaderSources: [.glsl(first), .file(local), .glsl(last)])
        #expect(quality.shaders == [local])
        #expect(MPVRenderingQuality(shaders: [local]) == MPVRenderingQuality(shaderSources: [.file(local)]))

        var result = MPVRenderingOptions.resolve(quality, backend: .metal, lowPowerMode: false)
        #expect(result.unsupportedFeatures.isEmpty)
        #expect(result.shaderPaths == ["memory://" + first, local.path, "memory://" + last])
        result.shaderChain = .init([.glsl(last), .glsl(first), .glsl(first)])
        #expect(result.shaderPaths == ["memory://" + last, "memory://" + first, "memory://" + first])
        result.shaderChain = .init([.glsl(first + "\0" + last)])
        #expect(result.shaderPaths.isEmpty)
        #expect(result.unsupportedFeatures == ["GLSL shader 1 contains a null byte."])
        #expect(FileManager.default.fileExists(atPath: local.path))
        let native = MPVRenderingOptions.resolve(quality, backend: .sampleBuffer, lowPowerMode: false)
        #expect(native.shaderPaths.isEmpty && !native.unsupportedFeatures.isEmpty)
    }

    @Test
    func `unreadable LUT and shader are diagnosed while valid shaders remain ordered`() throws {
        let files = try TemporaryTestDirectory()
        defer { files.remove() }

        let valid = try files.write("valid.glsl", contents: "//!HOOK MAIN\n")
        let missing = files.url.appendingPathComponent("missing.glsl")

        let remote = try #require(URL(string: "https://example.invalid/grade.cube"))

        let result = MPVRenderingOptions.resolve(
            .init(lut: .init(url: remote), shaders: [missing, valid]),
            backend: .metal,
            lowPowerMode: false
        )

        #expect(result.shaderPaths == [valid.path])
        #expect(result.options["lut"] == nil)
        #expect(result.options["lut-type"] == nil)
        #expect(result.unsupportedFeatures == ["Unreadable local shader: missing.glsl", "Unreadable local LUT: grade.cube"])
    }

    @Test(arguments: [MPVRenderingQuality.Dithering.disabled, .ordered, .fruit, .errorDiffusion])
    func `explicit dithering overrides the preset`(dithering: MPVRenderingQuality.Dithering) {
        let result = MPVRenderingOptions.resolve(.init(dithering: dithering), backend: .metal, lowPowerMode: false)

        #expect(result.options["dither"] == (dithering == .disabled ? "no" : dithering.rawValue))
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func `nonfinite antiringing uses preset defaults`(value: Double) {
        let result = MPVRenderingOptions.resolve(
            .init(antiringing: value, chromaAntiringing: value, preset: .highQuality),
            backend: .metal,
            lowPowerMode: true
        )

        #expect(result.preset == .highQuality)
        #expect(result.options["scale-antiring"] == "0.7")
        #expect(result.options["cscale-antiring"] == "0.7")
    }
}
