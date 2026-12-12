"""Measure the 500/750/1000 Hz AirPlay probe in an externally captured WAV."""

import argparse
import array
import itertools
import json
import math
from pathlib import Path
from statistics import median
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from validation import publish_evidence

RATE = 8000
WINDOW = 160  # Non-overlapping 20 ms windows, integer cycles at each probe frequency.
STEP = WINDOW / RATE
TONES = (500, 750, 1000)
WEIGHTS = {hz: [[trig(math.tau * hz * i / RATE) for i in range(WINDOW)] for trig in (math.cos, math.sin)] for hz in TONES}
TRACE_MARKER = "AIRPLAY_ACOUSTIC_TRACE "


def classify(samples):
    """Return the dominant probe tone, if any, and the window's total energy."""
    energy = sum(value * value for value in samples)
    if energy < WINDOW * 16**2:  # Approximately -66 dBFS RMS.
        return None, energy
    powers = {
        hz: sum(sum(weight * value for weight, value in zip(weights, samples)) ** 2 for weights in quadratures)
        for hz, quadratures in WEIGHTS.items()
    }
    peak = max(powers, key=powers.get)
    tone = peak if 2 * powers[peak] / (WINDOW * energy) >= 0.4 else None
    return tone, energy


def read_wav(path):
    command = [
        "ffmpeg",
        "-v",
        "error",
        "-nostdin",
        "-f",
        "wav",
        "-i",
        str(path),
        "-map",
        "0:a:0",
        "-ac",
        "1",
        "-ar",
        str(RATE),
        "-c:a",
        "pcm_s16le",
        "-f",
        "s16le",
        "-",
    ]
    windows = []
    with subprocess.Popen(command, stdout=subprocess.PIPE) as process:
        while len(raw := process.stdout.read(WINDOW * 2)) == WINDOW * 2:
            samples = array.array("h", raw)
            if sys.byteorder != "little":
                samples.byteswap()
            windows.append(classify(samples))
        if process.wait():
            raise ValueError("ffmpeg could not decode the capture as WAV")
    return windows


def analyze(measurements, trace, capture_start=None, max_delay=None):
    times = [trace[key] for key in ("play", "pause", "resume", "ended")]
    if not all(math.isfinite(value) for value in times) or not all(a < b for a, b in itertools.pairwise(times)):
        raise ValueError("Device command timestamps must be finite and in play/pause/resume/end order")
    position = trace["positionAtPause"]
    if not 1 < position < 5:
        raise ValueError("Device pause must occur during the middle tone")
    if capture_start is not None and not math.isfinite(capture_start):
        raise ValueError("Invalid capture start time")
    if max_delay is not None and (capture_start is None or not math.isfinite(max_delay) or max_delay < 0):
        raise ValueError("A control delay budget requires a synchronized capture start and nonnegative seconds")

    windows = [tone for tone, _ in measurements]
    runs = []
    start = 0
    for tone, group in itertools.groupby(windows):
        end = start + sum(1 for _ in group)
        runs.append((tone, start, end))
        start = end
    signal = [(tone, start, end) for tone, start, end in runs if tone is not None]
    if not signal or signal[0][0] != 500 or not any(tone == 750 for tone, _, _ in signal):
        raise ValueError("Opening and middle probe tones are missing or out of order")

    # Require a 6 dB decrease relative to this recording. Medians tolerate brief room noise.
    quiet_limit = median(energy for tone, energy in measurements if tone == 750) / 4

    def quiet(first, last):
        return first >= 0 and last <= len(measurements) and median(energy for _, energy in measurements[first:last]) <= quiet_limit

    issues = []
    onset, stop = signal[0][1], signal[-1][2]
    if not quiet(onset - 5, onset) or not quiet(stop, stop + 5):
        issues.append("Capture needs quiet before onset and after the closing tone")
    if [tone for tone, _ in itertools.groupby(tone for tone, _, _ in signal)] != list(TONES):
        issues.append("Opening, middle and closing tone sequence is incomplete or out of order")

    hold = trace["resume"] - trace["pause"]
    pauses = [
        (first, last)
        for index, (tone, first, last) in enumerate(runs[1:-1], 1)
        if tone is None and (last - first) * STEP >= 0.5 and runs[index - 1][0] == runs[index + 1][0] == 750
    ]
    if not pauses:
        raise ValueError("No sustained pause between two sections of the middle probe tone")
    # Identify the intended gap by both the media position and commanded hold.
    paused, resumed = min(pauses, key=lambda pair: abs((pair[0] - onset) * STEP - position) + abs((pair[1] - pair[0]) * STEP - hold))
    if not quiet(paused, resumed):
        issues.append("Sound during the pause did not fall 6 dB below the middle tone")
    dropouts = [
        {"captureOffsetSeconds": first * STEP, "durationSeconds": (last - first) * STEP}
        for tone, first, last in runs
        if tone is None and onset < first < stop and (first, last) != (paused, resumed) and last - first >= 3
    ]
    if dropouts:
        issues.append("Unexpected gaps of 60 ms or longer in the probe tones")
    tone_seconds = {str(hz): windows.count(hz) * STEP for hz in TONES}
    for hz, expected in zip(TONES, (1, 4, 1), strict=True):
        if abs(tone_seconds[str(hz)] - expected) > 0.12:
            issues.append(f"{hz} Hz coverage differs from its authored {expected} seconds")
    offsets = dict(play=onset * STEP, pause=paused * STEP, resume=resumed * STEP, end=stop * STEP)
    duration = (resumed - paused) * STEP
    result = dict(
        windowSeconds=STEP,
        captureOffsetsSeconds=offsets,
        toneSeconds=tone_seconds,
        dropouts=dropouts,
        measuredPauseSeconds=duration,
        resumeMinusPauseDelaySeconds=duration - hold,
        issues=issues,
    )
    if capture_start is not None:
        latency = {key: offsets[key] - (trace[key] - capture_start) for key in ("play", "pause", "resume")}
        result["commandToSoundSeconds"] = latency
        if any(value < -2 * STEP for value in latency.values()):
            issues.append("A sound edge precedes its command. Verify capture alignment and recording identity")
        if max_delay is not None and max(latency.values()) > max_delay + STEP:
            issues.append("Command-to-sound latency exceeded the supplied budget")
    return result


def load_trace(path):
    data = path.read_text()
    lines = [line.split(TRACE_MARKER, 1)[1] for line in data.splitlines() if TRACE_MARKER in line]
    if len(lines) > 1:
        raise ValueError("Choose the trace for one probe run")
    return json.loads(lines[0] if lines else data)


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Capture a single probe with quiet before and after it. Without an aligned "
        "start, the result reports tone coverage, gaps and the difference between pause and resume delay.",
    )
    parser.add_argument("--capture", type=Path, required=True, help="Externally recorded WAV")
    parser.add_argument("--trace", type=Path, required=True, help="AIRPLAY_ACOUSTIC_TRACE log line or its JSON object from the same run")
    parser.add_argument(
        "--capture-start-unix", type=float, help="Independently measured Unix time of the first WAV sample on the device clock"
    )
    parser.add_argument("--max-control-delay", type=float, help="Optional play/pause/resume latency budget in seconds for aligned captures")
    args = parser.parse_args()
    try:
        report = analyze(read_wav(args.capture), load_trace(args.trace), args.capture_start_unix, args.max_control_delay)
    except (OSError, KeyError, TypeError, ValueError) as error:
        parser.exit(1, f"{error}\n")
    publish_evidence(summary={"airPlayAcoustics": report})
    print(json.dumps(report, indent=2))
    return int(bool(report["issues"]))


if __name__ == "__main__":
    raise SystemExit(main())
