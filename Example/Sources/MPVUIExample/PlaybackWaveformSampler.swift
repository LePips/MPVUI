import Foundation

/// One bar per frequency band, from bass on the left to treble on the right.
struct PlaybackWaveformSampler {

    static let interval = Duration.milliseconds(40)
    static let silence = Array(repeating: 0.0, count: 5)

    private var levels = silence

    mutating func sample(_ bands: [Double]?) -> [Double] {
        guard let bands, bands.count == levels.count else {
            levels = Self.silence
            return levels
        }

        let meanPower = bands.reduce(0) { $0 + $1 * $1 } / Double(bands.count)
        guard meanPower.isFinite, meanPower > 1e-6 else {
            levels = Self.silence
            return levels
        }

        // Share one gain across the spectrum. Leave typical mixes alone,
        // reserve headroom for loud passages and limit the lift on quiet ones.
        let meanDB = 10 * log10(meanPower)
        let gainDB = min(14, min(-17, max(-23, meanDB)) - meanDB)
        for (index, rms) in bands.enumerated() {
            // Emphasize differences between bands. The treble band generally
            // carries less power, so give it a small lift.
            let bandDB = 20 * log10(max(rms, 1e-6))
            let contrastDB = 0.5 * (bandDB - meanDB)
            let trebleDB = index == bands.count - 1 ? 4.0 : 0.0
            let displayDB = bandDB + gainDB + contrastDB + trebleDB

            // Soft clipping around -18 dB keeps peaks distinct. Respond to
            // attacks quickly, then let each band settle independently.
            let target = 1 / (1 + exp((-18 - displayDB) / 4))
            let response = target > levels[index] ? 0.9 : 0.55
            levels[index] += response * (target - levels[index])
        }
        return levels
    }
}
