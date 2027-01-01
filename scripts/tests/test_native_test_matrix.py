import contextlib
import importlib.util
import io
import json
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "native-test-matrix.py"
MANIFEST = ROOT / "scripts" / "native-test-matrix.json"

spec = importlib.util.spec_from_file_location("native_test_matrix", SCRIPT)
assert spec and spec.loader
matrix = importlib.util.module_from_spec(spec)
spec.loader.exec_module(matrix)


class NativeTestMatrixTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.manifest = matrix.load_manifest(MANIFEST)

    def test_git_discovery_includes_deleted_and_both_renamed_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            def git(*args):
                return subprocess.check_output(["git", *args], cwd=repo, text=True).strip()
            git("init", "-q")
            git("config", "user.email", "test@example.invalid")
            git("config", "user.name", "Test")
            old = "Labstream/Platforms/Mobile/Old.swift"
            deleted = "Labstream/Shared/Delete\nMe.swift"
            new = "Labstream/Platforms/macOS/New.swift"
            for name in (old, deleted):
                path = repo / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("fixture")
            git("add", ".")
            git("commit", "-qm", "baseline")
            base = git("rev-parse", "HEAD")
            (repo / new).parent.mkdir(parents=True)
            (repo / old).rename(repo / new)
            (repo / deleted).unlink()
            expected = sorted([old, new, deleted])
            moved_lanes = matrix.affected_lanes(self.manifest, [old, new])
            self.assertIn("mobile-build", moved_lanes)
            self.assertIn("macos-build", moved_lanes)
            deleted_lanes = matrix.affected_lanes(self.manifest, [deleted])
            for lane in ("mobile-build", "macos-build", "tvos-build", "visionos-build"):
                self.assertIn(lane, deleted_lanes)
            self.assertEqual(matrix.changed_paths(repo, base, "HEAD", True), expected)
            git("add", "-A")
            git("commit", "-qm", "move and delete")
            self.assertEqual(matrix.changed_paths(repo, base, "HEAD", False), expected)

    def run_script(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *arguments],
            cwd=ROOT,
            text=True,
            capture_output=True,
        )

    def test_manifest_is_valid_and_full_tier_keeps_vision_gap_visible(self) -> None:
        lanes = self.manifest["tiers"]["full"]
        self.assertIn("visionos-hosted", lanes)
        self.assertIn("mobile-ui-smoke", lanes)
        self.assertEqual(self.manifest["lanes"]["visionos-hosted"]["status"], "planned")

    def test_platform_root_is_exclusive_after_source_split(self) -> None:
        lanes = matrix.affected_lanes(
            self.manifest, ["Labstream/Platforms/tvOS/Player/TVChrome.swift"]
        )
        self.assertEqual(lanes, ["tvos-build", "tvos-hosted", "tvos-ui-smoke"])

    def test_current_shared_app_root_selects_every_platform(self) -> None:
        lanes = matrix.affected_lanes(
            self.manifest, ["Labstream/Shared/Player/PlaybackController.swift"]
        )
        for expected in (
            "visionos-build",
            "visionos-hosted",
            "mobile-build",
            "mobile-hosted",
            "mobile-ui-smoke",
            "tvos-build",
            "tvos-hosted",
            "tvos-ui-smoke",
            "macos-build",
            "macos-hosted",
        ):
            self.assertIn(expected, lanes)

    def test_mobile_ui_test_root_selects_semantic_smoke_lane(self) -> None:
        lanes = matrix.affected_lanes(
            self.manifest,
            ["LabstreamMobileUITests/LabstreamMobileFixtureUITests.swift"],
        )
        self.assertEqual(lanes, ["mobile-build", "mobile-ui-smoke", "duo-ui-smoke"])

    def test_mobile_platform_root_selects_duo_lane_but_not_other_platforms(self) -> None:
        lanes = matrix.affected_lanes(
            self.manifest, ["Labstream/Platforms/Mobile/UI/MobileRootShell.swift"]
        )
        self.assertEqual(
            lanes, ["mobile-build", "mobile-hosted", "mobile-ui-smoke", "duo-ui-smoke"]
        )

    def test_shared_app_root_selects_duo_lane(self) -> None:
        lanes = matrix.affected_lanes(self.manifest, ["Labstream/Shared/UI/DetailView.swift"])
        self.assertIn("duo-ui-smoke", lanes)

    def test_duo_lane_targets_the_duo_simulator_placeholder(self) -> None:
        lane = self.manifest["lanes"]["duo-ui-full"]
        self.assertEqual(lane["simulator"], "duo")
        self.assertIn("platform=iOS Simulator,id={duo_sim_id}", lane["command"])
        blocked = matrix.render_lane(
            "duo-ui-full", lane, output_dir=Path("/tmp/out"),
            simulator_ids={"iphone": "IPHONE", "tvos": "TV"},
        )
        self.assertFalse(blocked["executable"])
        self.assertIn("--duo-sim-id", blocked["reason"])
        ready = matrix.render_lane(
            "duo-ui-full", lane, output_dir=Path("/tmp/out"),
            simulator_ids={"duo": "DUO-1"},
        )
        self.assertTrue(ready["executable"])
        self.assertIn("platform=iOS Simulator,id=DUO-1", ready["command"])

    def test_mobile_simulators_each_require_their_own_record(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            for platform in ("iphone", "iphone69", "ipad", "duo"):
                with self.subTest(platform=platform):
                    (repo / f".simid-{platform}").write_text(f"{platform}-SIM\n")
                    with self.assertRaisesRegex(matrix.MatrixError, "not this worktree") as error:
                        matrix.require_worktree_simulator(platform, "OTHER-SIM", repo)
                    self.assertIn(f".simid-{platform} simulator", str(error.exception))

    def test_new_mobile_lanes_check_the_exact_simulator_before_running(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            for platform in ("iphone69", "ipad"):
                with (
                    self.subTest(platform=platform),
                    mock.patch.object(matrix, "require_worktree_simulator") as check,
                    mock.patch.object(matrix.subprocess, "run") as run,
                ):
                    run.return_value.returncode = 0
                    result = matrix.main([
                        "full", "--run", "--lane", f"{platform}-ui-full", "--allow-simulator",
                        "--iphone-sim-id", "OTHER", f"--{platform}-sim-id", "OWNED",
                        "--output-dir", directory,
                    ])
                    self.assertEqual(result, 0)
                    check.assert_called_once_with(platform, "OWNED", must_be_booted=True)
                    self.assertIn("platform=iOS Simulator,id=OWNED", run.call_args.args[0])

    def test_full_ui_lanes_only_run_their_platform_fixture_classes(self) -> None:
        mobile = {
            "LabstreamMobileUITests/LabstreamMobileFixtureUITests",
            "LabstreamMobileUITests/LabstreamMobileStatsUITests",
        }
        suites = {
            "iphone": mobile,
            "iphone69": mobile,
            "ipad": mobile,
            "duo": mobile,
            "visionos": {"LabstreamVisionUITests/LabstreamVisionFixtureUITests"},
            "tvos": {
                "LabstreamTVUITests/LabstreamTVLaunchTests",
                "LabstreamTVUITests/LabstreamTVPlayerTests",
                "LabstreamTVUITests/LabstreamTVStatsTests",
            },
        }
        # A new fixture class can otherwise be missing from every explicit selector.
        # Live suites are separate opt-ins, including when no server is configured.
        declared = {
            f"{target.name}/{name}"
            for target in ROOT.glob("Labstream*UITests") if target.is_dir()
            for path in target.rglob("*.swift")
            for name in re.findall(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", path.read_text())
            if "Live" not in name
        }
        self.assertEqual(set().union(*suites.values()), declared)
        flags = [f"--{platform}-sim-id={platform}-SIM" for platform in suites]
        result = self.run_script("full", "--format", "json", *flags)
        self.assertEqual(result.returncode, 0, result.stderr)
        lanes = {lane["name"]: lane for lane in json.loads(result.stdout)["lanes"]}
        for platform, expected in suites.items():
            with self.subTest(platform=platform):
                name = f"{platform}-ui-full"
                lane = lanes[name]
                self.assertEqual(lane["simulator"], platform)
                self.assertTrue(lane["executable"])
                command = lane["command"]
                destination = command[command.index("-destination") + 1]
                self.assertTrue(destination.endswith(f",id={platform}-SIM"), destination)
                self.assertTrue(command[command.index("-derivedDataPath") + 1].endswith(f"/{name}"))
                selected = {arg.removeprefix("-only-testing:") for arg in command
                            if arg.startswith("-only-testing:")}
                self.assertEqual(selected, expected)
                self.assertNotIn(name, self.manifest["tiers"]["smoke"])
                for rule in self.manifest["affected_rules"]:
                    self.assertNotIn(name, rule["lanes"])

    def test_unsigned_mac_host_uses_development_entitlements(self) -> None:
        command = self.manifest["lanes"]["macos-hosted"]["command"]
        self.assertIn("CODE_SIGN_ENTITLEMENTS=Config/LabstreamMacDevelopment.entitlements", command)

    def test_mac_hosted_run_checks_and_removes_its_download_folder(self) -> None:
        self.assertTrue(self.manifest["lanes"]["macos-hosted"]["private_download_root"])
        fixture = (ROOT / "LabstreamTests/DownloadTestFiles.swift").read_text()
        self.assertIn(f'"{matrix.DOWNLOAD_ROOT_ENV.removeprefix("TEST_RUNNER_")}"', fixture)
        self.assertIn(f'"{matrix.DOWNLOAD_ROOT_MARKER}"', fixture)
        used = f'cd "${matrix.DOWNLOAD_ROOT_ENV}"; touch {matrix.DOWNLOAD_ROOT_MARKER}; '
        cases = {
            "clean": (used, 0, ""),
            "leftover": (used + "mkdir -p download-test-1/p6-1", 1, "download-test-1: p6-1"),
            "folder not used": ("true", 1, "did not use"),
            "failed run keeps its exit code": (used + "mkdir download-test-1; exit 65", 65,
                                               "download-test-1: empty"),
            "failed before any test": ("exit 70", 70, ""),
        }
        for name, (script, expected, message) in cases.items():
            with self.subTest(case=name), tempfile.TemporaryDirectory() as directory:
                parent = Path(directory) / "macos-hosted"
                errors = io.StringIO()
                with contextlib.redirect_stderr(errors):
                    code = matrix.run_with_download_root(["sh", "-c", script], parent)
                self.assertEqual(code, expected)
                self.assertIn(message, errors.getvalue())
                if not message:
                    self.assertEqual(errors.getvalue(), "")
                self.assertEqual(list(parent.iterdir()), [])

    def test_only_the_mac_hosted_lane_runs_with_a_download_folder(self) -> None:
        with tempfile.TemporaryDirectory() as directory, \
                mock.patch.object(matrix, "run_with_download_root", return_value=7) as private, \
                mock.patch.object(matrix, "run_command", return_value=8) as plain:
            run = ["full", "--output-dir", directory, "--run", "--lane"]
            self.assertEqual(matrix.main([*run, "macos-hosted"]), 7)
            plain.assert_not_called()
            self.assertEqual(private.call_args.args[1], Path(directory).resolve() / "macos-hosted")
            private.reset_mock()
            self.assertEqual(matrix.main([*run, "macos-build"]), 8)
            private.assert_not_called()

    def test_full_ui_lanes_are_serial(self) -> None:
        for name, lane in self.manifest["lanes"].items():
            if lane["kind"] != "ui-full-manual":
                continue
            with self.subTest(lane=name):
                command = lane["command"]
                self.assertEqual(command[command.index("-parallel-testing-enabled") + 1], "NO")

    def test_simulator_test_lanes_skip_diagnostic_collection(self) -> None:
        # Collection can hold the shared Xcode lease for 10 minutes after the last test.
        checked = set()
        for name, lane in self.manifest["lanes"].items():
            command = lane.get("command", [])
            if "simulator" not in lane or "scripts/xcodebuild-versioned.sh" not in command:
                continue
            checked.add(name)
            with self.subTest(lane=name):
                self.assertIn("-collect-test-diagnostics", command)
                self.assertEqual(command[command.index("-collect-test-diagnostics") + 1], "never")
        self.assertLessEqual({"mobile-hosted", "tvos-hosted"}, checked)

    def test_ui_smoke_lanes_name_real_tests_on_the_fixture_servers(self) -> None:
        sources = "\n".join(path.read_text() for path in ROOT.glob("Labstream*UITests/*.swift"))
        for name, lane in self.manifest["lanes"].items():
            if lane["kind"] != "ui-smoke":
                continue
            with self.subTest(lane=name):
                script, platform, allow, *tests = lane["command"]
                self.assertEqual([script, platform, allow],
                                 ["scripts/fixture-simulator-check.py", lane["simulator"], "--allow-simulator"])
                self.assertEqual(set(tests[::2]), {"--only"})
                for test in tests[1::2]:
                    *owner, method = test.split("/")
                    self.assertRegex(sources, rf"func {method}\(\)")
                    for name_of_class in owner:
                        self.assertRegex(sources, rf"class {name_of_class}\b")

    def test_download_capability_excludes_tvos_lanes(self) -> None:
        lanes = matrix.affected_lanes(
            self.manifest,
            ["Labstream/Capabilities/Downloads/Core/DownloadManager.swift"],
        )
        self.assertIn("visionos-build", lanes)
        self.assertIn("mobile-build", lanes)
        self.assertIn("macos-build", lanes)
        self.assertNotIn("tvos-build", lanes)
        self.assertNotIn("tvos-hosted", lanes)

    def test_live_probes_are_not_part_of_pmskit_correctness_command(self) -> None:
        command = self.manifest["lanes"]["pmskit-correctness"]["command"]
        self.assertIn("--skip", command)
        self.assertIn("Live.*ProbeTests", command)

    def test_tv_event_swizzle_is_explicit_opt_in(self) -> None:
        source = (
            ROOT / "Labstream" / "Platforms" / "tvOS" / "Debug" / "TVInputEvidence.swift"
        ).read_text()
        player_tests = (
            ROOT / "LabstreamTVUITests" / "LabstreamTVPlayerTests.swift"
        ).read_text()
        self.assertIn('arguments.contains("--tv-input-evidence")', source)
        self.assertNotIn('arguments.contains("--no-tv-input-evidence")', source)
        self.assertIn('"--tv-input-evidence"', player_tests)

    def test_tv_ui_lane_uses_the_ui_only_test_plan(self) -> None:
        command = self.manifest["lanes"]["tvos-ui-full"]["command"]
        self.assertIn("-testPlan", command)
        self.assertIn("LabstreamTVUITests", command)

    def test_affected_json_reports_simulator_lane_as_blocked_without_id(self) -> None:
        result = self.run_script(
            "affected",
            "--changed-file",
            "Labstream/Platforms/iOS/MobileRoot.swift",
            "--format",
            "json",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout)
        hosted = next(lane for lane in payload["lanes"] if lane["name"] == "mobile-hosted")
        self.assertFalse(hosted["executable"])
        self.assertIn("simulator lease", hosted["reason"])

    def test_run_requires_one_explicit_lane(self) -> None:
        result = self.run_script("smoke", "--run")
        self.assertEqual(result.returncode, 2)
        self.assertIn("--run requires exactly one --lane", result.stderr)

    def test_simulator_lane_requires_explicit_lease_confirmation(self) -> None:
        result = self.run_script(
            "affected",
            "--changed-file",
            "LabstreamTVUITests/LabstreamTVLaunchTests.swift",
            "--tvos-sim-id",
            "00000000-0000-0000-0000-000000000000",
            "--run",
            "--lane",
            "tvos-ui-smoke",
        )
        self.assertEqual(result.returncode, 2)
        self.assertIn("requires --allow-simulator", result.stderr)

    def test_simulator_execution_rejects_id_not_owned_by_this_worktree(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            (repo / ".simid-tvos").write_text("OWNED-SIM\n")
            with self.assertRaisesRegex(matrix.MatrixError, "not this worktree"):
                matrix.require_worktree_simulator("tvos", "OTHER-SIM", repo)

    def test_simulator_execution_requires_worktree_sim_record(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(
                matrix.MatrixError, "worktree-sim.sh --platform tvos setup"
            ):
                matrix.require_worktree_simulator("tvos", "SIM-1", Path(directory))

    def test_simulator_execution_requires_the_owned_id_to_be_booted(self) -> None:
        inventory = {"devices": {"runtime": [{"udid": "SIM-1", "state": "Shutdown"}]}}
        completed = subprocess.CompletedProcess([], 0, json.dumps(inventory), "")
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            (repo / ".simid-iphone").write_text("SIM-1\n")
            with mock.patch.object(matrix.subprocess, "run", return_value=completed):
                with self.assertRaisesRegex(matrix.MatrixError, "is not Booted"):
                    matrix.require_worktree_simulator("iphone", "SIM-1", repo)

    def test_simulator_execution_rejects_an_additional_booted_simulator(self) -> None:
        inventory = {
            "devices": {
                "runtime": [
                    {"udid": "SIM-1", "state": "Booted"},
                    {"udid": "SIM-2", "state": "Booted"},
                ]
            }
        }
        completed = subprocess.CompletedProcess([], 0, json.dumps(inventory), "")
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            (repo / ".simid-tvos").write_text("SIM-1\n")
            with mock.patch.object(matrix.subprocess, "run", return_value=completed):
                with self.assertRaisesRegex(matrix.MatrixError, "one-simulator invariant"):
                    matrix.require_worktree_simulator("tvos", "SIM-1", repo)

    def test_owned_sole_booted_simulator_passes_read_only_inventory_check(self) -> None:
        inventory = {"devices": {"runtime": [{"udid": "SIM-1", "state": "Booted"}]}}
        completed = subprocess.CompletedProcess([], 0, json.dumps(inventory), "")
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            (repo / ".simid-tvos").write_text("SIM-1\n")
            with mock.patch.object(matrix.subprocess, "run", return_value=completed) as run:
                matrix.require_worktree_simulator("tvos", "SIM-1", repo)
        run.assert_called_once_with(
            ["xcrun", "simctl", "list", "devices", "--json"], text=True, capture_output=True,
            timeout=matrix.QUERY_LIMIT,
        )

    def run_lane(self, lane: str, platform: str, devices: dict[str, str]) -> tuple[int, str, list]:
        """Run a simulator lane on SIM-1 with these simulator states. Returns (exit code, errors, lane commands)."""
        inventory = {"devices": {"runtime": [{"udid": udid, "state": state} for udid, state in devices.items()]}}
        commands = []

        def run(command, **_):
            if command[:2] == ["xcrun", "simctl"]:
                return subprocess.CompletedProcess(command, 0, json.dumps(inventory), "")
            commands.append(command)
            return subprocess.CompletedProcess(command, 0)

        def check(name, udid, **options):
            return original(name, udid, repo, **options)

        original = matrix.require_worktree_simulator
        # The full tier lacks one smoke lane. A change to PMSKit selects all of them.
        tier = ["affected", "--changed-file", "PMSKit/Package.swift"] if lane.endswith("-ui-smoke") else ["full"]
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stderr(io.StringIO()) as errors:
            repo = Path(directory)
            (repo / matrix.SIMULATOR_ID_FILES[platform]).write_text("SIM-1\n")
            with mock.patch.object(matrix.subprocess, "run", run), \
                    mock.patch.object(matrix, "require_worktree_simulator", check):
                code = matrix.main([*tier, "--run", "--lane", lane, f"--{platform}-sim-id", "SIM-1",
                                    "--allow-simulator", "--output-dir", directory])
        return code, errors.getvalue(), commands

    def test_ui_smoke_lanes_start_with_their_simulator_off_and_no_other_one_on(self) -> None:
        for platform, lane in (("iphone", "mobile-ui-smoke"), ("duo", "duo-ui-smoke"),
                               ("tvos", "tvos-ui-smoke"), ("visionos", "visionos-ui-smoke")):
            for state in ("Shutdown", "Booted"):  # The script turns off one that was left on.
                with self.subTest(lane=lane, state=state):
                    code, errors, [command] = self.run_lane(lane, platform, {"SIM-1": state, "SIM-2": "Shutdown"})
                    self.assertEqual(code, 0, errors)
                    self.assertEqual(command[0], "scripts/fixture-simulator-check.py")
            with self.subTest(lane=lane, state="another one is on"):
                code, errors, commands = self.run_lane(lane, platform, {"SIM-1": "Shutdown", "SIM-2": "Booted"})
                self.assertEqual((code, commands), (2, []))
                self.assertIn("one-simulator invariant", errors)
            with self.subTest(lane=lane, state="missing"):
                code, errors, commands = self.run_lane(lane, platform, {"SIM-2": "Shutdown"})
                self.assertEqual((code, commands), (2, []))
                self.assertIn("not installed", errors)

    def test_lanes_that_boot_nothing_still_need_a_booted_simulator(self) -> None:
        code, errors, commands = self.run_lane("iphone-ui-full", "iphone", {"SIM-1": "Shutdown"})
        self.assertEqual((code, commands), (2, []))
        self.assertIn("is not Booted", errors)

    def test_stuck_simulator_and_result_commands_end_in_a_failure(self) -> None:
        def stuck(command, *, timeout=None, **_):
            self.assertIsNotNone(timeout, f"{command} has no limit")
            raise subprocess.TimeoutExpired(command, timeout)

        with tempfile.TemporaryDirectory() as directory, mock.patch.object(matrix.subprocess, "run", stuck), \
                contextlib.redirect_stderr(io.StringIO()) as errors:
            (Path(directory) / ".simid-tvos").write_text("SIM-1\n")
            with self.assertRaisesRegex(matrix.MatrixError, "did not list the simulators"):
                matrix.require_worktree_simulator("tvos", "SIM-1", Path(directory))
            self.assertEqual(matrix.check_suites_ran(Path(directory) / "suites.xcresult", ["Suite"]), 1)
        self.assertIn("cannot read the test results within", errors.getvalue())

    def test_invalid_manifest_fails_before_planning(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "bad.json"
            data = json.loads(MANIFEST.read_text())
            data["tiers"]["smoke"].append("not-a-lane")
            path.write_text(json.dumps(data))
            result = self.run_script("smoke", "--manifest", str(path))
        self.assertEqual(result.returncode, 2)
        self.assertIn("unknown lanes", result.stderr)


if __name__ == "__main__":
    unittest.main()
