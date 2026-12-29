package mpvui

/** Parametric audio adjustments. The shared session clamps gains and preamp to [gainRange] in dB. */
data class AudioEqualizer(
    val isEnabled: Boolean = false,
    val bands: List<Band> = Preset.FLAT.bands,
    val gainRange: ClosedFloatingPointRange<Double> = -12.0..12.0,
    val preamp: Double = 0.0,
    val automaticHeadroom: Boolean = true,
) {
    init {
        require(gainRange.start.isFinite() && gainRange.endInclusive.isFinite() && 0.0 in gainRange)
        require(preamp.isFinite())
    }

    /** Center frequency in Hz, gain in dB and dimensionless quality factor. */
    data class Band(val frequency: Double, val gain: Double = 0.0, val q: Double = 1.414) {
        init {
            require(frequency > 0 && frequency <= 999_999 && q > 0 && q <= 99_999 && gain.isFinite())
        }
    }

    /** Starting curves. Custom configurations may use any set of bands. */
    enum class Preset(vararg gains: Int) {
        FLAT(0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
        BASS_BOOST(5, 5, 4, 2, 0, 0, 0, 0, 0, 0),
        TREBLE_BOOST(0, 0, 0, 0, 0, 0, 1, 3, 4, 4),
        VOCAL(-3, -2, -1, 0, 1, 2, 3, 2, 0, -1);

        val bands: List<Band> = List(gains.size) { Band(31.25 * (1 shl it), gains[it].toDouble()) }
    }

    /** Processing reported by the current output. A limited sample rate excludes bands at or above Nyquist. */
    enum class Status {
        DISABLED, FLAT, PENDING, ACTIVE, LIMITED_BY_SAMPLE_RATE, UNAVAILABLE,
    }

    /** Whether the curve requires decoded audio before considering the track's sample rate. */
    val requiresProcessing: Boolean get() = isEnabled && (
        bands.any { it.gain.coerceIn(gainRange) != 0.0 } ||
            preamp.coerceIn(gainRange) < 0 || (!automaticHeadroom && preamp.coerceIn(gainRange) > 0)
    )

    internal val initialStatus: Status get() = when {
        !isEnabled -> Status.DISABLED
        requiresProcessing -> Status.PENDING
        else -> Status.FLAT
    }

    /** Replaces the bands and zeros preamp, preserving the enabled state, gain range and headroom policy. */
    fun withPreset(preset: Preset): AudioEqualizer = copy(
        bands = preset.bands.map { it.copy(gain = it.gain.coerceIn(gainRange)) },
        preamp = 0.0,
    )

    /** Returns a flat curve with the same frequencies and bandwidths. */
    fun reset(): AudioEqualizer = copy(bands = bands.map { it.copy(gain = 0.0) }, preamp = 0.0)
}
