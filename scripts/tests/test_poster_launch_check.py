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
    def test_images_that_are_never_saved_are_counted_apart(self):
        paths = ["/photo/:/transcode?url=%2Flibrary%2Fmetadata%2F1%2Fthumb%2F2", "/hubs", "/Items/1/Images/Primary?tag=x",
                 "/photo/:/transcode?url=%2F%3A%2Fresources%2Fmovie-fanart.jpg"]
        self.assertEqual(check.images([{"path": path} for path in paths]), (3, 2))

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
