import array
import math
from pathlib import Path
import sys
import tempfile
import unittest
import wave

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Benchmarks"))
import analyze_airplay_audio as probe


class AirPlayAcousticsTests(unittest.TestCase):
    trace = dict(play=1000.3, pause=1002.3, resume=1005.3, ended=1009.3, positionAtPause=2)

    def capture(self, first_half=((500, 1), (750, 1)), second_half=((750, 3), (1000, 1)), background=0):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "capture.wav"
            with wave.open(str(path), "wb") as wav:
                # Exercise conversion from the microphone's rate to the analyzer's rate.
                rate = 44100
                wav.setparams((1, 2, rate, 0, "NONE", ""))
                for hz, duration in ((0, 0.5), *first_half, (0, 3.2), *second_half, (0, 0.4)):
                    amplitude = 1200 if hz else background
                    frequency = hz or 420
                    samples = array.array(
                        "h", (round(amplitude * math.sin(math.tau * frequency * i / rate)) for i in range(round(duration * rate)))
                    )
                    if sys.byteorder != "little":
                        samples.byteswap()
                    wav.writeframes(samples.tobytes())
            return probe.read_wav(path)

    def test_synchronized_capture_recovers_injected_delays_and_relative_capture_omits_absolute_latency(self):
        windows = self.capture()
        aligned = probe.analyze(windows, self.trace, 1000)
        self.assertFalse(aligned["issues"])
        for command, expected in (("play", 0.2), ("pause", 0.2), ("resume", 0.4)):
            self.assertAlmostEqual(aligned["commandToSoundSeconds"][command], expected, delta=0.021)
        relative = probe.analyze(windows, self.trace)
        self.assertNotIn("commandToSoundSeconds", relative)
        self.assertAlmostEqual(relative["resumeMinusPauseDelaySeconds"], 0.2, delta=0.021)
        self.assertTrue(probe.analyze(windows, self.trace, 1000, max_delay=0.25)["issues"])
        with self.assertRaisesRegex(ValueError, "synchronized"):
            probe.analyze(windows, self.trace, max_delay=0.25)

    def test_missing_middle_samples_and_truncated_tail_are_reported_independently(self):
        windows = self.capture(second_half=((750, 1), (0, 0.16), (750, 1.84), (1000, 0.64)))
        report = probe.analyze(windows, self.trace)
        self.assertEqual(len(report["dropouts"]), 1)
        self.assertAlmostEqual(report["dropouts"][0]["durationSeconds"], 0.16, delta=0.021)
        self.assertAlmostEqual(report["toneSeconds"]["1000"], 0.64, delta=0.021)
        self.assertTrue(any("1000 Hz coverage" in issue for issue in report["issues"]))

    def test_unrelated_tone_cannot_establish_probe_playback(self):
        with self.assertRaisesRegex(ValueError, "probe tones"):
            probe.analyze(self.capture(first_half=((420, 2),), second_half=((420, 4),)), self.trace)

    def test_pause_allows_room_noise_but_rejects_a_sustained_loud_unrelated_tone(self):
        self.assertFalse(probe.analyze(self.capture(background=150), self.trace)["issues"])
        report = probe.analyze(self.capture(background=1200), self.trace)
        self.assertTrue(any("during the pause" in issue for issue in report["issues"]))

    def test_non_probe_sound_does_not_count_as_quiet_at_either_edge(self):
        clean = self.capture()
        loud = self.capture(background=1200)
        for edge in (slice(0, 25), slice(-20, None)):
            windows = clean.copy()
            windows[edge] = loud[edge]
            report = probe.analyze(windows, self.trace)
            self.assertTrue(any("quiet" in issue for issue in report["issues"]))

    def test_uninterrupted_playback_cannot_pass_a_pause(self):
        with self.assertRaisesRegex(ValueError, "No sustained pause"):
            probe.analyze([(500, 1)] * 50 + [(750, 1)] * 200 + [(1000, 1)] * 50, self.trace)
