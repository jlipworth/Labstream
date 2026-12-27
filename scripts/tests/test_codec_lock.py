"""Two codec commands at once (#723). Runs the real scripts with a temporary cache and a stand-in for Docker."""
import fcntl
import hashlib
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import codec_media as media  # noqa: E402

CLIP = next(clip for clip in media.CLIPS if clip.id == "h264")

# Logs each call. A call whose log line starts with $HOLD runs until the test creates the `release` file
# or a container is removed.
DOCKER = """#!{python} -IS
import glob, json, os, sys, time
root, arguments = {root!r}, sys.argv[1:]
mounts = dict(reversed(a.rsplit(":", 1)) for a in (a.removesuffix(":ro") for a in arguments) if a.startswith("/") and ":/" in a)
kind = "probe" if "/out" in mounts else "encode" if "/work" in mounts else " ".join(arguments)
if kind == "probe":
    final = [f for f in glob.glob(mounts["/clips"] + "/*") if not f.endswith(".new")]
    kind += " with final names " + str(final) if final else ""
with open(root + "/calls", "a") as log:
    log.write(kind + "\\n")
hold = os.environ.get("HOLD")
held = hold and kind.startswith(hold)
if held and os.path.exists(root + "/removed"):
    os.unlink(root + "/removed")
while held and os.path.isdir(root) and not os.path.exists(root + "/release"):
    if os.path.exists(root + "/removed"):
        sys.exit(137)
    time.sleep(0.02)
if arguments[:2] == ["rm", "-f"] and "-v" not in arguments:
    open(root + "/removed", "w").close()
if arguments[0] == "info":
    print("4 x86_64" if "Architecture" in arguments[-1] else 4)
elif arguments[:2] == ["ps", "-aq"] and os.environ.get("LEFTOVER"):
    print("leftover")
elif kind == "encode":
    for script in glob.glob(mounts["/work"] + "/*/run.sh"):
        open(os.path.dirname(script) + "/out.mp4", "w").write("clip")
elif kind.startswith("probe"):
    for name in arguments[arguments.index("probe") + 1:]:
        assert os.path.exists(mounts["/clips"] + "/" + name), name
        profile = os.environ.get("PROFILE", "High")
        for suffix, value in ((".json", {{"streams": [{{"codec_type": "video", "codec_name": "h264", "profile": profile}}]}}),
                              (".packets", {{"packets": [{{"codec_type": "video", "pts_time": "0", "duration_time": "30"}}]}})):
            json.dump(value, open(mounts["/out"] + "/" + name + suffix, "w"))
        open(mounts["/out"] + "/" + name + ".err", "w").close()
"""

# The real main(), without the parts that need a Mac or real servers. They only write to the log.
CHECK = """
import functools, os, pathlib, sys, time
scripts, root = sys.argv[1:3]
sys.path[:0] = [scripts, scripts + "/tests"]
from _script_loader import load_script
check = load_script("codec_check", pathlib.Path(scripts, "codec-check.py"))
root = pathlib.Path(root)
def log(text, result=None):
    with (root / "calls").open("a") as file:
        file.write(text + "\\n")
    return result
def play(*_):
    log("play")
    while os.environ.get("HOLD") == "play" and root.is_dir() and not (root / "release").exists():
        time.sleep(0.02)
    log("played")
    return {"delivery": "Direct play", "stream": "original file"}
check.OUTPUT, check.EXPECTED = root / "output", root / "expected.json"
check.OUTPUT.mkdir(exist_ok=True)
check.screen_locked = lambda: False
check.build = lambda *_, **__: log("build app", root)
check.start = lambda backend, _: log("start " + backend, {"token": "t", "server": "s"})
def app(_, arguments):
    if os.environ.get("FAIL") in arguments:
        while root.is_dir() and "play\\n" not in (root / "calls").read_text():  # Fail while the other one plays.
            time.sleep(0.02)
        log("failed")
        raise SystemExit("failed")
    return type("App", (), {name: lambda *_, **__: None for name in ("wait_until_registered", "ui", "quit")})()
check.App = app
check.check, check.report = play, lambda *_: 0
clips = [clip for clip in check.media.CLIPS if clip.id in ("h264", "hevc-hvc1")]
check.media.ensure = functools.partial(check.media.ensure, clips[:1])
if os.environ.get("TWO"):
    check.media.ensure = lambda: (root, {})
sys.argv = ["codec-check.py", "--backend", *os.environ.get("BACKENDS", "emby").split(), "--clip", *(c.id for c in clips[:2 if os.environ.get("TWO") else 1])]
sys.exit(check.main())
"""


class CodecLockTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name).resolve()
        self.cache = self.root / "cache/codecs"
        for name, text in (("docker", DOCKER.format(python=sys.executable, root=str(self.root))), ("caffeinate", "#!/bin/sh\n")):
            path = self.root / "bin" / name
            path.parent.mkdir(exist_ok=True)
            path.write_text(text)
            path.chmod(0o755)
        for tool in media.TOOLS:  # Or it would download them.
            path = self.cache / "tools-amd64" / tool
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()

    def start(self, *command: object, **environment: str) -> subprocess.Popen:
        errors = tempfile.TemporaryFile("w+", dir=self.root)
        process = subprocess.Popen(
            [sys.executable, *map(str, command)], stdout=subprocess.DEVNULL, stderr=errors,
            env=os.environ | {"LABSTREAM_FIXTURE_CACHE": str(self.cache.parent), "PATH": f"{self.root / 'bin'}:/usr/bin:/bin"} | environment,
            # A test run in the background can ignore Ctrl-C, and children inherit that.
            preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL))
        process.errors = lambda: os.pread(errors.fileno(), 100_000, 0).decode()
        self.addCleanup(errors.close)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return process

    def build(self, **environment: str) -> subprocess.Popen:
        return self.start(SCRIPTS / "codec_media.py", "--only", CLIP.id, **environment)

    def down(self, **environment: str) -> subprocess.Popen:
        return self.start(SCRIPTS / "codec-check.py", "--down", **environment)

    def check(self, **environment: str) -> subprocess.Popen:
        return self.start("-c", CHECK, SCRIPTS, self.root, **environment)

    def until(self, check, what: str):
        deadline = time.monotonic() + 20
        while not (result := check()):
            self.assertLess(time.monotonic(), deadline, f"timed out: {what}\n{self.calls()}")
            time.sleep(0.02)
        return result

    def calls(self) -> list[str]:
        path = self.root / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def assert_waits(self, process: subprocess.Popen, holder: str):
        self.until(lambda: "Waiting for" in process.errors() or process.poll() is not None, "the second run waits")
        self.assertIsNone(process.poll(), f"the second run did not wait\n{process.errors()}")
        self.assertIn(holder, process.errors())

    def finish(self, *processes: subprocess.Popen):
        (self.root / "release").touch()
        for process in processes:
            self.assertEqual(process.wait(20), 0, process.errors())

    def clips(self) -> list[str]:
        return [path.name for path in (self.cache / "clips").iterdir()]

    def test_a_second_build_waits_and_then_uses_the_checked_clip(self):
        first = self.build(HOLD="probe")  # Its clip is made, but not checked yet.
        self.until(lambda: "probe" in self.calls(), "the first run checks its clip")
        second = self.build()
        self.assert_waits(second, f"codec_media.py (process {first.pid}, ")
        self.finish(first, second)
        self.assertEqual(self.calls().count("encode"), 1, "the second run made the clip again")
        self.assertEqual(self.clips(), [media.stored(CLIP).name])

    def test_a_clip_that_fails_its_check_never_gets_its_final_name(self):
        self.assertEqual(self.build(PROFILE="Main").wait(20), 1)
        self.assertEqual(self.clips(), [media.stored(CLIP).with_suffix(".rejected").name])
        self.finish(self.build())
        self.assertEqual(self.clips(), [media.stored(CLIP).name])
        self.assertEqual([call for call in self.calls() if call.startswith("probe")], ["probe"] * 2, "named before its check")

    def test_deleting_the_servers_waits_until_a_check_has_finished_playing(self):
        first = self.check(HOLD="play")
        self.until(lambda: "play" in self.calls(), "the first run plays")
        before = len(self.calls())
        second = self.down(LEFTOVER="1")
        self.assert_waits(second, f"codec-check.py --backend emby --clip h264 (process {first.pid}, ")
        self.assertEqual(self.calls()[before:], [], "the second run must not touch Docker yet")
        self.finish(first, second)
        after = self.calls()[before:]
        self.assertLess(after.index("played"), after.index("rm -f -v leftover"))
        self.assertFalse((self.cache / "servers.json").exists())

    def test_a_second_check_builds_its_app_before_it_waits(self):
        # A build waits for the Xcode lease, so a run that holds this lock must never need one.
        first = self.check(HOLD="play")
        self.until(lambda: "play" in self.calls(), "the first run plays")
        self.assertLess(self.calls().index("build app"), self.calls().index("encode"))
        second = self.check()
        self.assert_waits(second, f"(process {first.pid}, ")
        self.assertEqual(self.calls().count("build app"), 2)
        self.assertEqual(self.calls().count("start emby"), 1)
        self.finish(first, second)
        self.assertEqual(self.calls().count("played"), 2)

    def test_a_killed_run_frees_the_lock_and_the_next_one_clears_up_after_it(self):
        first = self.build(HOLD="encode")
        self.until(lambda: "encode" in self.calls(), "the first run encodes")
        leftover = next(self.cache.glob("build-*"))
        first.kill()  # Its docker command lives on.
        first.wait()
        (self.cache / "clips").mkdir()
        (self.cache / "clips/old.new").touch()
        before = len(self.calls())
        second = self.build(LEFTOVER="1")
        self.assertEqual(second.wait(20), 0, second.errors())
        self.assertEqual(second.errors(), "")
        after = self.calls()[before:]
        self.assertLess(after.index("rm -f leftover"), after.index("encode"), "the old encode goes first")
        self.assertFalse(leftover.exists())
        self.assertEqual(self.clips(), [media.stored(CLIP).name])

    def test_ctrl_c_stops_a_check_after_the_current_clip(self):
        first = self.check(HOLD="play", TWO="1")
        self.until(lambda: "play" in self.calls(), "the first run plays")
        first.send_signal(signal.SIGINT)
        time.sleep(1)  # Nothing shows when it has noticed.
        (self.root / "release").touch()
        self.assertNotEqual(first.wait(20), 0)
        self.assertEqual(self.calls().count("play"), 1, "it went on to the next clip")
        self.assertEqual(self.down().wait(20), 0)

    def test_one_failed_server_stops_the_others_after_the_current_clip(self):
        first = self.check(HOLD="play", TWO="1", BACKENDS="plex emby", FAIL="emby")
        self.until(lambda: {"play", "failed"} <= set(self.calls()), "one server plays and the other fails")
        time.sleep(1)
        (self.root / "release").touch()
        self.assertNotEqual(first.wait(20), 0)
        self.assertEqual(self.calls().count("play"), 1, "it went on to the next clip")

    def test_ctrl_c_while_making_or_checking_clips_stops_the_container(self):
        for step in ("encode", "probe"):
            with self.subTest(step):
                run = self.build(HOLD=step, LEFTOVER="1")
                self.until(lambda: step in self.calls(), step)
                run.send_signal(signal.SIGINT)
                self.assertNotEqual(run.wait(20), 0)
                self.assertEqual(self.calls()[-1], "rm -f leftover")
                self.assertEqual([*self.cache.glob("build-*"), *self.cache.glob("verify-*")], [])
                (self.root / "calls").unlink()
        self.finish(self.build())
        self.assertEqual(self.clips(), [media.stored(CLIP).name])

    def test_codec_and_fixture_commands_do_not_wait_for_each_other(self):
        (self.cache.parent / "lock").touch()
        for held, command in ((self.cache.parent / "lock", self.down),
                              (self.cache / "lock", lambda: self.start(SCRIPTS / "fixture-servers.py", "down"))):
            with held.open("w") as file:
                fcntl.flock(file, fcntl.LOCK_EX)
                process = command()
                self.assertEqual((process.wait(20), process.errors()), (0, ""))

    def test_a_download_gets_its_final_name_only_when_complete_and_matching(self):
        source, target = self.root / "source", self.root / "sample"
        source.write_bytes(b"sample")
        with self.assertRaises(ValueError):
            media.fetch(source.as_uri(), "0" * 64, target)
        self.assertFalse(target.exists())
        media.fetch(source.as_uri(), hashlib.sha256(b"sample").hexdigest(), target)
        self.assertEqual(target.read_bytes(), b"sample")


if __name__ == "__main__":
    unittest.main()
