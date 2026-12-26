import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
spec = importlib.util.spec_from_file_location("poster_launch_check", SCRIPTS / "poster-launch-check.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class PosterLaunchCheckTests(unittest.TestCase):
    def test_file_names_match_the_app(self):
        # PosterDiskCacheTests.namesAreStable expects the same two names.
        self.assertEqual(check.file_name("plex", "server-1", "", "/photo/:/transcode?url=%2Flibrary%2Fmetadata%2F42%2Fthumb"
                                         "%2F1749500000&width=400&height=600&X-Plex-Token=x"), "809533151ce9cecea841766316c40a0e7e5638a9cc2769484f2955c986965c9b")
        self.assertEqual(check.file_name("jellyfin", "server-1", "USER-1", "/Items/abc/Images/Primary?tag=t1&width=400&height=600"), "442e1581407376beac2c3b6f8b529a838a71b69ab3e7b504a998befc8062b4c7")

    def test_secrets_are_found_in_names_and_contents(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "plex").mkdir()
            (root / "plex/clean").write_bytes(b"\xff\x00picture")
            self.assertEqual(check.leaks(root, ["secret"]), [])
            (root / "plex/inside").write_bytes(b"\xffsecret\x00")
            (root / "plex/a-secret").write_bytes(b"")
            self.assertEqual(sorted(check.leaks(root, ["secret"])), ["a-secret", "inside"])


if __name__ == "__main__":
    unittest.main()
