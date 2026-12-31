import re
import subprocess
import tempfile
import unittest
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]
VALIDATOR = REPO / "scripts" / "validate-macos-pipeline.py"


class MacOSCIContractTests(unittest.TestCase):
    def test_pipeline_has_no_pull_request_trigger_anywhere(self):
        pipeline = (REPO / ".woodpecker" / "macos.yml").read_text()
        self.assertNotIn("pull_request", pipeline)

    def test_wrapper_declares_isolation_and_unsigned_build_contract(self):
        wrapper = (REPO / "scripts" / "ci-macos-apple-platforms.sh").read_text()
        self.assertIn("MACOS_CI_MIN_FREE_GB:-100", wrapper)
        self.assertIn("-destination 'generic/platform=visionOS Simulator'", wrapper)
        self.assertIn("-destination 'generic/platform=iOS Simulator'", wrapper)
        self.assertEqual(wrapper.count("ARCHS=arm64"), 2)
        self.assertEqual(wrapper.count("ONLY_ACTIVE_ARCH=YES"), 2)
        self.assertEqual(wrapper.count("CODE_SIGNING_ALLOWED=NO"), 2)
        self.assertIn("-resultBundlePath", wrapper)
        self.assertIn("--scratch-path", wrapper)
        self.assertIn("--no-parallel --skip 'Live.*ProbeTests'", wrapper)
        self.assertIn("trap cleanup EXIT", wrapper)
        self.assertIn("check_result_bundle", wrapper)

    def test_validator_passes_the_real_pipeline(self):
        result = subprocess.run(
            [
                "python3",
                str(VALIDATOR),
                str(REPO / ".woodpecker" / "macos.yml"),
                "--default-branch",
                "main",
            ],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_validator_rejects_a_duplicate_top_level_when_block(self):
        # A duplicated top-level `when:` mapping key is valid YAML (last-wins on
        # duplicate keys), so Woodpecker would honor the second, looser block while
        # this line-scanning validator would otherwise only ever see the first,
        # restrictive one. The validator must reject the file outright instead of
        # silently validating the wrong block.
        pipeline = (REPO / ".woodpecker" / "macos.yml").read_text()
        smuggled = pipeline + (
            "\nwhen:\n"
            "  event: [manual, push]\n"
            "  branch: '*'\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "macos.yml"
            path.write_text(smuggled)
            result = subprocess.run(
                ["python3", str(VALIDATOR), str(path), "--default-branch", "main"],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("duplicate top-level when", result.stderr)

    def test_help_is_available_without_a_macos_host(self):
        result = subprocess.run(
            [str(REPO / "scripts" / "ci-macos-apple-platforms.sh"), "--help"],
            check=True,
            text=True,
            stdout=subprocess.PIPE,
        )
        self.assertIn("--preflight", result.stdout)
        self.assertIn("MACOS_CI_OUTPUT_DIR", result.stdout)


class LinuxPipelineLimitTests(unittest.TestCase):
    def commands(self, name):
        text = (REPO / ".woodpecker" / name).read_text()
        return [line.strip()[2:] for line in text.splitlines() if line.startswith("      - ")]

    def test_every_swift_test_in_ci_runs_through_the_limiter(self):
        runs = [command for command in self.commands("pmskit.yml") if "swift test" in command]
        self.assertEqual(len(runs), 2, "XCTest and Swift Testing must stay separate commands")
        for command in runs:
            self.assertTrue(command.startswith("../scripts/limit-test-run.py -- swift test "), command)
        self.assertIn("--disable-swift-testing", runs[0])
        self.assertIn("--disable-xctest", runs[1])

    def test_every_linux_step_that_can_hang_has_a_time_limit(self):
        can_hang = re.compile(r"(?:apt-get|apk add|pip install|git fetch|python scripts/check-tla-drift|ssh-keyscan|mkdocs|"
                              r"\S*ci-hygiene\.sh|\S*ci-gitleaks\.sh|python3 scripts/tests/)")
        for name in ("pmskit.yml", "hygiene.yml", "docs.yml", "tla-drift.yml"):
            found = 0
            for command in self.commands(name):
                for match in can_hang.finditer(command):
                    found += 1
                    self.assertRegex(command[:match.start()], r"timeout -k \d+ \d+ $", f"{name}: {command}")
            self.assertTrue(found, name)


if __name__ == "__main__":
    unittest.main()
