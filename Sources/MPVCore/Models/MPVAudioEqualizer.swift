import Foundation

/// A parametric equalizer. Frequencies are in Hz and gains are in dB.
/// Set this before loading media or pass an edited copy to the player during playback.
public struct MPVAudioEqualizer: Equatable, Sendable, Codable {

    /// One peaking biquad applied equally to all channels.
    public struct Band: Equatable, Sendable, Codable {

        /// Center frequency in Hz. Centers at or above Nyquist are omitted.
        public var frequency: Double
        /// Gain at the center frequency in dB.
        public var gain: Double
        /// Quality factor. Larger values narrow the affected frequency range.
        public var q: Double

        /// Creates a band at the given frequency and quality factor.
        public init(frequency: Double, gain: Double = 0, q: Double = 1.414) {
            self.frequency = frequency
            self.gain = gain
            self.q = q
        }
    }

    /// Starting curves that can be edited like any other set of bands.
    public enum Preset: String, CaseIterable, Codable, Sendable {

        /// Unity gain at every frequency.
        case flat
        /// Emphasizes low frequencies.
        case bassBoost
        /// Emphasizes high frequencies.
        case trebleBoost
        /// Emphasizes the vocal range.
        case vocal

        /// The preset's center frequencies and gains.
        public var bands: [Band] {
            let gains: [Double] = switch self {
            case .flat: Array(repeating: 0, count: 10)
            case .bassBoost: [5, 5, 4, 2, 0, 0, 0, 0, 0, 0]
            case .trebleBoost: [0, 0, 0, 0, 0, 0, 1, 3, 4, 4]
            case .vocal: [-3, -2, -1, 0, 1, 2, 3, 2, 0, -1]
            }

            return gains.enumerated().map { Band(frequency: 31.25 * Double(1 << $0.offset), gain: $0.element) }
        }
    }

    /// How the current audio path is handling the requested curve.
    public enum Status: String, Sendable, Codable {

        /// Processing is switched off.
        case disabled
        /// The effective curve has unity gain and is bypassed.
        case flat
        /// Waiting for audio or a change to the playback route.
        case pending
        /// The local PCM filter is engaged. Compressed Atmos metadata is unavailable.
        case active
        /// One or more adjusted bands cannot be applied at the current sample rate.
        case limitedBySampleRate
        /// The current track or output cannot process the curve.
        case unavailable
        /// Equalization is applied before external AAC encoding.
        case external
        /// The external item cannot use the requested curve.
        case externalUnavailable
    }

    /// Enables processing without discarding the stored curve when turned off.
    public var isEnabled: Bool
    /// Ordered bands. Invalid center frequencies and quality factors are discarded.
    public var bands: [Band] {
        didSet { Self.normalize(&bands, range: gainRange) }
    }

    /// Limits on band gain and preamp, expanded to include zero and bounded by FFmpeg's supported gains.
    public var gainRange: ClosedRange<Double> {
        didSet {
            gainRange = Self.range(gainRange)
            Self.normalize(&bands, range: gainRange)
            preamp = Self.gain(preamp, range: gainRange)
        }
    }

    /// Input gain in dB, before headroom compensation.
    public var preamp: Double {
        didSet { preamp = Self.gain(preamp, range: gainRange) }
    }

    /// Limits the preamp to leave space for overlapping boosts. This is not a peak limiter.
    public var automaticHeadroom: Bool

    /// Whether the curve needs decoded audio before accounting for the track's sample rate.
    public var requiresProcessing: Bool {
        requiresProcessing(sampleRate: nil)
    }

    package var initialStatus: Status {
        isEnabled ? (requiresProcessing ? .pending : .flat) : .disabled
    }

    /// Creates an equalizer, disabled and flat by default. An empty band list permits preamp-only processing.
    public init(
        isEnabled: Bool = false,
        bands: [Band] = Preset.flat.bands,
        gainRange: ClosedRange<Double> = -12 ... 12,
        preamp: Double = 0,
        automaticHeadroom: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.gainRange = Self.range(gainRange)
        self.bands = bands
        Self.normalize(&self.bands, range: self.gainRange)
        self.preamp = Self.gain(preamp, range: self.gainRange)
        self.automaticHeadroom = automaticHeadroom
    }

    /// Decodes settings with the same validation used for live edits.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            isEnabled: values.decode(Bool.self, forKey: .isEnabled),
            bands: values.decode([Band].self, forKey: .bands),
            gainRange: values.decode(ClosedRange<Double>.self, forKey: .gainRange),
            preamp: values.decode(Double.self, forKey: .preamp),
            automaticHeadroom: values.decode(Bool.self, forKey: .automaticHeadroom)
        )
    }

    private static func range(_ range: ClosedRange<Double>) -> ClosedRange<Double> {
        max(-900, min(0, range.lowerBound)) ... min(900, max(0, range.upperBound))
    }

    private static func gain(_ value: Double, range: ClosedRange<Double>) -> Double {
        value.isFinite ? clamped(value, to: range) : 0
    }

    private static func normalize(_ bands: inout [Band], range: ClosedRange<Double>) {
        // Native AVOption limits. Never send invalid expressions to the graph parser.
        bands.removeAll { !($0.frequency > 0 && $0.frequency <= 999_999 && $0.q > 0 && $0.q <= 99999) }
        for index in bands.indices where !range.contains(bands[index].gain) {
            bands[index].gain = gain(bands[index].gain, range: range)
        }
    }

    /// Replaces the bands and clears the preamp, retaining the gain range and switches.
    public mutating func apply(_ preset: Preset) {
        bands = preset.bands
        preamp = 0
    }

    /// Clears gain and preamp while retaining custom frequencies, widths, limits and switches.
    public mutating func reset() {
        bands = bands.map { Band(frequency: $0.frequency, q: $0.q) }
        preamp = 0
    }

    package func requiresProcessing(sampleRate: Int?) -> Bool {
        let nyquist = sampleRate.map { Double($0) / 2 } ?? .infinity
        return isEnabled && (preamp < 0 || (!automaticHeadroom && preamp > 0)
            || bands.contains { $0.gain != 0 && $0.frequency < nyquist })
    }
}

extension MPVAudioEqualizer {

    struct Graph: Equatable {

        let bands: [Band]
        let preamp: Double

        // Offline encoders never receive live commands. Omit their unity-gain biquads.
        func chain(includingFlatBands: Bool) -> String {
            var chain = "volume@pre=\(preamp)dB"
            for (index, band) in bands.enumerated() where includingFlatBands || band.gain != 0 {
                chain += ",equalizer@b\(index)=f=\(band.frequency):t=q:w=\(band.q):g=\(band.gain)"
            }
            return chain
        }

        func sameLayout(as other: Graph) -> Bool {
            bands.elementsEqual(other.bands) { $0.frequency == $1.frequency && $0.q == $1.q }
        }
    }

    // Bound the summed boost over logarithmic frequency intervals. A peaking
    // biquad is strongest at its center and decreases to either side. Digital
    // frequency warping only narrows the analog response on this log scale.
    private static func headroom(for bands: [Band]) -> Double {
        let boosts = bands.filter { $0.gain > 0 }
        guard boosts.count > 1 else { return boosts.first?.gain ?? 0 }

        let lowest = boosts.reduce(Double.infinity) { min($0, $1.frequency) }
        let highest = boosts.reduce(0.0) { max($0, $1.frequency) }
        let peaks = boosts.map { (band: $0, gain: pow(10, $0.gain / 20)) }
        var peak = 0.0
        var lower = lowest
        repeat {
            let upper = min(highest, lower * 1.0594630943592953) // one semitone
            var total = 0.0
            for (band, gain) in peaks {
                let ratio = clamped(band.frequency, to: lower ... upper) / band.frequency
                let distance = band.q * (ratio - 1 / ratio)
                let squared = distance * distance
                guard squared.isFinite else { continue }

                total += 10 * log10((squared + gain) / (squared + 1 / gain))
            }
            peak = max(peak, total)
            guard upper > lower else { break }

            lower = upper
        } while lower < highest
        return peak
    }

    /// Produces a single-input, single-output FFmpeg audio chain, without mpv's wrapper.
    package func filterChain(sampleRate: Int?) -> String? {
        processing(sampleRate: sampleRate).graph?.chain(includingFlatBands: false)
    }

    func processing(sampleRate: Int?) -> (graph: Graph?, status: Status) {
        guard requiresProcessing else { return (nil, initialStatus) }

        let nyquist = sampleRate.map { Double($0) / 2 } ?? .infinity
        let limited = bands.contains { $0.gain != 0 && $0.frequency >= nyquist }
        let supported = bands.filter { $0.frequency < nyquist }
        let level = automaticHeadroom ? min(preamp, -Self.headroom(for: supported)) : preamp
        guard level != 0 || supported.contains(where: { $0.gain != 0 }) else {
            return (nil, limited ? .limitedBySampleRate : .flat)
        }

        return (Graph(bands: supported, preamp: level), limited ? .limitedBySampleRate : .active)
    }
}
