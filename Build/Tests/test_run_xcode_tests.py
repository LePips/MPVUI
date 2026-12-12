import contextlib
import fcntl
import io
import json
import os
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

from generate_device_test_project import TEAM_ENVIRONMENT
import run_xcode_tests as runner


SIMULATORS = {
    "SIM-1": {"name": "iPhone", "os": "iOS", "type": "iPhone-Type", "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-18-6"},
    "TV-SIM-1": {"name": "Apple TV", "os": "tvOS", "type": "Apple-TV-Type", "runtime": "com.apple.CoreSimulator.SimRuntime.tvOS-18-5"},
}


class XcodeTestRunnerTests(unittest.TestCase):
    def run_main(self, root, arguments, events, team=None, environment=None, operating_system="iOS", passed=1, skipped=0):
        device = arguments[arguments.index("--device") + 1]
        destination = operating_system.lower() + ("-simulator" if device in ("SIM-1", "TV-SIM-1") else "")
        output = root / ".build/device-tests" / destination
        if "--with-tls-test-root" in arguments:
            output = output / "TLSTrust"

        def assert_locked(directory):
            with (directory / "run.lock").open("a") as lock, self.assertRaises(BlockingIOError):
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

        def generate(repository, destination, selected, platform, *, airplay_output=None, tls_test_root=False):
            expected_output = output / "RouteSelection" if airplay_output else output
            self.assertEqual((repository, destination, selected, platform), (root, expected_output, team, operating_system))
            self.assertEqual(tls_test_root, "--with-tls-test-root" in arguments)
            assert_locked(destination)
            events.append("generate")
            return destination / "MPVUIRegressionTests.xcodeproj"

        def prepare(media):
            self.assertEqual(media, output / "GeneratedMedia")
            events.append("prepare")

        def run(command):
            assert_locked(Path(command[command.index("-project") + 1]).parent)
            events.append(command)
            Path(command[command.index("-resultBundlePath") + 1]).mkdir(parents=True)
            return SimpleNamespace(returncode=0)

        with (
            patch.object(runner, "ROOT", root),
            patch.object(runner, "simulators", return_value=SIMULATORS),
            patch.object(runner, "generate", side_effect=generate),
            # Ignore a team set in the developer's shell so each case controls it.
            patch.dict(os.environ, {k: v for k, v in os.environ.items() if k != TEAM_ENVIRONMENT} | (environment or {}), clear=True),
            patch.object(runner, "prepare", side_effect=prepare),
            patch.object(runner, "keep_awake", side_effect=lambda command: command),
            patch.object(runner.subprocess, "run", side_effect=run),
            patch.object(runner, "publish_evidence"),
            patch.object(
                runner,
                "result_summary",
                return_value=dict(
                    totalTestCount=passed + skipped, passedTests=passed, failedTests=0, skippedTests=skipped, result="Passed"
                ),
            ),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            return runner.main(arguments)

    def test_disabled_device_suite_cannot_report_success_without_running_a_test(self):
        arguments = ["--device", "PHONE-1", "--only-testing", "MPVUITests/MPVAirPlayAudioTests"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            self.assertEqual(self.run_main(root, arguments, [], passed=0, skipped=2), 1)
            self.assertEqual(self.run_main(root, arguments, [], passed=1, skipped=1), 0)

    def test_generates_the_project_and_prepares_media_before_simulator_or_device_tests(self):
        environment = {TEAM_ENVIRONMENT: "ENVTEAM001"}
        cases = (
            ("SIM-1", [], {}, None, True),
            ("PHONE-1", ["--team", "ABCDE12345"], environment, "ABCDE12345", False),
            ("PHONE-1", [], environment, "ENVTEAM001", False),
        )
        for device, flags, variables, team, simulator in cases:
            with self.subTest(device=device, flags=flags), tempfile.TemporaryDirectory() as directory:
                events = []
                arguments = ["--device", device, *flags]
                self.assertEqual(self.run_main(Path(directory).resolve(), arguments, events, team, variables), 0)
                self.assertEqual(events[:2], ["generate", "prepare"])
                command = events[2]
                self.assertEqual("ONLY_ACTIVE_ARCH=YES" in command, simulator)
                data = Path(command[command.index("-derivedDataPath") + 1])
                self.assertEqual(data.parent.name, "ios-simulator" if simulator else "ios")
                self.assertIn(("platform=iOS Simulator" if simulator else "platform=iOS") + f",id={device}", command)

    def test_missing_device_lists_choices_without_running_tests(self):
        with (
            patch.object(runner, "simulators", return_value={"SIM-1": {"name": "iPhone", "os": "iOS"}}),
            patch.object(runner.subprocess, "run") as run,
            patch.object(runner, "generate") as generate,
            contextlib.redirect_stdout(io.StringIO()) as stdout,
            contextlib.redirect_stderr(io.StringIO()),
        ):
            with self.assertRaises(SystemExit):
                runner.main([])
        self.assertIn("iPhone (iOS): SIM-1", stdout.getvalue())
        self.assertEqual(run.call_args.args[0], ["xcrun", "devicectl", "list", "devices"])
        generate.assert_not_called()

    def test_route_selection_runs_only_the_picker_on_a_physical_device(self):
        with tempfile.TemporaryDirectory() as directory:
            events = []
            self.assertEqual(self.run_main(Path(directory), ["--device", "PHONE-1", "--select-airplay-output", "Living Room"], events), 0)
            self.assertEqual(len(events), 2)
            command = events[1]
            self.assertEqual(command[command.index("-scheme") + 1], "AirPlayRouteTests")

    def test_tvos_destinations_are_inferred_for_simulators_and_explicit_for_devices(self):
        for device, flags, destination in (
            ("TV-SIM-1", [], "tvOS Simulator"),
            ("TV-1", ["--os", "tvOS"], "tvOS"),
        ):
            with self.subTest(device=device), tempfile.TemporaryDirectory() as directory:
                events = []
                self.assertEqual(self.run_main(Path(directory), ["--device", device, *flags], events, operating_system="tvOS"), 0)
                self.assertIn(f"platform={destination},id={device}", events[2])

    def test_tls_root_runs_xcode_on_the_disposable_simulator(self):
        for device, template in SIMULATORS.items():
            with self.subTest(device=device), tempfile.TemporaryDirectory() as directory:
                root = Path(directory).resolve()
                media = root / ".build/device-tests" / (template["os"].lower() + "-simulator") / "TLSTrust/GeneratedMedia"
                events = []

                @contextlib.contextmanager
                def temporary_simulator(simulator, root_certificate):
                    self.assertEqual(simulator, template)
                    self.assertEqual(root_certificate, media / "tls-simulator-root.cer")
                    identity.assert_called_once_with(media)
                    events.append("enter simulator")
                    yield "DISPOSABLE-1"
                    events.append("exit simulator")

                with (
                    patch.object(runner, "generate_simulator_identity") as identity,
                    patch.object(runner, "tls_test_simulator", side_effect=temporary_simulator),
                ):
                    status = self.run_main(root, ["--device", device, "--with-tls-test-root"], events, operating_system=template["os"])

                self.assertEqual(status, 0)
                self.assertEqual(events[:3], ["generate", "prepare", "enter simulator"])
                self.assertEqual(events[4:], ["exit simulator"])
                command = events[3]
                self.assertEqual(command[command.index("-destination") + 1], f"platform={template['os']} Simulator,id=DISPOSABLE-1")

    def test_tls_root_rejects_physical_devices_before_preparation(self):
        with (
            patch.object(runner, "simulators", return_value=SIMULATORS),
            patch.object(runner, "generate") as generate,
            patch.object(runner, "generate_simulator_identity") as identity,
            patch.object(runner.subprocess, "run") as run,
            contextlib.redirect_stderr(io.StringIO()) as stderr,
        ):
            with self.assertRaises(SystemExit):
                runner.main(["--device", "PHONE-1", "--with-tls-test-root"])
        self.assertIn("simulator", stderr.getvalue().lower())
        generate.assert_not_called()
        identity.assert_not_called()
        run.assert_not_called()

    def test_tls_simulator_always_deletes_the_device_it_created(self):
        template = SIMULATORS["SIM-1"]
        certificate = Path("/test-root.pem")
        for failure in ("bootstatus", "keychain", "test"):
            with self.subTest(failure=failure):
                calls = []

                def run(command, **kwargs):
                    self.assertEqual(command[:2], ["xcrun", "simctl"])
                    calls.append(command[2:])
                    if command[2] == failure:
                        raise RuntimeError("simulated failure")
                    return SimpleNamespace(stdout="DISPOSABLE-1\n", returncode=0)

                with patch.object(runner.subprocess, "run", side_effect=run), self.assertRaisesRegex(RuntimeError, "simulated failure"):
                    with runner.tls_test_simulator(template, certificate) as device:
                        self.assertEqual(device, "DISPOSABLE-1")
                        self.assertEqual(failure, "test")
                        raise RuntimeError("simulated failure")

                self.assertEqual(calls[0][0], "create")
                self.assertEqual(calls[0][-2:], [template["type"], template["runtime"]])
                self.assertIn(["bootstatus", "DISPOSABLE-1", "-b"], calls)
                if failure != "bootstatus":
                    self.assertIn(["keychain", "DISPOSABLE-1", "add-root-cert", str(certificate)], calls)
                self.assertEqual(calls[-1], ["delete", "DISPOSABLE-1"])

    def test_multiple_test_selections_reach_xcode_as_separate_arguments(self):
        with tempfile.TemporaryDirectory() as directory:
            events = []
            suites = ["MPVUITests/MPVPlayerDeinitializationTests", "MPVUITests/MPVPiPLifecycleTests"]
            arguments = ["--device", "SIM-1"] + [argument for suite in suites for argument in ("--only-testing", suite)]
            self.assertEqual(self.run_main(Path(directory), arguments, events), 0)
            self.assertEqual([value for value in events[2] if value.startswith("-only-testing:")], ["-only-testing:" + s for s in suites])

    def test_simulator_platform_comes_from_runtime_and_rejects_a_mismatched_override(self):
        devices = {
            SIMULATORS["TV-SIM-1"]["runtime"]: [{"udid": "TV-SIM-1", "name": "Apple TV", "deviceTypeIdentifier": "Apple-TV-Type"}],
            SIMULATORS["SIM-1"]["runtime"]: [{"udid": "SIM-1", "name": "iPhone", "deviceTypeIdentifier": "iPhone-Type"}],
            "com.apple.CoreSimulator.SimRuntime.watchOS-26-0": [{"udid": "WATCH-1", "name": "Watch"}],
        }
        with patch.object(runner.subprocess, "run", return_value=SimpleNamespace(stdout=json.dumps({"devices": devices}))):
            self.assertEqual(runner.simulators(), SIMULATORS)
        with (
            patch.object(runner, "simulators", return_value={"TV-1": {"name": "Custom name", "os": "tvOS"}}),
            patch.object(runner, "generate") as generate,
            contextlib.redirect_stderr(io.StringIO()),
        ):
            with self.assertRaises(SystemExit):
                runner.main(["--device", "TV-1", "--os", "iOS"])
        generate.assert_not_called()

    def test_missing_tools_stop_before_xcode_runs(self):
        with tempfile.TemporaryDirectory() as directory:
            with (
                patch.object(runner, "ROOT", Path(directory)),
                patch.object(runner, "simulators", return_value={}),
                patch.object(runner, "generate", return_value=Path(directory) / "Tests.xcodeproj"),
                patch.object(runner, "prepare", side_effect=RuntimeError("missing ffmpeg")),
                patch.object(runner.subprocess, "run") as run,
            ):
                with self.assertRaisesRegex(RuntimeError, "missing ffmpeg"):
                    runner.main(["--device", "PHONE-1"])
                run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
