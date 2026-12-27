"""Run scripts/ci-gitleaks.sh against throwaway repositories holding fake secrets built at run time.

Skipped without gitleaks on PATH. The gitleaks step in .woodpecker/hygiene.yml always has it.
"""
import base64
import os
import random
import re
import shutil
import string
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
RNG = random.Random(351)  # Fixed, so a run can be repeated.
PLEX = "x-plex-" + "token"
EMBY = "X-Emby-" + "Token"
P8_PREFIX = "MIGTAgEAMBMGByqGSM49" + "AgEGCCqGSM49AwEHB"


def fake(length, alphabet=string.ascii_letters + string.digits):
    return "".join(RNG.choice(alphabet) for _ in range(length))


def pem(body, kind="", end=True):
    label = f"{kind}PRIVATE" + " KEY-----"
    return f"-----BEGIN {label}\n{body}\n" + (f"-----END {label}\n" if end else "")


class IgnoreFileTests(unittest.TestCase):
    def test_every_ignore_has_a_reason_and_a_commit_fingerprint(self):
        previous = ""
        for line in (REPO / ".gitleaksignore").read_text().splitlines():
            if line and not line.startswith("#"):
                self.assertRegex(line, r"\A[0-9a-f]{40}:[^:*]+:[a-z0-9-]+:\d+\Z")
                self.assertRegex(previous, r"\A# \w", f"no reason above {line}")
            previous = line


@unittest.skipUnless(shutil.which("gitleaks"), "gitleaks is not installed")
class GitleaksTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "origin"
        (self.root / "scripts").mkdir(parents=True)
        for name in (".gitleaks.toml", ".gitleaksignore", "scripts/ci-gitleaks.sh"):
            shutil.copy(REPO / name, self.root / name)
        self.git("init", "-q", "--initial-branch=main")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Tooling Test")
        self.git("config", "commit.gpgsign", "false")
        self.git("remote", "add", "origin", str(self.root))
        self.commit("README.md", "hello\n")

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.root, check=True,
                              capture_output=True, text=True).stdout.strip()

    def commit(self, path, text):
        (self.root / path).write_text(text)
        self.git("add", "-A")
        self.git("commit", "-qm", f"change {path}")
        return self.git("rev-parse", "HEAD")

    def scan(self, event=None, cwd=None, **variables):
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CI_", "GITLEAKS_"))}
        if event:
            env.update(CI_PIPELINE_EVENT=event, CI_REPO_DEFAULT_BRANCH="main",
                       CI_COMMIT_SHA=self.git("rev-parse", "HEAD"))
        env.update(variables)
        run = subprocess.run(["scripts/ci-gitleaks.sh"], cwd=cwd or self.root, env=env,
                             capture_output=True, text=True)
        return run.returncode, run.stdout + run.stderr

    def ci_clone(self):
        """A checkout like Woodpecker's: one commit, no other file contents."""
        clone = self.root.parent / "clone"
        self.git("config", "uploadpack.allowFilter", "true")
        subprocess.run(["git", "clone", "-q", "--depth=1", "--filter=tree:0", "--branch",
                        self.git("branch", "--show-current"), f"file://{self.root}", str(clone)],
                       check=True, capture_output=True)
        return clone

    def assert_caught(self, result, rule, path, *secrets):
        code, output = result
        # Check for the value first, and never put the output in a failure message that has it.
        self.assertFalse(any(s in output for s in secrets), "the scan printed a secret value")
        self.assertEqual(code, 1, output)
        self.assertIn(f"FOUND {rule} in {path} ", output)

    def test_each_rule_catches_a_fake_and_never_prints_it(self):
        plex, dashed, server = fake(20), "zQ7-" + fake(16), fake(32, "0123456789abcdef")
        body = "\n".join(fake(64) for _ in range(3))
        p8 = P8_PREFIX + fake(90)
        onepassword = "ops_" + "eyJ" + fake(120)
        cases = [
            ("labstream-plex-token", plex, f"{PLEX}: {plex}"),
            ("labstream-plex-token", dashed, f"http://plex.example.internal:32400/a?{PLEX}={dashed}&b=1"),
            ("labstream-plex-token", plex, f"url=%2Fa%3F{PLEX}%3D{plex}"),
            ("labstream-plex-token", plex, f'URLQueryItem(name: "{PLEX}", value: "{plex}")'),
            ("labstream-plex-token", plex, f'request.setValue("{plex}", forHTTPHeaderField: "{PLEX}")'),
            ("labstream-plex-token", plex, f'{{"auth' + f'Token":"{plex}"}}'),
            ("labstream-plex-token", plex, "PLEX_" + f"TOKEN={plex}"),
            ("labstream-mediabrowser-token", server, f"http://192.0.2.10:8096/a?api_" + f"key={server}"),
            ("labstream-mediabrowser-token", server, f'"{EMBY}": "{server}"'),
            ("labstream-mediabrowser-token", server, f'request.setValue("{server}", forHTTPHeaderField: "{EMBY}")'),
            ("labstream-mediabrowser-token", server, "Authorization: MediaBrowser Client=\"a\", " + f'Token="{server}"'),
            ("labstream-mediabrowser-token", server, "MediaBrowser " + f"Token%3D%22{server}%22"),
            ("labstream-plex-token", plex, "let plex" + f'Token: String? = "{plex}"'),
            ("labstream-plex-token", plex, f'{{"name": "{PLEX}",\n          "value": "{plex}"}}'),
            ("labstream-plex-token", plex, "<auth" + f"Token>{plex}</authToken>"),
            ("labstream-plex-token", plex, f'headers["{PLEX}"] = "{plex}"'),
            ("labstream-plex-token", plex,
             f'setValue(\n            "{plex}",\n            forHTTPHeaderField: "{PLEX}")'),
            ("labstream-plex-token", plex, f"<key>{PLEX}</key>\n\t<string>{plex}</string>"),
            ("labstream-plex-token", plex, "tool --plex-" + f"token {plex}"),
            ("labstream-mediabrowser-token", server, "let api" + f'Key: String = "{server}"'),
            ("labstream-mediabrowser-token", server, '{"name": "api_' + f'key", "value": "{server}"}}'),
            ("labstream-mediabrowser-token", server, "<Access" + f"Token>{server}</AccessToken>"),
            ("labstream-mediabrowser-token", server, f'headers["{EMBY}"] = "{server}"'),
            ("labstream-private-key", body.split("\n")[0], pem(body)),
            ("labstream-private-key", body.split("\n")[0], pem(body, kind="EC ")),
            ("labstream-private-key", body.split("\n")[0], pem(body, end=False)),
            ("labstream-private-key", body.split("\n")[0], repr(pem(body))),
            ("labstream-private-key", p8, f"key = {p8}"),
            ("labstream-private-key", p8, base64.b64encode(pem(p8).encode()).decode()),
            ("labstream-1password-service-account", onepassword, f"OP={onepassword}"),
        ]
        # One commit and one scan; every case has its own file.
        for index, (_, _, text) in enumerate(cases):
            (self.root / f"case{index}.txt").write_text(text + "\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "cases")
        result = self.scan()
        for index, (rule, secret, _) in enumerate(cases):
            with self.subTest(case=index, rule=rule):
                self.assert_caught(result, rule, f"case{index}.txt", secret)

    def test_two_secrets_on_one_line_stay_hidden(self):
        first, second = fake(20), fake(32, "0123456789abcdef")
        self.commit("a.txt", f"{PLEX}={first} {EMBY}={second} password={fake(8)}\n")
        self.assert_caught(self.scan(), "labstream-plex-token", "a.txt", first, second)

    def test_placeholders_and_fixtures_pass_but_near_misses_do_not(self):
        source = (REPO / "scripts/tests/test_testflight_release.py").read_text()
        dummy = re.search(r'^DUMMY_PEM = .*$', source, re.M).group()
        self.commit("ok.txt", "\n".join([
            f"http://plex.example.internal:32400/library?{PLEX}=<token>",
            f"http://192.0.2.10:8096/Items?api_" + "key=<token>",
            f'"{PLEX}": "tok"', f'"{EMBY}": token', f"{PLEX}=secret-query-token", dummy]) + "\n")
        code, output = self.scan()
        self.assertEqual(code, 0, output)
        self.assertIn("no leaks found", output)
        near = "secret-query-token" + fake(6)
        self.commit("near.txt", f"{PLEX}={near}\n")
        self.assert_caught(self.scan(), "labstream-plex-token", "near.txt", near)
        # The dummy key with real-looking material after it is no longer the dummy.
        longer = fake(60)
        self.commit("pem.txt", dummy.replace("BAQQg", "BAQQg" + longer) + "\n")
        self.assert_caught(self.scan(), "labstream-private-key", "pem.txt", longer)

    def test_inline_allow_and_binary_attribute_do_not_hide_a_secret(self):
        token = fake(20)
        self.commit(".gitattributes", "*.dat -diff\n")
        self.commit("a.dat", f"\0{PLEX}={token} # gitleaks" + ":allow\n")
        self.assert_caught(self.scan(), "labstream-plex-token", "a.dat", token)

    def test_pull_request_scans_its_own_commits_from_a_shallow_clone(self):
        old, new = fake(20), fake(20)
        self.commit("old.txt", f"{PLEX}={old}\n")
        self.git("switch", "-qc", "topic")
        self.commit("one.txt", "one\n")
        clone = self.ci_clone()
        code, output = self.scan("pull_request", clone, CI_COMMIT_TARGET_BRANCH="main")
        self.assertEqual(code, 0, output)
        self.assertIn("Scanning 1 commit(s)", output)
        # Added and then deleted: still in the history, so still a leak.
        self.commit("new.txt", f"{PLEX}={new}\n")
        (self.root / "new.txt").unlink()
        self.commit("two.txt", "two\n")
        result = self.scan("pull_request", clone, CI_COMMIT_TARGET_BRANCH="main")
        self.assertIn("Scanning 3 commit(s)", result[1])
        self.assertNotIn("old.txt", result[1])
        self.assert_caught(result, "labstream-plex-token", "new.txt", new)

    def test_push_covers_a_new_or_rewritten_branch_and_all_of_main(self):
        token = fake(20)
        self.git("switch", "-qc", "topic")
        self.commit("a.txt", f"{PLEX}={token}\n")
        self.commit("b.txt", "b\n")
        result = self.scan("push", self.ci_clone(), CI_COMMIT_BRANCH="topic",
                           CI_PREV_COMMIT_SHA=self.git("rev-parse", "HEAD~1"))
        self.assertIn("Scanning 2 commit(s)", result[1])
        self.assert_caught(result, "labstream-plex-token", "a.txt", token)
        self.git("switch", "-q", "main")
        self.git("merge", "-q", "topic")
        self.commit("c.txt", "c\n")
        result = self.scan("push", CI_COMMIT_BRANCH="main",
                           CI_PREV_COMMIT_SHA=self.git("rev-parse", "HEAD~1"))
        self.assertIn("Scanning 4 commit(s)", result[1])
        self.assert_caught(result, "labstream-plex-token", "a.txt", token)

    def test_unknown_or_empty_range_scans_everything(self):
        token = fake(20)
        self.commit("a.txt", f"{PLEX}={token}\n")
        for variables in ({"CI_COMMIT_TARGET_BRANCH": "main"}, {}):
            with self.subTest(variables):
                result = self.scan("pull_request", **variables)
                self.assertIn("Scanning 2 commit(s)", result[1])
                self.assert_caught(result, "labstream-plex-token", "a.txt", token)

    def test_missing_target_commit_or_history_fails(self):
        self.git("switch", "-qc", "topic")
        self.commit("a.txt", "a\n")
        clone = self.ci_clone()
        for variables in ({"CI_COMMIT_TARGET_BRANCH": "gone"},
                          {"CI_COMMIT_TARGET_BRANCH": "main", "CI_COMMIT_SHA": "1" * 40}):
            with self.subTest(variables):
                code, output = self.scan("pull_request", clone, **variables)
                self.assertNotEqual(code, 0)
                self.assertNotIn("Scanning", output)
        code, output = self.scan(cwd=clone)  # A local run in a shallow clone.
        self.assertNotEqual(code, 0)
        self.assertNotIn("no leaks found", output)

    def test_rename_out_of_a_skipped_path_is_scanned(self):
        token = fake(20)
        self.commit("x.svg", f"{PLEX}={token}\n")
        self.git("mv", "x.svg", "x.txt")
        self.git("commit", "-qm", "rename")
        self.assert_caught(self.scan(), "labstream-plex-token", "x.txt", token)

    def test_what_gitleaks_would_silently_skip_fails(self):
        self.commit("dir\\", "text\n")
        code, output = self.scan()
        self.assertEqual(code, 1, output)
        self.assertIn("ends in a backslash", output)
        self.git("reset", "-q", "--hard", "HEAD~1")
        for name in ("x", "y"):
            self.git("switch", "-qc", name, "main")
            self.commit(name, "text\n")
        self.git("switch", "-q", "main")
        self.commit("z", "text\n")
        self.git("merge", "-q", "x", "y")
        code, output = self.scan()
        self.assertEqual(code, 1, output)
        self.assertIn("more than two branches", output)

    def test_value_pasted_into_the_ignore_file_fails_unprinted(self):
        token = fake(20)
        with (self.root / ".gitleaksignore").open("a") as file:
            file.write(token + "\n")
        code, output = self.scan()
        self.assertFalse(token in output, "the scan printed a secret value")
        self.assertEqual(code, 1, output)
        self.assertIn("not a full fingerprint", output)

    def test_git_error_inside_gitleaks_fails(self):
        # Gitleaks itself exits 0 here. A git that fails only for its log call (-U0) stands in for a broken history.
        shim = self.root.parent / "bin"
        shim.mkdir()
        (shim / "git").write_text(
            '#!/bin/sh\ncase " $* " in *" -U0 "*) echo "fatal: broken" >&2; exit 128;; esac\n'
            f'exec {shutil.which("git")} "$@"\n')
        (shim / "git").chmod(0o755)
        code, output = self.scan(PATH=f"{shim}{os.pathsep}{os.environ['PATH']}")
        self.assertIn("fatal: broken", output)
        self.assertEqual(code, 1, output)

    def test_secret_added_by_a_merge_commit_is_caught(self):
        token = fake(20)
        self.git("switch", "-qc", "topic")
        self.commit("a.txt", "a\n")
        self.git("switch", "-q", "main")
        self.commit("b.txt", "b\n")
        self.git("switch", "-q", "topic")
        self.git("merge", "-q", "--no-commit", "main")
        self.commit("a.txt", f"{PLEX}={token}\n")
        self.assert_caught(self.scan("pull_request", CI_COMMIT_TARGET_BRANCH="main"),
                           "labstream-plex-token", "a.txt", token)


if __name__ == "__main__":
    unittest.main()
