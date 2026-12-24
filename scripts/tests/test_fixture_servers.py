import contextlib
import io
import json
import pathlib
import re
import stat
import struct
import sys
import tempfile
import unittest
from unittest import mock

from _script_loader import load_script

SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
REPO = SCRIPTS.parent
sys.path.insert(0, str(SCRIPTS))
import fixture_media as media  # noqa: E402

servers = load_script("fixture_servers", SCRIPTS / "fixture-servers.py")

STATE = {
    "media": "/media",
    "plex": {"url": "http://127.0.0.1:18098", "token": "t", "server": "machine", "sections": {"Movies": "1"},
             "movies": {m.title: str(n) for n, m in enumerate(media.MOVIES, 1)}, "shows": {"Atlas Station": "9"}},
    "jellyfin": {"url": "http://127.0.0.1:18096", "token": "t", "user": "u", "server": "s",
                 "movies": {m.title: str(n) for n, m in enumerate(media.MOVIES, 1)}},
    "emby": {"url": "http://127.0.0.1:18097", "token": "t", "user": "u", "server": "s",
             "movies": {m.title: str(n) for n, m in enumerate(media.MOVIES, 1)}},
}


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


class ServerTests(unittest.TestCase):
    def test_images_are_pinned_by_digest(self):
        for image in servers.IMAGES.values():
            self.assertRegex(image, r"@sha256:[0-9a-f]{64}$")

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
            self.assertEqual((len(library["episodes"]), len(library["songs"]), library["catalog"]["count"]),
                             (media.episode_count(), media.track_count(), media.CATALOG_COUNT), backend)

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


if __name__ == "__main__":
    unittest.main()
