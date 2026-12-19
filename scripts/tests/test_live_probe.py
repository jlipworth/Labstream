import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]


class LiveProbeScriptTests(unittest.TestCase):
    def make_repo(self) -> Path:
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        subprocess.run(["git", "init", "-q", "--initial-branch=main"], cwd=root, check=True)
        subprocess.run(["git", "config", "user.email", "test@example.invalid"], cwd=root, check=True)
        subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)
        (root / "scripts").mkdir()
        dest = root / "scripts" / "live-probe.sh"
        shutil.copy2(REPO / "scripts" / "live-probe.sh", dest)
        dest.chmod(dest.stat().st_mode | stat.S_IXUSR)
        subprocess.run(["git", "add", "."], cwd=root, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)
        return root

    def test_list_and_help(self) -> None:
        listed = subprocess.run(
            [str(REPO / "scripts" / "live-probe.sh"), "--list"],
            cwd=REPO,
            text=True,
            capture_output=True,
        )
        self.assertEqual(listed.returncode, 0, listed.stderr)
        probes = set(listed.stdout.splitlines())
        self.assertIn("decision", probes)
        self.assertIn("emby", probes)
        self.assertIn("jellyfin-browse-timeline", probes)
        self.assertEqual(len(probes), 16)

        helped = subprocess.run(
            [str(REPO / "scripts" / "live-probe.sh"), "--help"],
            cwd=REPO,
            text=True,
            capture_output=True,
        )
        self.assertEqual(helped.returncode, 0, helped.stderr)
        self.assertIn("live-probe.sh", helped.stdout)

    def test_unknown_probe_exits_64(self) -> None:
        result = subprocess.run(
            [str(REPO / "scripts" / "live-probe.sh"), "no-such-probe"],
            cwd=REPO,
            text=True,
            capture_output=True,
        )
        self.assertEqual(result.returncode, 64)
        self.assertIn("unknown live probe", result.stderr)

    def test_missing_env_error_and_skip_modes(self) -> None:
        root = self.make_repo()
        missing_error = subprocess.run(
            ["scripts/live-probe.sh", "decision"],
            cwd=root,
            text=True,
            capture_output=True,
        )
        self.assertEqual(missing_error.returncode, 1)
        self.assertIn("not found", missing_error.stderr)

        missing_skip = subprocess.run(
            ["scripts/live-probe.sh", "emby"],
            cwd=root,
            text=True,
            capture_output=True,
        )
        self.assertEqual(missing_skip.returncode, 0, missing_skip.stderr)
        self.assertIn("EMBY VERDICT: SKIP", missing_skip.stdout)

    def test_refuses_tracked_env_file(self) -> None:
        root = self.make_repo()
        env_path = root / "scripts" / "plex-live.env"
        env_path.write_text("PLEX_LIVE_SERVER=https://plex.example.internal\n")
        subprocess.run(["git", "add", "scripts/plex-live.env"], cwd=root, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "track env"], cwd=root, check=True)

        result = subprocess.run(
            ["scripts/live-probe.sh", "decision"],
            cwd=root,
            env={**os.environ, "PLEX_LIVE_ENV": "scripts/plex-live.env"},
            text=True,
            capture_output=True,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("TRACKED by git", result.stderr)


if __name__ == "__main__":
    unittest.main()
