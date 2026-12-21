#!/usr/bin/env python3
"""Sanitize production audio policy and PCM feeding with deterministic platform inputs."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "Build"))
from native_inputs import inputs_for, load
from validation import publish_evidence


def function(source, signature):
    start = source.index(signature)
    return source[start : source.index("\n}", start) + 2]


def main():
    lock = inputs_for(load(ROOT), "apple")
    source = next(item for item in lock["sources"] if item["id"] == "mpv")
    for patch in source["patches"]:
        path = ROOT / patch["path"]
        if hashlib.sha256(path.read_bytes()).hexdigest() != patch["sha256"]:
            raise SystemExit(f"Native patch checksum drift: {path}")

    developer = Path(os.environ["DEVELOPER_DIR"]) if "DEVELOPER_DIR" in os.environ else None
    if developer is None:
        for app in Path("/Applications").glob("Xcode*.app"):
            version = plistlib.loads((app / "Contents/version.plist").read_bytes())
            if version.get("ProductBuildVersion") == lock["toolchain"]["xcode"]["build"]:
                developer = app / "Contents/Developer"
                break
    if developer is None:
        raise SystemExit("Install the pinned Xcode or set DEVELOPER_DIR")
    cache = ROOT / ".build/mpvbuild/git" / (hashlib.sha256(source["url"].encode()).hexdigest() + ".git")
    if not cache.exists():
        raise SystemExit("Run just build first to cache the locked native source")

    with tempfile.TemporaryDirectory(prefix="mpv-native-audio-") as directory:
        work = Path(directory)
        path = work / "audio/out/ao_avfoundation.m"
        path.parent.mkdir(parents=True)
        ao_path = path.with_name("ao.c")
        player_audio = work / "player/audio.c"
        player_video = work / "player/video.c"
        buffer = path.with_name("buffer.c")
        player_audio.parent.mkdir()
        for input_path in (ao_path, path, player_audio, player_video, buffer):
            git_path = input_path.relative_to(work)
            input_path.write_bytes(subprocess.check_output(["git", "--git-dir", str(cache), "show", f"{source['commit']}:{git_path}"]))
        env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
        for patch in source["patches"]:
            subprocess.run(
                [
                    "git",
                    "apply",
                    "--allow-empty",
                    "--include=audio/out/ao.c",
                    "--include=player/audio.c",
                    "--include=player/video.c",
                    "--include=audio/out/buffer.c",
                    "--include=audio/out/ao_avfoundation.m",
                    "--include=audio/out/ao_avfoundation_iec.h",
                    str(ROOT / patch["path"]),
                ],
                cwd=work,
                env=env,
                check=True,
            )
        implementation = path.read_text()
        constants = implementation[
            implementation.index("#define IEC61937_HEADER_SIZE") : implementation.index("static char avfoundation_queue_key;")
        ]
        signatures = [
            "static int64_t CMTimeGetNanoseconds(",
            "static void spdif_reload(",
            "static int64_t avp_raw_time_ns(",
            "static int64_t avp_timebase_ns(",
            "static int64_t avp_current_time_ns(",
            "static void avp_apply_volume(",
            "static bool avp_clock_advanced(",
            "static void avp_update_transport(",
            "static bool avp_stream_tail_drained(",
            "static bool avp_publish_clock(",
        ]
        (work / "policy.h").write_text(
            constants
            + function(ao_path.read_text(), "bool ao_needs_drain_before_gapless(")
            + "\n\n"
            + "\n\n".join(function(implementation, signature) for signature in signatures)
        )
        pcm_signatures = [
            "static AVAudioSessionRouteSharingPolicy audio_route_policy(",
            "static int64_t CMTimeGetNanoseconds(",
            "static CMTime CMTimeFromNanoseconds(",
            "static void pcm_schedule(",
            "static void pcm_request_media_data(",
            "static void pcm_cancel_pending_feed(",
            "static void pcm_pause_feeding(",
            "static void pcm_set_feeding(",
            "static CMTime pcm_read_clock(",
            "static int64_t pcm_remaining(",
            "static void pcm_check_renderer(",
            "static bool pcm_init_feeding(",
            "static void pcm_uninit_feeding(",
            "static int pcm_request_samples(",
            "static void feed(struct ao *ao)\n{",
            "static void pcm_start(",
            "static void pcm_stop(",
            "static void pcm_restore_paused_tail(",
            "static void pcm_set_pause(",
        ]
        (work / "pcm.h").write_text(
            constants
            + function(ao_path.read_text(), "void ao_set_pcm_waiting(")
            + "\n"
            + function(ao_path.read_text(), "bool ao_pcm_waiting(")
            + "\nstatic void feed(struct ao *ao);\n"
            + "\n\n".join(function(implementation, signature) for signature in pcm_signatures)
        )
        clock_functions = (
            (ao_path, ("bool ao_take_initial_pcm_video_sync(",)),
            (
                buffer,
                (
                    "static int64_t device_clock_delay(",
                    "static double get_delay(",
                    "double ao_get_delay(",
                    "double ao_get_delay_for_video(",
                    "bool ao_is_playing(",
                ),
            ),
            (
                player_audio,
                (
                    "double written_audio_pts(",
                    "double playing_audio_pts(",
                    "static bool retry_pcm_output(",
                    "static bool has_timed_video(",
                    "void reload_audio_output(",
                    "static bool get_sync_pts(",
                ),
            ),
            (
                player_video,
                (
                    "static void adjust_sync(",
                    "static bool has_audio_clock(",
                    "static void update_avsync_before_frame(",
                    "static void update_av_diff(",
                ),
            ),
        )
        video_sync = []
        for start in ("@interface AVObserver", "@implementation AVObserver"):
            begin = implementation.index(start)
            video_sync.append(implementation[begin : implementation.index("@end", begin) + 4])
        for source_file, signatures in clock_functions:
            code = source_file.read_text()
            video_sync.extend(function(code, signature) for signature in signatures)
        (work / "video_sync.h").write_text("\n\n".join(video_sync))
        checks_passed = 0
        for name, file, flags in (
            ("policy", "policy.m", ["-DTEST_TV=0"]),
            ("policy-tvos", "policy.m", ["-DTEST_TV=1"]),
            ("pcm-mobile", "pcm.m", ["-DTEST_MOBILE=1", "-DTEST_TV=0"]),
            ("pcm-tvos", "pcm.m", ["-DTEST_MOBILE=1", "-DTEST_TV=1"]),
            ("video-sync-tvos", "video_sync.m", ["-DTEST_TV=1"]),
            ("video-sync-other", "video_sync.m", ["-DTEST_TV=0"]),
            ("pcm-desktop", "pcm.m", ["-DTEST_MOBILE=0", "-DTEST_TV=0"]),
        ):
            executable = work / name
            subprocess.run(
                [
                    str(developer / "Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"),
                    "-isysroot",
                    str(developer / "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"),
                    "-std=c11",
                    "-O1",
                    "-g",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fsanitize=address,undefined",
                    "-fno-omit-frame-pointer",
                    "-I",
                    str(work),
                    "-framework",
                    "Foundation",
                    "-framework",
                    "AVFoundation",
                    "-framework",
                    "CoreMedia",
                    *flags,
                    str(Path(__file__).with_name(file)),
                    "-o",
                    str(executable),
                ],
                check=True,
            )
            result = subprocess.run(
                [str(executable)],
                env=dict(env, ASAN_OPTIONS="detect_leaks=0", UBSAN_OPTIONS="halt_on_error=1"),
                check=True,
                text=True,
                stdout=subprocess.PIPE,
            )
            count = json.loads(result.stdout)["checksPassed"]
            print(f"{name}: {count} checks passed with ASan/UBSan")
            checks_passed += count
        publish_evidence(
            summary={
                "tests": {"framework": "native", "count": checks_passed, "outcome": "passed", "issues": 0},
                "nativeAudio": {
                    "sanitizers": ["address", "undefined"],
                    "implementationSHA256": hashlib.sha256(implementation.encode()).hexdigest(),
                    "checks": [
                        "IEC periods and malformed data",
                        "loader range overflow",
                        "native clock bounds",
                        "tvOS HDMI scheduling and drift through drain, raw audio position and route reload during the final 100 ms",
                        "Route reload with positive and negative audio delay on timed video and audio-only timelines",
                        "startup recovery",
                        "Parked Dolby startup, route waiting transitions and the post-seek fallback deadline",
                        "Independent item/timebase progress, negative Dolby preroll, and stationary clocks",
                        "decoder stalls and source underruns",
                        "restarting a self-paused Dolby item after source refill with bounded decoder fallback",
                        "Dolby refill before, during and after the automatic pause",
                        "EOF tail eligibility",
                        "terminal drain and gapless continuation eligibility",
                        "bounded renderer recovery at one playback position",
                        "PCM recovery preserves compressed fallback until a route reload",
                        "Independent mute and volume updates across transport ticks, gain changes and player replacement",
                        "PCM route budget and timer allocation failure",
                        "AirPlay route sharing across music/movie changes and fresh sessions",
                        "PCM frozen and runaway renderer clocks",
                        "PCM sustained playback with device-clock drift",
                        "PCM partial reads, source starvation and EOF",
                        "PCM paused tail and gapless continuation during route preroll",
                        "Gapless PCM continuation without readiness callbacks before and at the drain boundary",
                        "PCM timestamp continuity through early AirPlay pause, a parked clock, and a backward reanchor",
                        "PCM starvation recovery after the renderer queue drains",
                        "PCM underrun restart preserves feed credit and queued wireless samples",
                        "PCM pause, resume, seek and timer teardown",
                        "PCM initially invalid clock and whole requests within remaining capacity",
                        "Buffered PCM resumes from a moving clock after a gap in numeric readings",
                        "Buffered PCM catches up after a finite clock freezes and starts advancing again",
                        "Exact PCM chunk consumes the pending EOF marker without another readiness callback",
                        "Source seek uses continuous renderer time across asynchronous rate changes",
                        "Buffered output anchors after a seek while the previous clock is still visible",
                        "Renderer capacity returns without a readiness callback",
                        "First wireless sample without readiness, visible waiting and idempotent drained reset",
                        "Wireless resume rejects stale forward readings at the queued write head",
                        "Slow wireless pause replays each unpresented frame, including a partial PCM buffer",
                        "Empty PCM EOF before a renderer clock exists",
                        "Always-ready callback cadence with 1 ms of new credit",
                        "80 ms desktop queue with adaptive requests and retries",
                        "Parked PCM renderer, gapless append, progress, pause and final drain",
                        "PCM clock stall and renderer failure without readiness callbacks",
                        "PCM renderer completion without readiness callbacks",
                        "PCM pause suspends the renderer stall timeout",
                    ],
                    "scope": "Production functions with simulated Apple clocks, routes, and renderer status across tvOS, iOS, and macOS branches. Does not measure audible output or Atmos.",
                },
            }
        )


if __name__ == "__main__":
    main()
