import Foundation

/// GPU rendering settings. Presets control rendering workload but do not guarantee battery life.
/// Configure the initial quality before creating the player. Use ``MPVSessionCommand/setVideoShaders(_:)`` to replace shaders during
/// playback.
public struct MPVRenderingQuality: Equatable, Sendable {

    // MARK: - Types

    /// A gpu-next shader in mpv's GLSL hook format.
    public enum ShaderSource: Equatable, Sendable {

        /// A readable local shader file. Keep it available while the player uses it.
        case file(URL)
        /// UTF-8 shader source, including mpv directives such as `//!HOOK MAIN`.
        case glsl(String)
    }

    /// A method for reducing output quantization artifacts.
    public enum Dithering: String, CaseIterable, Sendable {

        /// Disables dithering for the battery preset and uses mpv's fruit method otherwise.
        case automatic
        /// Disables output dithering.
        case disabled
        /// Uses an ordered dithering pattern.
        case ordered
        /// Uses mpv's fruit dithering method.
        case fruit
        /// Diffuses quantization error into neighboring pixels.
        case errorDiffusion = "error-diffusion"
    }

    /// A method for fitting colors into the output gamut.
    public enum GamutMapping: String, CaseIterable, Sendable {

        /// Lets mpv choose the gamut-mapping method.
        case automatic = "auto"
        /// Uses perceptual gamut mapping.
        case perceptual
        /// Uses relative colorimetric gamut mapping.
        case relative
        /// Prioritizes color saturation.
        case saturation
        /// Uses absolute colorimetric gamut mapping.
        case absolute
        /// Desaturates colors to fit the output gamut.
        case desaturate
        /// Darkens colors to fit the output gamut.
        case darken
        /// Clips colors outside the output gamut.
        case clip
    }

    /// Whether the renderer estimates peak brightness from frames.
    public enum PeakDetection: String, CaseIterable, Sendable {

        /// Lets mpv choose whether to detect peak brightness.
        case automatic = "auto"
        /// Enables frame-based peak brightness detection.
        case enabled = "yes"
        /// Disables frame-based peak brightness detection.
        case disabled = "no"
    }

    /// A base set of GPU rendering options.
    public enum Preset: String, CaseIterable, Sendable {

        /// Selects ``battery`` in Low Power Mode or ``balanced`` otherwise, at renderer creation.
        case automatic
        /// Uses lower-cost rendering options.
        case battery
        /// Balances rendering cost and filtering quality.
        case balanced
        /// Uses more demanding scaling and filtering options.
        case highQuality
    }

    /// A filter for resizing video or chroma planes.
    public enum Scaling: String, CaseIterable, Sendable {

        /// Bilinear interpolation.
        case bilinear
        /// Bicubic interpolation.
        case bicubic
        /// Lanczos scaling.
        case lanczos
        /// Elliptical weighted-average Lanczos scaling.
        case ewaLanczos = "ewa_lanczos"
        /// A sharper elliptical weighted-average Lanczos filter.
        case ewaLanczosSharp = "ewa_lanczossharp"
    }

    /// A curve for mapping brightness into the output range.
    public enum ToneMapping: String, CaseIterable, Sendable {

        /// Lets mpv choose the tone-mapping curve.
        case automatic = "auto"
        /// Uses spline tone mapping.
        case spline
        /// Uses Mobius tone mapping.
        case mobius
        /// Uses Reinhard tone mapping.
        case reinhard
        /// Uses Hable tone mapping.
        case hable
        /// Clips brightness outside the output range.
        case clip
        /// Uses the BT.2390 tone-mapping curve.
        case bt2390 = "bt.2390"
    }

    /// A creative input LUT. Display calibration belongs to ``MPVColorManagement``.
    /// Excludes conversion LUTs because they replace output color management.
    public struct LUT: Equatable, Sendable {

        /// The input encoding used by a creative LUT.
        public enum Domain: String, CaseIterable, Sendable {

            /// Uses the source's native color encoding.
            case native
            /// Uses mpv's normalized LUT input encoding.
            case normalized
        }

        /// The color encoding expected by the LUT.
        public let domain: Domain
        /// The local LUT file URL.
        public let url: URL

        /// Creates a creative LUT with the specified input encoding.
        public init(url: URL, domain: Domain = .native) {
            self.domain = domain
            self.url = url
        }
    }

    // MARK: - Boolean options

    /// Whether to reduce color banding. Uses the preset when `nil`.
    /// - Note: Has no effect with sample-buffer output.
    public let isDebandingEnabled: Bool?

    // MARK: - Numeric options

    /// The requested antiringing strength. Rendering clamps finite values to `0...1`.
    /// Uses the preset when `nil` and ignores non-finite values.
    /// - Note: Has no effect with sample-buffer output.
    public let antiringing: Double?

    /// The requested chroma antiringing strength. Rendering clamps finite values to `0...1`.
    /// Uses the preset when `nil` and ignores non-finite values.
    /// - Note: Has no effect with sample-buffer output.
    public let chromaAntiringing: Double?

    // MARK: - Policies

    /// The chroma scaling filter. Uses the preset when `nil`.
    /// - Note: Has no effect with sample-buffer output.
    public let chromaScaling: Scaling?

    /// Output dithering. Uses the preset when `nil`.
    /// - Note: Has no effect with sample-buffer output.
    public let dithering: Dithering?

    /// The gamut-mapping method. Uses the preset when `nil`.
    /// - Note: Has no effect with sample-buffer output.
    public let gamutMapping: GamutMapping?

    /// Peak brightness detection. Uses the preset when `nil`.
    /// - Note: Has no effect with sample-buffer output.
    public let peakDetection: PeakDetection?

    /// The base preset used before applying overrides.
    /// - Note: Has no effect with sample-buffer output.
    public let preset: Preset

    /// The video scaling filter. Uses the preset when `nil`.
    /// - Note: Has no effect with sample-buffer output.
    public let scaling: Scaling?

    /// The tone-mapping curve. Uses the preset when `nil`.
    /// - Note: Has no effect with sample-buffer output.
    public let toneMapping: ToneMapping?

    // MARK: - Resources

    /// An optional creative input LUT.
    /// - Note: Has no effect with sample-buffer output.
    public let lut: LUT?

    /// The ordered shader chain for GPU output. The renderer applies each hook at its declared stage.
    public internal(set) var shaderSources: [ShaderSource]

    /// The local file entries in the shader chain, in application order.
    public var shaders: [URL] {
        shaderSources.compactMap {
            if case let .file(url) = $0 {
                url
            } else {
                nil
            }
        }
    }

    /// Creates rendering settings with optional preset overrides.
    /// Local files in `shaders` precede entries in `shaderSources`. Use `shaderSources` to interleave files and GLSL.
    public init(
        antiringing: Double? = nil,
        chromaAntiringing: Double? = nil,
        chromaScaling: Scaling? = nil,
        isDebandingEnabled: Bool? = nil,
        dithering: Dithering? = nil,
        gamutMapping: GamutMapping? = nil,
        lut: LUT? = nil,
        peakDetection: PeakDetection? = nil,
        preset: Preset = .automatic,
        scaling: Scaling? = nil,
        shaders: [URL] = [],
        shaderSources: [ShaderSource] = [],
        toneMapping: ToneMapping? = nil
    ) {
        self.antiringing = antiringing
        self.chromaAntiringing = chromaAntiringing
        self.chromaScaling = chromaScaling
        self.isDebandingEnabled = isDebandingEnabled
        self.dithering = dithering
        self.gamutMapping = gamutMapping
        self.lut = lut
        self.peakDetection = peakDetection
        self.preset = preset
        self.scaling = scaling
        self.shaderSources = shaders.map(ShaderSource.file) + shaderSources
        self.toneMapping = toneMapping
    }
}

/// Requested and accepted renderer quality settings.
public struct MPVRenderingQualityStatus: Equatable, Sendable {

    /// The rendering settings requested by the caller.
    public var requested: MPVRenderingQuality
    /// The preset selected after resolving automatic behavior.
    public var resolvedPreset: MPVRenderingQuality.Preset
    /// The video output used by the renderer.
    public var backend: MPVVideoOutput
    /// Option values reported by mpv after configuration. These do not measure image quality.
    public var effectiveOptions: [String: String]
    /// Requested features that the renderer cannot apply.
    public var unsupportedFeatures: [String]

    /// Whether changing the quality configuration requires recreating the renderer and reloading media.
    /// Always `true`. Replace just the shader chain during playback with ``MPVSessionCommand/setVideoShaders(_:)``.
    public var requiresReload: Bool {
        true
    }

    /// Creates a snapshot of requested and accepted rendering settings.
    public init(
        requested: MPVRenderingQuality = .init(),
        resolvedPreset: MPVRenderingQuality.Preset = .balanced,
        backend: MPVVideoOutput = .metal,
        effectiveOptions: [String: String] = [:],
        unsupportedFeatures: [String] = []
    ) {
        self.requested = requested
        self.resolvedPreset = resolvedPreset
        self.backend = backend
        self.effectiveOptions = effectiveOptions
        self.unsupportedFeatures = unsupportedFeatures
    }
}
