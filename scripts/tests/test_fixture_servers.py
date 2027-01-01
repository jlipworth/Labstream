import concurrent.futures
import contextlib
import fcntl
import io
import json
import os
import pathlib
import plistlib
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

from _script_loader import load_script

SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
REPO = SCRIPTS.parent
sys.path.insert(0, str(SCRIPTS))
import fixture_media as media  # noqa: E402

servers = load_script("fixture_servers", SCRIPTS / "fixture-servers.py")
app_check = load_script("fixture_app_check", SCRIPTS / "fixture-app-check.py")
simulator_check = load_script("fixture_simulator_check", SCRIPTS / "fixture-simulator-check.py")

STATE = {
    "media": "/media",
    "plex": {"url": "http://127.0.0.1:18098", "token": "t", "server": "machine", "sections": {"Movies": "1"},
             "movies": {m.title: str(n) for n, m in enumerate(media.MOVIES, 1)}, "shows": {"Atlas Station": "9"}},
    "jellyfin": {"url": "http://127.0.0.1:18096", "token": "t", "user": "u", "server": "s",
                 "movies": {m.title: str(n) for n, m in enumerate(media.MOVIES, 1)}},
    "emby": {"url": "http://127.0.0.1:18097", "token": "t", "user": "u", "server": "s",
             "movies": {m.title: str(n) for n, m in enumerate(media.MOVIES, 1)}},
}


class SimulatorCheckTests(unittest.TestCase):
    def test_only_the_fixture_servers_library_choices_are_forgotten(self):
        with tempfile.TemporaryDirectory() as folder:
            preferences = pathlib.Path(folder, "app.plist")
            kept = {"libraryBrowse.jellyfin:sid#00000000000000aa:user#1:jellyfin:2.sort": "titleDescending", "quality": 4}
            preferences.write_bytes(plistlib.dumps(kept | {f"libraryBrowse.emby:{simulator_check.server_key('fixture')}:user#1:emby:2.filter": "inProgress"}))
            simulator_check.forget_library_choices(preferences, ["fixture"])
            self.assertEqual(plistlib.loads(preferences.read_bytes()), kept)

    def test_minute_long_animation_waits_are_reported_with_the_test_they_slowed(self):
        wait = "    t =   103.88s App animations complete notification not received, will attempt to continue."
        case = "Test Case '-[LabstreamMobileUITests.LabstreamMobileLiveDuoUITests testPortrait]'"
        log = "\n".join([wait, f"{case} started.", wait, "[checkpoint] home: captured", wait,
                         f"{case} passed (152.340 seconds).", wait])
        key = "LabstreamMobileLiveDuoUITests/testPortrait()"
        tests = {"testNodes": [{"nodeType": "Test Suite", "children": [
            {"nodeType": "Test Case", "nodeIdentifier": key, "result": "Passed", "durationInSeconds": 152.34}]}]}
        for name, text, report, expected in (
                ("finished", log, tests, {"duo": {key: {"count": 2, "testSeconds": 152.34}}}),
                ("stopped at the time limit", log, None, {"duo": {key: {"count": 2, "testSeconds": None}}}),
                ("no waits", f"{case} started.\n", tests, {})):
            with self.subTest(name), tempfile.TemporaryDirectory() as folder:
                results, printed = pathlib.Path(folder), io.StringIO()
                (results / "test-without-building.log").write_text(text)
                with contextlib.redirect_stderr(printed):
                    simulator_check.report_animation_timeouts("duo", results, report)
                self.assertEqual(json.loads((results / "animation-timeouts.json").read_text()), {"animationTimeouts": expected})
                self.assertEqual(printed.getvalue().count("\n"), len(expected))
                if expected:
                    self.assertIn(f"warning: duo {key} timed out 2 times", printed.getvalue())


    def test_a_run_reports_its_animation_waits_and_keeps_its_result(self):
        case, key = "Test Case '-[UITests.Duo testPortrait]'", "Duo/testPortrait()"
        log = f"{case} started.\n    t =   103.88s App animations complete notification not received, will attempt to continue.\n"
        details = {"testNodes": [{"nodeType": "Test Case", "nodeIdentifier": key, "durationInSeconds": 80}, {"nodeType": "Test Case"}]}
        broken = subprocess.CalledProcessError(1, "xcresulttool")
        for name, exit_code, counts, tests, seconds, expected in (
                ("passed", 0, (1, 0, 0), details, 80, 0), ("failed", 65, (1, 1, 0), details, 80, 1),
                ("skipped", 0, (1, 0, 1), details, 80, 1), ("nothing passed", 0, (0, 0, 0), details, 80, 1),
                ("no details", 0, (1, 0, 0), broken, None, 0), ("no nodes", 0, (1, 0, 0), {"other": 1}, None, 0),
                ("a list", 0, (1, 0, 0), [1], None, 0), ("time limit", 124, (1, 0, 0), broken, None, 1)):
            def output(*command, tests=tests, counts=counts):
                if "export" in command:
                    return ""
                if "summary" in command:
                    return json.dumps(dict(zip(("passedTests", "failedTests", "skippedTests"), counts)))
                if isinstance(tests, Exception):
                    raise tests
                return json.dumps(tests)
            with self.subTest(name), tempfile.TemporaryDirectory() as folder, \
                    mock.patch.object(simulator_check, "output", output), \
                    mock.patch.object(simulator_check.subprocess, "run"), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as printed:
                results = pathlib.Path(folder)
                (results / "test-without-building.log").write_text(log)
                self.assertEqual(simulator_check.finish("duo", results, exit_code), expected)
                self.assertEqual(json.loads((results / "animation-timeouts.json").read_text()),
                                 {"animationTimeouts": {"duo": {key: {"count": 1, "testSeconds": seconds}}}})
                self.assertIn(key, printed.getvalue())


    def test_stuck_result_commands_fail_the_run(self):
        summary = json.dumps({"passedTests": 1, "failedTests": 0, "skippedTests": 0})
        for stuck in ("export", "summary", "tests"):
            def run(command, *, timeout=None, stuck=stuck, **_):
                self.assertIsNotNone(timeout, f"{command} has no limit")
                if command[2] == stuck or command[4] == stuck:
                    raise subprocess.TimeoutExpired(command, timeout)
                return subprocess.CompletedProcess(command, 0, summary if "summary" in command else '{"testNodes": []}', "")
            with self.subTest(stuck), tempfile.TemporaryDirectory() as folder, \
                    mock.patch.object(simulator_check.subprocess, "run", run), \
                    contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                results = pathlib.Path(folder)
                (results / "test-without-building.log").write_text("")
                if stuck == "summary":
                    with self.assertRaises(subprocess.TimeoutExpired):
                        simulator_check.finish("iphone", results, 0)
                else:
                    self.assertEqual(simulator_check.finish("iphone", results, 0), 1)

    def test_a_failed_screenshot_export_fails_the_run(self):
        summary = json.dumps({"passedTests": 1, "failedTests": 0, "skippedTests": 0})
        def run(command, **_):
            if "export" in command:
                raise subprocess.CalledProcessError(1, command, stderr="disk full")
            return subprocess.CompletedProcess(command, 0, summary if "summary" in command else '{"testNodes": []}', "")
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(simulator_check.subprocess, "run", run), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as errors:
            (pathlib.Path(folder) / "test-without-building.log").write_text("")
            self.assertEqual(simulator_check.finish("iphone", pathlib.Path(folder), 0), 1)
        self.assertIn("disk full", errors.getvalue())

    def test_a_failed_shutdown_counts_only_when_the_simulator_is_off(self):
        for state, is_off in (("Shutdown", True), ("Booted", False), ("unknown", False)):
            def run(command, *, state=state, **_):
                if "shutdown" in command:
                    return subprocess.CompletedProcess(command, 149, "", "")
                if state == "unknown":
                    raise subprocess.CalledProcessError(1, command)
                devices = {"devices": {"runtime": [{"udid": "SIM-1", "name": "mine", "state": state}]}}
                return subprocess.CompletedProcess(command, 0, json.dumps(devices), "")
            with self.subTest(state), mock.patch.object(simulator_check.subprocess, "run", run), \
                    contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(simulator_check.shut_down("SIM-1"), is_off)

    def test_a_stuck_build_ends_and_gives_the_lease_back(self):
        with tempfile.TemporaryDirectory() as folder, mock.patch.dict(
                os.environ, LABSTREAM_XCODE_LEASE_PATH=str(pathlib.Path(folder) / "xcode.lease")):
            repo = pathlib.Path(folder)
            shutil.copytree(SCRIPTS, repo / "scripts", ignore=shutil.ignore_patterns("tests", "__pycache__"))
            (repo / "scripts/xcodebuild-versioned.sh").write_text("#!/bin/sh\nsleep 120\n")
            lease = repo / "xcode.lease"
            with mock.patch.object(simulator_check, "REPO", repo), mock.patch.object(simulator_check, "BUILD_LIMIT", 1), \
                    mock.patch.object(simulator_check, "default_path", return_value=lease), \
                    mock.patch.object(simulator_check, "require_fixture_servers"), \
                    mock.patch.object(simulator_check, "output", return_value="SIM-1"), \
                    mock.patch.object(sys, "argv", ["check", "iphone", "--allow-simulator"]):
                started = time.monotonic()
                with self.assertRaisesRegex(SystemExit, "Build failed or took over"):
                    simulator_check.main()
                self.assertLess(time.monotonic() - started, 60)
                with simulator_check.acquire(lease, "next", 5):
                    pass

    def test_a_stuck_shutdown_fails_a_run_that_passed(self):
        def run(command, *, timeout=None, **_):
            if "shutdown" in command:
                self.assertIsNotNone(timeout, "the shutdown has no limit")
                raise subprocess.TimeoutExpired(command, timeout)
            return subprocess.CompletedProcess(command, 0, "", "")
        environment = {f"TEST_RUNNER_LABSTREAM_FIXTURE_ARGS_{name}": "--fixture-server-id s" for name in ("PLEX", "JELLYFIN", "EMBY")}
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stderr(io.StringIO()) as errors, \
                mock.patch.object(simulator_check, "REPO", pathlib.Path(folder)), \
                mock.patch.object(simulator_check.subprocess, "run", run), \
                mock.patch.object(simulator_check, "require_fixture_servers"), \
                mock.patch.object(simulator_check, "output", return_value="SIM-1"), \
                mock.patch.object(simulator_check, "acquire", side_effect=lambda *_: contextlib.nullcontext(0)), \
                mock.patch.object(simulator_check, "active_simulators", return_value={}), \
                mock.patch.object(simulator_check, "runner_environment", return_value=environment), \
                mock.patch.object(simulator_check.ui_checkpoint_driver, "run", return_value=(0, [])), \
                mock.patch.object(simulator_check, "finish", return_value=0), \
                mock.patch.object(sys, "argv", ["check", "iphone", "--allow-simulator", "--skip-build"]):
            self.assertEqual(simulator_check.main(), 1)
        self.assertIn("may still be running", errors.getvalue())


class DockerLookupTests(unittest.TestCase):
    """Runs the real scripts, as a noninteractive SSH command does, with a PATH that lacks docker."""
    DOCKER = """#!/bin/sh
    [ "$1" = ps ] && [ -n "$FAKE_DOCKER_ERROR" ] && { echo "$FAKE_DOCKER_ERROR" >&2; exit 1; }
    exit 0
    """

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = pathlib.Path(temporary.name)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        (self.bin / "python3").symlink_to(sys.executable)
        self.environment = {"HOME": str(self.home), "PATH": str(self.bin)}

    def install_docker(self, folder):
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "docker").write_text(self.DOCKER)
        (folder / "docker").chmod(0o755)

    def check(self, script, *arguments, **environment):
        # The machine that runs this test can have docker in one of the usual folders, so keep only the home one.
        code = ("import pathlib, runpy, subprocess, sys; sys.path.insert(0, sys.argv[1]); real = pathlib.Path.is_file; home = sys.argv[2]; "
                "pathlib.Path.is_file = lambda p: real(p) and (p.name != 'docker' or str(p).startswith(home)); "
                "sys.argv = sys.argv[3:]; runpy.run_path(sys.argv[0], run_name='__main__')")
        return subprocess.run([sys.executable, "-c", code, str(SCRIPTS), str(self.home), str(SCRIPTS / script), *arguments],
                              env=self.environment | environment, capture_output=True, text=True, timeout=60)

    def test_docker_is_found_in_its_usual_folder(self):
        self.install_docker(self.home / ".docker/bin")
        # This one starts docker from another script before anything else does.
        result = self.check("fixture-servers.py", "down")
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.check("fixture-servers.py", "status")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("plex      down", result.stdout, result.stderr)
        self.assertIn("Run scripts/fixture-servers.py up first.", result.stderr)

    def test_missing_docker_is_named_instead_of_servers_that_are_down(self):
        result = self.check("fixture-servers.py", "status")
        self.assertEqual(result.returncode, 1)
        self.assertIn("docker isn't on the PATH", result.stderr)
        self.assertNotIn("up first", result.stderr)

    def test_every_fixture_check_shows_what_status_said(self):
        self.install_docker(self.bin)
        for script, arguments in (("fixture-simulator-check.py", ("iphone", "--allow-simulator")),
                                  ("fixture-app-check.py", ()), ("fixture-benchmark.py", ())):
            with self.subTest(script):
                result = self.check(script, *arguments, FAKE_DOCKER_ERROR="Cannot connect to the Docker daemon")
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("Cannot connect to the Docker daemon", result.stderr)
                self.assertNotIn("up first", result.stderr)
                result = self.check(script, *arguments)
                self.assertIn("plex      down", result.stderr)
                self.assertIn("Run scripts/fixture-servers.py up first.", result.stderr)


class MediaTests(unittest.TestCase):
    def test_catalog_titles_are_unique_and_cover_the_alphabet(self):
        titles = [media.catalog_title(index)[0] for index in range(media.CATALOG_COUNT)]
        self.assertEqual(len(set(titles)), media.CATALOG_COUNT)
        self.assertEqual(len({title[0] for title in titles}), 26)

    def test_subtitle_clocks(self):
        self.assertEqual(media._clock(3725.5), "01:02:05,500")
        self.assertIn("00:00:05,000 --> 00:00:09,000\nEnglish subtitle at 5s", media.srt(20, "English"))

    def test_pgs_segments_parse_and_alternate_shown_and_hidden(self):
        data, offset, kinds, last = media.pgs(20), 0, [], -1
        while offset < len(data):
            magic, pts, _, kind, size = struct.unpack_from(">2sIIBH", data, offset)
            self.assertEqual(magic, b"PG")
            self.assertGreaterEqual(pts, last)
            offset, last = offset + 13 + size, pts
            kinds.append(kind)
        self.assertEqual(offset, len(data))
        self.assertEqual(kinds, [0x16, 0x17, 0x14, 0x15, 0x80, 0x16, 0x17, 0x80] * 4)

    def test_plan_writes_inside_its_root_and_never_repeats_an_output(self):
        with tempfile.TemporaryDirectory() as folder:
            outputs = [str(job[-1]) for job in media._plan(pathlib.Path(folder))]
        self.assertEqual(len(outputs), len(set(outputs)))
        self.assertFalse([path for path in outputs if path.startswith("/") or ".." in path])


class RevisionTests(unittest.TestCase):
    """Edits a copy of the real scripts, because the revision reads their source."""

    def revisions(self, file: str = "", old: str = "", new: str = "") -> dict[str, str]:
        with tempfile.TemporaryDirectory() as folder:
            for name in ("fixture_media.py", "fixture-servers.py", "cache_lock.py"):
                shutil.copy(SCRIPTS / name, folder)
            if file:
                path = pathlib.Path(folder, file)
                self.assertEqual(path.read_text().count(old), 1, f"{old} must name one place in {file}")
                path.write_text(path.read_text().replace(old, new))
            code = ("import importlib.util, json, sys\n"
                    "spec = importlib.util.spec_from_file_location('servers', 'fixture-servers.py')\n"
                    "servers = sys.modules['servers'] = importlib.util.module_from_spec(spec)\n"
                    "spec.loader.exec_module(servers)\n"
                    "print(json.dumps({backend: servers.revision(backend) for backend in servers.IMAGES}))")
            return json.loads(subprocess.run([sys.executable, "-c", code], cwd=folder, check=True, capture_output=True, text=True).stdout)

    def after(self, edits: list) -> list:
        """Each edit with the revisions it leads to."""
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            return list(zip(edits, pool.map(lambda edit: self.revisions(*edit), edits)))

    def test_container_handling_and_waiting_keep_every_revision(self):
        before = self.revisions()
        self.assertEqual(before, {backend: servers.revision(backend) for backend in servers.IMAGES})
        for edit, after in self.after([("fixture_media.py", '"run", "--rm", "--name"', '"run", "--rm", "--init", "--name"'),
                                       ("fixture_media.py", "labstream-fixture-encode-", "labstream-encode-"),
                                       ("fixture_media.py", "ENCODE_CPU_SHARE = 0.5", "ENCODE_CPU_SHARE = 0.25"),
                                       ("fixture-servers.py", "SERVER_CPUS = 4", "SERVER_CPUS = 6"),
                                       ("fixture-servers.py", "timeout: float = 120", "timeout: float = 240")]):
            with self.subTest(edit):
                self.assertEqual(after, before)

    def test_a_change_to_the_media_changes_every_revision(self):
        before = self.revisions()
        for edit, after in self.after([("fixture_media.py", '"Basalt Ridge", 2021, 150', '"Basalt Ridge", 2021, 151'),
                                       ("fixture_media.py", "title, seconds = \"Basalt Ridge\", 150", "title, seconds = \"Basalt Ridge\", 151"),
                                       ("fixture_media.py", "subtitle at {start}s", "subtitle from {start}s"),
                                       ("fixture_media.py", "box_w, box_h, x, y = 480", "box_w, box_h, x, y = 484"),
                                       ("fixture_media.py", '"ultrafast", "-crf", "26"', '"ultrafast", "-crf", "27"'),
                                       ("fixture_media.py", '"-nostdin", ', '"-nostdin", "-bitexact", '),
                                       ("fixture_media.py", "Synthetic catalog entry.", "Catalog entry."),
                                       ("fixture_media.py", 'b"free", index', 'b"free", index + 1'),
                                       ("fixture_media.py", '    shutil.rmtree(root / "work")\n', '    shutil.rmtree(root / "work")\n    (root / "Empty").mkdir()\n'),
                                       ("fixture_media.py", '    shutil.rmtree(root / "work")\n', '    shutil.rmtree(root / "work")\n    os.utime(root / "Movies", (0, 0))\n'),
                                       ("fixture-servers.py", "jellyfin/jellyfin:12.4@", "jellyfin/jellyfin:12.5@")]):  # Its FFmpeg encodes.
            with self.subTest(edit):
                self.assertEqual([backend for backend in before if after[backend] == before[backend]], [])

    def test_a_change_to_the_setup_changes_the_servers_it_affects(self):
        before, both = self.revisions(), {"jellyfin", "emby"}
        cases = [({"plex"}, "fixture-servers.py", '"OnDeckWindow": 16', '"OnDeckWindow": 8'),
                 ({"plex"}, "fixture-servers.py", '"-e", "TZ=UTC"', '"-e", "TZ=CET"'),
                 ({"plex"}, "fixture_media.py", '"Movie Night"', '"Film Night"'),
                 (both, "fixture-servers.py", 'PASSWORD = "fixture", ', 'PASSWORD = "tester", '),
                 (both | {"plex"}, "fixture-servers.py", "{root}:/media:ro", "{root}:/media"),
                 (both | {"plex"}, "fixture-servers.py", ":/config/.", ":/config/data/."),
                 (both | {"plex"}, "fixture-servers.py", "if actual != expected:", "if not actual:"),
                 (both | {"plex"}, "fixture_media.py", 'RESUME_SECONDS = "Drift Harbor", 240', 'RESUME_SECONDS = "Drift Harbor", 250')]
        for (changed, *_), (edit, after) in zip(cases, self.after([case[1:] for case in cases])):
            with self.subTest(edit):
                self.assertEqual({backend for backend in before if after[backend] != before[backend]}, changed)

    def test_the_hash_describes_every_file_that_a_real_run_makes(self):
        """Fails when `ensure` or `_encode` gains a step that `recipe_hash` does not see."""
        scripts = []

        def run(command, **_):
            if command[1] == "run":
                mounts = dict(reversed(value.removesuffix(":ro").rsplit(":", 1))
                              for flag, value in zip(command, command[1:]) if flag == "-v")
                for script in pathlib.Path(mounts["/out"], "work/jobs").iterdir():
                    scripts.append(script.read_text())
                    stored = pathlib.Path(mounts["/store"], scripts[-1].split("/store/")[-1].strip())
                    stored.write_text(stored.stem)  # The key stands for the encoded film.
            return mock.Mock(stdout="4")

        with tempfile.TemporaryDirectory() as folder, mock.patch.object(media.subprocess, "run", side_effect=run):
            made = media.ensure(pathlib.Path(folder), "image")
            self.assertEqual(media.digest(made), media.recipe_hash("image"))
        # The key covers the FFmpeg command, so the script must run nothing else.
        for script in scripts:
            self.assertRegex(script, rf"^cd /out && {re.escape(' '.join(media.ENCODE))} [^\n]* /store/tmp-(\S+) && mv /store/tmp-\1 /store/\1\n$")
            self.assertEqual(script.count("&&"), 2)

    def test_up_reads_the_source_before_the_slow_work(self):
        """Otherwise an edit during an encode would label the old setup with the new revision."""
        events = []
        with mock.patch.object(servers, "revision", side_effect=lambda backend: events.append(backend) or backend), \
                mock.patch.object(servers, "running", return_value={}), \
                mock.patch.object(servers, "remove", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            servers.up()
        self.assertEqual(events, list(servers.IMAGES))

    def test_servers_built_with_the_old_hash_stay_current_until_something_changes(self):
        def status(live: dict[str, str]) -> int:
            with mock.patch.object(servers, "running", return_value=live), contextlib.redirect_stdout(io.StringIO()), \
                    mock.patch.object(servers, "load_state", return_value=STATE):
                return servers.status()

        current = {backend: servers.revision(backend) for backend in servers.IMAGES}
        table = {revision: {f"old-{backend}"} for backend, revision in current.items()}
        old = {servers.container(backend): f"old-{backend}" for backend in servers.IMAGES}
        with mock.patch.object(servers, "BUILT_BEFORE", table):
            self.assertEqual(status({servers.container(b): r for b, r in current.items()}), 0)
            self.assertEqual(status(old), 0)
            self.assertEqual(status(old | {servers.container("plex"): "old-emby"}), 1)
            self.assertEqual(status({servers.container("plex"): "old-plex"}), 1)
            with mock.patch.object(servers, "revision", side_effect=lambda backend: f"changed-{backend}"):
                self.assertEqual(status(old), 1)


class AppSeekTests(unittest.TestCase):
    def test_expanded_stats_reads_the_path_heading_only_in_stats(self):
        heading = "    AXStaticText AXValue=Copying video"
        self.assertIsNone(app_check.delivery([heading]))
        self.assertEqual(app_check.delivery([heading, "AXRadioGroup AXIdentifier=playback.stats.sections"]),
                         "Copying video")
        self.assertEqual(app_check.delivery([
            "AXUnknown AXIdentifier=playback.stats.summary AXDescription=Direct play. Playing the original file."
        ]), "Direct play")
        for title in ("Not playing yet", "Waiting for permission to transcode"):
            self.assertIsNone(app_check.delivery([
                f"AXUnknown AXIdentifier=playback.stats.summary AXDescription={title}. No playback method has been chosen."
            ]))

    @mock.patch.object(app_check.time, "sleep")
    def test_jump_waits_for_advancement_and_a_plausible_buffer(self, _sleep):
        app = mock.Mock()
        app.lines.side_effect = [
            ["AXStaticText AXValue=8:15"], ["AXStaticText AXValue=8:00"], ["AXStaticText AXValue=8:00"],
            ["AXStaticText AXValue=8:02"], ["AXStaticText AXValue=Latency, 1.5 s"],
            ["AXStaticText AXValue=Buffer ahead, 0.0 s"], ["AXStaticText AXValue=Buffer ahead, 300 s"],
            ["AXStaticText AXValue=Buffer ahead, 87.4 s"],
        ]
        result = app_check.check_seek(app, pathlib.Path("player.png"), 5, 600)
        self.assertEqual(result, "8:00 reached 482s with 87.4s buffered")
        app.ui.assert_any_call("press", "--label", "Part 5, 8:00", "--role", "AXButton")

    @mock.patch.object(app_check.time, "sleep")
    def test_reveals_controls_after_the_seek_capture_before_opening_stats(self, _sleep):
        app = mock.Mock()
        app.lines.side_effect = [
            ["AXStaticText AXValue=2:00"], ["AXStaticText AXValue=2:02"],
            ["AXStaticText AXValue=Buffer ahead, 11.5 s"],
        ]
        app_check.check_seek(app, pathlib.Path("player.png"), 2, 600)
        app.ui.assert_has_calls([
            mock.call("capture", "--output", pathlib.Path("player-part-2.png")),
            mock.call("action", "--identifier", "playback.surface", "--name", "Show playback controls"),
            mock.call("press", "--identifier", "playback.menu.stats"),
        ])

    def test_pinned_seek_target_alone_does_not_prove_playback(self):
        app = mock.Mock()
        app.lines.return_value = ["AXStaticText AXValue=8:00"]
        with mock.patch.object(app_check.time, "monotonic", side_effect=[0, 31]):
            with self.assertRaisesRegex(app_check.CheckFailed, "seek to 8:00 did not advance"):
                app_check.check_seek(app, pathlib.Path("player.png"), 5, 600)

    @mock.patch.object(app_check.time, "sleep")
    def test_stuck_zero_buffer_fails_after_a_backward_seek(self, _sleep):
        app = mock.Mock()
        app.lines.side_effect = [
            ["AXStaticText AXValue=2:00"], ["AXStaticText AXValue=2:02"],
            ["AXStaticText AXValue=Buffer ahead, 0.0 s"]
        ]
        with mock.patch.object(app_check.time, "monotonic", side_effect=[0, 1, 2, 11]):
            with self.assertRaisesRegex(app_check.CheckFailed, "unexpected buffer after seeking to 2:00"):
                app_check.check_seek(app, pathlib.Path("player.png"), 2, 600)


class LibraryChooserTests(unittest.TestCase):
    @mock.patch.object(app_check.time, "sleep")
    def test_an_ignored_press_is_repeated_until_the_chooser_closes(self, _):
        app = mock.Mock()
        app.ui.side_effect = [{"matches": 0}, {"matches": 2}, {}, {"matches": 2}, {}, {"matches": 0}]
        app_check.dismiss_library_chooser(app)
        self.assertEqual([call.args[0] for call in app.ui.call_args_list],
                         ["count", "count", "press", "count", "press", "count"])

    @mock.patch.object(app_check.time, "sleep")
    def test_no_chooser_is_fine_and_a_stuck_one_fails(self, _):
        with mock.patch.object(app_check.time, "monotonic", side_effect=[0, 1, 7]):
            app_check.dismiss_library_chooser(mock.Mock(ui=mock.Mock(return_value={"matches": 0})))
        with mock.patch.object(app_check.time, "monotonic", side_effect=[0, 1, 1, 12]), \
                self.assertRaisesRegex(app_check.CheckFailed, "did not close"):
            app_check.dismiss_library_chooser(mock.Mock(ui=mock.Mock(return_value={"matches": 1})))


class VirtualMachineTests(unittest.TestCase):
    def test_the_vm_gets_a_staged_app_private_sessions_and_the_same_options(self):
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            app, driver, runner, seen = root / "Labstream.app", root / "driver", root / "runner", root / "seen"
            app.mkdir()
            (app / "binary").write_text("app")
            driver.write_text("driver")
            runner.write_text(f"""#!/bin/sh
printf '%s\\n' "$@" > '{seen}'
cd "$3" && ls Labstream.app/binary build/driver scripts/fixture_app.py >> '{seen}' && cp -p sessions.json '{root}/sessions'
exit 7
""")
            runner.chmod(0o755)
            args = mock.Mock(backend=["emby"], film=["Fen Light"], quality=8000, check_seeks=False)
            session = ["--fixture-server-url", "http://127.0.0.1:18097", "--fixture-server-token", "secret"]
            with mock.patch.multiple(app_check, VM_RUNNER=runner, DRIVER=driver, server_arguments=lambda _: session), \
                    mock.patch.dict("os.environ", {"LABSTREAM_XCODE_LEASE_PATH": str(root / "lease")}), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(app_check.run_in_vm(args, app), 7)
            lines = seen.read_text().splitlines()
            self.assertEqual(lines[lines.index("--forward") + 1], "18097")
            self.assertEqual(lines[lines.index("--inside-vm") + 1:-3],
                             ["--quality", "8000", "--backend", "emby", "--film", "Fen Light"])
            self.assertNotIn("secret", seen.read_text())
            self.assertEqual(json.loads((root / "sessions").read_text()), {"emby": session})
            self.assertEqual(stat.S_IMODE((root / "sessions").stat().st_mode), 0o600)

    def test_a_missing_vm_command_stops_before_the_build(self):
        with mock.patch.object(app_check, "VM_RUNNER", pathlib.Path("/nonexistent")), \
                mock.patch.object(app_check, "build") as build, mock.patch.object(sys, "argv", ["check", "--vm"]), \
                self.assertRaisesRegex(SystemExit, "No test VM here"):
            app_check.main()
        build.assert_not_called()


class LockTests(unittest.TestCase):
    """Runs the real command against a temporary cache and a stand-in for Docker."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)
        self.cache = self.root / "cache"
        docker = self.root / "bin/docker"
        docker.parent.mkdir()
        # With HOLD set, it runs until the test creates the `release` file.
        docker.write_text(f"""#!/bin/sh
echo "$@" >> '{self.root}/calls'
while [ -n "$HOLD" ] && [ -d '{self.root}' ] && [ ! -e '{self.root}/release' ]; do sleep 0.05; done
""")
        docker.chmod(0o755)

    def start(self, *command: str, hold: bool = False) -> subprocess.Popen:
        # Only the stand-in and the system tools are on PATH, and the stand-in comes first.
        environment = os.environ | {"LABSTREAM_FIXTURE_CACHE": str(self.cache), "HOLD": "1" if hold else "",
                                    "PATH": f"{self.root / 'bin'}:/usr/bin:/bin"}
        errors = tempfile.TemporaryFile("w+", dir=self.root)
        process = subprocess.Popen([sys.executable, SCRIPTS / "fixture-servers.py", *command], env=environment,
                                   stdout=subprocess.DEVNULL, stderr=errors,
                                   # A test run in the background can ignore Ctrl-C, and children inherit that.
                                   preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
        process.errors = lambda: os.pread(errors.fileno(), 100_000, 0).decode()
        self.addCleanup(errors.close)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return process

    def until(self, check, what: str):
        deadline = time.monotonic() + 20
        while not (result := check()):
            self.assertLess(time.monotonic(), deadline, f"timed out: {what}")
            time.sleep(0.02)
        return result

    def calls(self) -> list[str]:
        path = self.root / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def test_a_second_run_waits_and_names_the_first(self):
        first = self.start("down", hold=True)
        self.until(self.calls, "the first run reaches Docker")
        second = self.start("down")
        self.until(lambda: "Waiting for" in second.errors() or second.poll() is not None, "the second run waits")
        self.assertIsNone(second.poll(), "the second run did not wait")
        self.assertIn(f"fixture-servers.py down (process {first.pid}", second.errors())
        self.assertEqual(len(self.calls()), 1, "the second run must not touch Docker yet")
        (self.root / "release").touch()
        self.assertEqual((first.wait(20), second.wait(20)), (0, 0))
        self.assertGreater(len(self.calls()), 1)

    def test_every_changing_command_waits_and_ctrl_c_ends_the_wait_cleanly(self):
        self.cache.mkdir()
        with (self.cache / "lock").open("w") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            for command in ("up", "reset", "rewind", "down"):
                with self.subTest(command):
                    waiting = self.start(command)
                    self.until(lambda: "Waiting for" in waiting.errors() or waiting.poll() is not None, "waiting")
                    waiting.send_signal(signal.SIGINT)
                    self.assertEqual(waiting.wait(20), 130, waiting.errors())
                    self.assertNotIn("Traceback", waiting.errors())
            # Runners read the servers while another command may hold the lock.
            for command in (["status"], ["verify"], ["launch-args", "plex"]):
                self.assertEqual(self.start(*command).wait(20), 1)
        self.assertFalse([call for call in self.calls() if not call.startswith("ps ")])

    def test_a_killed_run_frees_the_lock_while_its_docker_command_lives_on(self):
        first = self.start("down", hold=True)
        self.until(self.calls, "the first run reaches Docker")
        first.kill()
        first.wait()
        second = self.start("down")
        self.assertEqual(second.wait(20), 0)
        self.assertEqual(second.errors(), "")
        self.assertIn(f"rm -f {media.encoder(self.cache)}", self.calls(), "down also stops a leftover encode")


class KilledRunTests(unittest.TestCase):
    def test_leftovers_of_a_killed_encode_go_before_the_next_one_starts(self):
        with tempfile.TemporaryDirectory() as folder:
            cache = pathlib.Path(folder)
            (cache / "encoded").mkdir()
            (cache / "encoded/tmp-a.mp4").touch()
            (cache / "encoded/b.mp4").touch()
            partial = cache / f"media-{media.recipe_hash('image')}.partial"
            partial.mkdir()
            (partial / "old").touch()
            events = []

            def run(command, **_):
                events.append((command[1], (cache / "encoded/tmp-a.mp4").exists(), command))
                if command[1] == "run":
                    raise KeyboardInterrupt
                return mock.Mock(stdout="4")

            job = ["-i", "color=d=3", "x.mp4"]
            with mock.patch.object(media.subprocess, "run", side_effect=run), \
                    mock.patch.object(media, "_plan", return_value=[job]), self.assertRaises(KeyboardInterrupt):
                media.ensure(cache, "image")
            # The old container goes first, or it could still write. Ctrl-C does not stop a container either.
            self.assertEqual([event[:2] for event in events],
                             [("rm", True), ("info", False), ("run", False), ("rm", False)])
            name = events[0][2][-1]
            self.assertEqual(events[2][2][events[2][2].index("--name") + 1], name)
            self.assertEqual(events[3][2][-1], name)
            self.assertFalse((partial / "old").exists())
            self.assertTrue((cache / "encoded/b.mp4").exists())

    def test_an_interrupted_delete_never_leaves_part_of_a_folder_under_its_final_name(self):
        with tempfile.TemporaryDirectory() as folder:
            stale = pathlib.Path(folder) / "media-old"
            for path in (stale, stale.with_suffix(".partial")):
                path.mkdir()
                (path / "film").touch()
            with mock.patch.object(servers.shutil, "rmtree", wraps=servers.shutil.rmtree) as rmtree:
                servers.discard(stale)
                servers.discard(stale.with_suffix(".partial"))  # Listed before the first call removed it.
            self.assertNotIn(mock.call(stale), rmtree.call_args_list)
            self.assertEqual(list(pathlib.Path(folder).iterdir()), [])

    def test_an_interrupted_write_keeps_the_old_file(self):
        with tempfile.TemporaryDirectory() as folder:
            path = pathlib.Path(folder) / "state.json"
            servers.private_write(path, "old")
            with mock.patch.object(servers.os, "replace", side_effect=KeyboardInterrupt), \
                    self.assertRaises(KeyboardInterrupt):
                servers.private_write(path, "new")
            self.assertEqual(path.read_text(), "old")
            servers.private_write(path, "new")
            self.assertEqual([p.name for p in pathlib.Path(folder).iterdir()], ["state.json"])
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)


class ServerTests(unittest.TestCase):
    def test_images_are_pinned_by_digest(self):
        for image in servers.IMAGES.values():
            self.assertRegex(image, r"@sha256:[0-9a-f]{64}$")

    def test_plex_can_prepare_the_whole_seek_fixture_before_throttling(self):
        with mock.patch.object(servers, "call") as call:
            servers.configure_plex()
        call.assert_called_once()
        self.assertEqual(call.call_args.args, ("plex", "/:/prefs", "PUT"))
        film = next(movie for movie in media.MOVIES if movie.title == "Amber Coast")
        self.assertEqual(call.call_args.kwargs["query"]["TranscoderThrottleBuffer"], film.seconds)

    def test_servers_publish_on_loopback_only(self):
        with mock.patch.object(servers, "docker", return_value="2") as docker:
            for backend in servers.IMAGES:
                servers.create(backend, pathlib.Path("/media"))
        created = [call.args for call in docker.call_args_list if call.args[0] == "create"]
        self.assertEqual(len(created), len(servers.IMAGES))
        for arguments in created:
            self.assertTrue(arguments[arguments.index("-p") + 1].startswith("127.0.0.1:"))
            self.assertEqual(arguments[arguments.index("--cpus") + 1], "2", "never more CPUs than Docker has")

    def test_manifest_covers_every_backend_and_the_generated_library(self):
        manifest = json.loads(servers.MANIFEST.read_text())
        self.assertEqual(set(manifest), set(servers.IMAGES))
        for backend, library in manifest.items():
            self.assertEqual([film["title"] for film in library["films"]], [movie.title for movie in media.MOVIES], backend)
            self.assertEqual([film["added"] for film in library["films"]],
                             [f"{media.added(movie.title):%Y-%m-%d}" for movie in media.MOVIES],
                             f"{backend} must not date films by when they were encoded")
            self.assertEqual((len(library["episodes"]), len(library["songs"]), library["catalog"]["count"]),
                             (media.episode_count(), media.track_count(), media.CATALOG_COUNT), backend)

    def test_rewind_starts_with_two_films_and_one_part_watched_show(self):
        episodes = {f"1x{number}": f"e{number}" for number in range(1, 5)}
        for backend in servers.IMAGES:
            ids = STATE[backend]["movies"]
            watched, started = servers.progress(STATE[backend] | {"episodes": episodes})
            self.assertEqual(watched, [ids[media.WATCHED], "e1", "e2"])
            self.assertEqual(started, [ids[media.IN_PROGRESS], "e3"])

    def test_verify_fails_and_shows_the_difference(self):
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(servers, "MANIFEST", pathlib.Path(folder) / "m.json"), \
                mock.patch.object(servers, "library_manifest", side_effect=lambda backend, _: {"films": library[backend]}), \
                contextlib.redirect_stdout(io.StringIO()) as printed:
            library = {backend: 6 for backend in servers.IMAGES}
            self.assertEqual(servers.verify(STATE, update=True), 0)
            self.assertEqual(servers.verify(STATE), 0)
            library["plex"] = 5
            self.assertEqual(servers.verify(STATE), 1)
        self.assertIn('+  "films": 5', printed.getvalue())

    def test_env_files_only_set_variables_the_probes_read(self):
        tests = REPO / "PMSKit/Tests/PMSKitTests"
        known = set(re.findall(r'"((?:PLEX|EMBY|JELLYFIN)_[A-Z0-9_]+)"',
                               "".join(path.read_text() for path in tests.glob("*.swift"))))
        for backend, values in servers.env_files(STATE).items():
            self.assertFalse(set(values) - known, backend)

    def test_launch_arguments_match_the_app(self):
        source = (REPO / "Labstream/Shared/Debug/DebugFixtureServerSession.swift").read_text()
        with mock.patch.object(servers, "load_state", return_value=STATE):
            for backend in servers.IMAGES:
                flags = [a for a in servers.launch_args(backend) if a.startswith("--")]
                self.assertFalse([flag for flag in flags if f'"{flag}"' not in source])
                self.assertEqual("--fixture-server-user" in flags, backend != "plex")

    def test_private_files_are_owner_only(self):
        with tempfile.TemporaryDirectory() as folder:
            path = pathlib.Path(folder) / "nested/token.env"
            servers.private_write(path, "A=1\n")
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_timeouts_report_progress(self):
        with self.assertRaisesRegex(RuntimeError, "have .*1.*want .*2"):
            servers.wait_for("scan", lambda: servers.expect({"n": 1}, {"n": 2}), timeout=0.02, interval=0.01)

    def test_a_slow_scan_that_keeps_moving_does_not_time_out(self):
        found = iter(range(1, 9))
        self.assertEqual(servers.wait_for("scan", lambda: servers.expect({"n": next(found)}, {"n": 8}),
                                          timeout=0.3, interval=0.06), {"n": 8})


if __name__ == "__main__":
    unittest.main()
