import contextlib
import fcntl
import io
import json
import os
import pathlib
import plistlib
import re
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
        for name, exit_code, failed, tests, seconds, expected in (
                ("passed", 0, 0, details, 80, 0), ("failed", 65, 1, details, 80, 1),
                ("no details", 0, 0, broken, None, 0), ("time limit", 124, 0, broken, None, 1)):
            def output(*command, tests=tests, failed=failed):
                if "summary" in command:
                    return json.dumps({"passedTests": 1, "failedTests": failed, "skippedTests": 0})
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
            partial = cache / f"media-{media.recipe_hash()}.partial"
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
