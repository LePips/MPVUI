import Foundation

package enum MPVRenderingOptions {

    package struct Resolution {

        var preset: MPVRenderingQuality.Preset
        var options: [String: String]
        fileprivate var otherUnsupportedFeatures: [String]
        var shaderChain = ShaderChain()

        var unsupportedFeatures: [String] {
            shaderChain.issues + otherUnsupportedFeatures
        }

        var shaderPaths: [String] {
            shaderChain.paths
        }
    }

    struct ShaderChain {

        private(set) var paths: [String] = []
        private(set) var issues: [String] = []

        init(_ sources: [MPVRenderingQuality.ShaderSource] = []) {
            for (index, source) in sources.enumerated() {
                switch source {
                case let .file(url):
                    var directory: ObjCBool = false
                    if url.isFileURL, !url.path.contains("\0"),
                       FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue,
                       FileManager.default.isReadableFile(atPath: url.path)
                    {
                        paths.append(url.path)
                    } else {
                        issues.append("Unreadable local shader: \(url.lastPathComponent)")
                    }

                case let .glsl(text):
                    // libmpv copies each node string and the renderer reads the source
                    // asynchronously from its copy of the active shader list.
                    if text.utf8.contains(0) {
                        issues.append("GLSL shader \(index + 1) contains a null byte.")
                    } else {
                        paths.append("memory://" + text)
                    }
                }
            }
        }
    }

    package static let reserved: Set<String> = [
        "scale",
        "cscale",
        "scale-antiring",
        "cscale-antiring",
        "deband",
        "dither",
        "tone-mapping",
        "gamut-mapping-mode",
        "hdr-compute-peak",
        "glsl-shaders",
        "glsl-shaders-append",
        "glsl-shader",
        "lut",
        "lut-type",
        "deinterlace",
        "deinterlace-field-parity",
    ]

    package static func hardwareDecodingOptions(
        _ decoding: MPVHardwareDecoding,
        backend: MPVVideoOutput
    ) -> [String: String] {
        // gpu-next exposes a Vulkan device, but MoltenVK has no Vulkan video
        // decoder. Try the zero-copy Apple decoder before mpv's safe fallback
        // list, which otherwise probes Vulkan first and fails in FFmpeg.
        var options = ["hwdec": decoding == .automatic && backend == .metal ? "videotoolbox,auto-safe" : decoding.rawValue]

        if backend == .metal || backend == .sampleBuffer, decoding != .disabled {
            // VideoToolbox schedules hardware decoding. Extra FFmpeg frame
            // threads retain surfaces without raising throughput. Hosts can
            // still override this through additionalOptions.
            options["hwdec-threads"] = "1"
        }

        return options
    }

    package static func resolve(
        _ quality: MPVRenderingQuality,
        backend: MPVVideoOutput,
        lowPowerMode: Bool
    ) -> Resolution {
        let preset = quality.preset == .automatic ? (lowPowerMode ? .battery : .balanced) : quality.preset

        guard backend == .metal || backend == .gpu else {
            return Resolution(
                preset: preset,
                options: [:],
                otherUnsupportedFeatures: [
                    """
                    Native output uses platform scaling and color conversion; gpu-next presets, dithering, shaders and LUTs are \
                    unavailable.
                    """
                ]
            )
        }

        let scale: MPVRenderingQuality.Scaling
        let cscale: MPVRenderingQuality.Scaling
        let antiring: Double
        let deband: Bool
        let peak: MPVRenderingQuality.PeakDetection

        switch preset {
        case .battery:
            scale = .bilinear
            cscale = .bilinear
            antiring = 0
            deband = false
            peak = .disabled

        case .highQuality:
            scale = .ewaLanczosSharp
            cscale = .ewaLanczos
            antiring = 0.7
            deband = true
            peak = .enabled

        case .automatic, .balanced:
            scale = .bicubic
            cscale = .bilinear
            antiring = 0
            deband = false
            peak = .automatic
        }

        var options = [
            // Waiting for presentation with depth 1 prevents timely rendering
            // of the next frame on iPhone. Keep two frames in flight.
            "swapchain-depth": "2",
            "scale": (quality.scaling ?? scale).rawValue,
            "cscale": (quality.chromaScaling ?? cscale).rawValue,
            "scale-antiring": normalized(quality.antiringing, fallback: antiring),
            "cscale-antiring": normalized(quality.chromaAntiringing, fallback: antiring),
            "deband": (quality.isDebandingEnabled ?? deband) ? "yes" : "no",
            "tone-mapping": (quality.toneMapping ?? .automatic).rawValue,
            "gamut-mapping-mode": (quality.gamutMapping ?? .automatic).rawValue,
            "hdr-compute-peak": (quality.peakDetection ?? peak).rawValue,
        ]

        switch quality.dithering ?? .automatic {
        case .automatic: options["dither"] = preset == .battery ? "no" : "fruit"
        case .disabled: options["dither"] = "no"
        case let value: options["dither"] = value.rawValue
        }

        var unsupported: [String] = []

        if let lut = quality.lut {
            if lut.url.isFileURL, FileManager.default.isReadableFile(atPath: lut.url.path) {
                options["lut"] = lut.url.path
                options["lut-type"] = lut.domain.rawValue
            } else {
                unsupported.append("Unreadable local LUT: \(lut.url.lastPathComponent)")
            }
        }

        return Resolution(
            preset: preset,
            options: options,
            otherUnsupportedFeatures: unsupported,
            shaderChain: ShaderChain(quality.shaderSources)
        )
    }

    package static func deinterlaceOptions(_ policy: MPVDeinterlacePolicy) -> [String: String] {
        guard policy.mode != .disabled else { return ["deinterlace": "no"] }

        if policy.algorithm == .automatic, !policy.analyzesFieldOrder, policy.outputCadence == .field {
            return [
                "deinterlace": policy.mode == .automatic ? "auto" : "yes",
                "deinterlace-field-parity": policy.fieldOrder.rawValue,
            ]
        }

        let algorithm = policy.algorithm == .automatic ? "bwdif" : policy.algorithm.rawValue
        let deint = policy.mode == .automatic ? "interlaced" : "all"

        let graph = (policy.analyzesFieldOrder ? "idet," : "")
            + "\(algorithm)=mode=\(policy.outputCadence.rawValue):parity=\(policy.fieldOrder.rawValue):deint=\(deint)"

        // mpv's lavfi wrapper negotiates software input through its autoconverter.
        return ["deinterlace": "no", "vf": "lavfi=[\(graph)]"]
    }

    package static func deinterlaceStatus(
        policy: MPVDeinterlacePolicy,
        interlaced: Bool?,
        hardwareDecoder: String?,
        automaticFilterIsActive: Bool? = nil
    ) -> MPVDeinterlaceStatus {
        var result = MPVDeinterlaceStatus()
        result.requested = policy
        result.isOutputFrameInterlaced = interlaced

        guard policy.mode != .disabled else {
            result.requiresSoftwareFrames = false
            result.isActive = false
            return result
        }

        if policy.algorithm == .automatic, !policy.analyzesFieldOrder, policy.outputCadence == .field {
            result.isActive = automaticFilterIsActive

            if automaticFilterIsActive == false {
                result.requiresSoftwareFrames = false
            } else if automaticFilterIsActive == true {
                result.effectiveFilter = "bwdif (one frame per field)"
                result.requiresSoftwareFrames = true

                result.reason = hardwareDecoder?.hasPrefix("videotoolbox") == true
                    ? "VideoToolbox frames are downloaded for the software bwdif filter."
                    : "bwdif runs on software-accessible frames."
            }
        } else {
            result.effectiveFilter = policy.algorithm == .yadif ? "yadif" : "bwdif"
            result.requiresSoftwareFrames = true
            result.reason = "Explicit lavfi processing requires software-accessible frames, including progressive frames."
        }

        return result
    }

    private static func normalized(_ value: Double?, fallback: Double) -> String {
        guard let value, value.isFinite else { return String(fallback) }

        return String(min(1, max(0, value)))
    }
}
