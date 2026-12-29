package mpvui

import mpvui.internal.CoreWire
import mpvui.internal.coreFields
import org.junit.Assert.*
import org.junit.Test

class AudioEqualizerTest {
    @Test fun customCurvesAndEffectiveStatusSurviveTheWire() {
        val curve = AudioEqualizer(
            isEnabled = true,
            bands = listOf(AudioEqualizer.Band(275.5, -19.5, 1.8), AudioEqualizer.Band(28_000.0, 3.0)),
            gainRange = -26.5..16.0,
            preamp = -3.25,
            automaticHeadroom = false,
        )
        val snapshot = CoreWire.snapshot(CoreWire.encode(mapOf(
            "audioEqualizer" to curve.coreFields(), "audioEqualizerStatus" to "LIMITED_BY_SAMPLE_RATE",
        )))
        assertEquals(curve, snapshot.audioEqualizer)
        assertEquals(AudioEqualizer.Status.LIMITED_BY_SAMPLE_RATE, snapshot.audioEqualizerStatus)
        assertTrue(curve.requiresProcessing)
        assertFalse(curve.copy(isEnabled = false).requiresProcessing)
        assertFalse(curve.reset().requiresProcessing)
        assertEquals(curve.copy(preamp = 0.0, bands = curve.bands.map { it.copy(gain = 0.0) }), curve.reset())
    }

    @Test fun presetsHonorCustomGainLimitsAndSwitches() {
        val value = AudioEqualizer(gainRange = -3.0..2.0, preamp = -1.0, automaticHeadroom = false)
        val bass = value.withPreset(AudioEqualizer.Preset.BASS_BOOST)
        assertFalse(bass.isEnabled)
        assertFalse(bass.automaticHeadroom)
        assertEquals(0.0, bass.preamp, 0.0)
        assertEquals(2.0, bass.bands.first().gain, 0.0)
        assertEquals(16_000.0, bass.bands.last().frequency, 0.0)
        assertEquals(AudioEqualizer.Status.FLAT, bass.copy(isEnabled = true).withPreset(AudioEqualizer.Preset.FLAT).initialStatus)
        assertFalse(AudioEqualizer(isEnabled = true, bands = emptyList(), preamp = 2.0).requiresProcessing)
        assertTrue(AudioEqualizer(isEnabled = true, bands = emptyList(), preamp = -2.0).requiresProcessing)
    }

    @Test fun nonfiniteSettingsAndIncompleteBandRecordsAreRejected() {
        assertThrows(IllegalArgumentException::class.java) { AudioEqualizer(preamp = Double.NaN) }
        assertThrows(IllegalArgumentException::class.java) { AudioEqualizer.Band(440.0, q = 0.0) }
        val fields = AudioEqualizer().coreFields() + ("bands" to listOf(275.5, -3.0))
        assertThrows(IllegalArgumentException::class.java) {
            CoreWire.snapshot(CoreWire.encode(mapOf("audioEqualizer" to fields)))
        }
    }
}
