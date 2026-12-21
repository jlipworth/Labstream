import contextlib
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]


class ToolingHardeningTests(unittest.TestCase):
    @contextlib.contextmanager
    def make_repo(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Keep branch-derived bundle-id assertions independent of the user's global
            # init.defaultBranch setting.
            subprocess.run(["git", "init", "-q", "--initial-branch=master"],
                           cwd=root, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.invalid"], cwd=root, check=True)
            subprocess.run(["git", "config", "user.name", "Tooling Test"], cwd=root, check=True)
            (root / "scripts").mkdir()
            (root / "Labstream").mkdir()
            yield root

    def copy_script(self, root: Path, name: str):
        dest = root / "scripts" / name
        shutil.copy2(REPO / "scripts" / name, dest)
        dest.chmod(dest.stat().st_mode | stat.S_IXUSR)
        return dest

    def commit_all(self, root: Path):
        subprocess.run(["git", "add", "."], cwd=root, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "baseline"], cwd=root, check=True)

    def copy_deploy_scripts(self, root: Path, name: str):
        for helper in (name, "deploy-device.sh", "build-version-args.sh", "provisioning-profile-info.py"):
            self.copy_script(root, helper)
        self.commit_all(root)
        return root / "scripts" / name

    def test_build_version_args_marks_untracked_app_source_dirty(self):
        with self.make_repo() as root:
            self.copy_script(root, "build-version-args.sh")
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            self.commit_all(root)

            clean = subprocess.check_output(["scripts/build-version-args.sh"], cwd=root, text=True)
            self.assertIn("LABSTREAM_BUILD_SLUG=", clean)
            self.assertIn("-clean", clean)

            (root / "Labstream" / "NewView.swift").write_text("// untracked but build-relevant\n")
            dirty = subprocess.check_output(["scripts/build-version-args.sh"], cwd=root, text=True)
            self.assertIn("-dirty", dirty)

    def test_xcodebuild_versioned_passes_dirty_slug_for_untracked_asset(self):
        with self.make_repo() as root:
            for helper in ("xcodebuild-versioned.sh", "xcodebuild-lease.py", "xcode_lease.py", "bounded_process.py"):
                self.copy_script(root, helper)
            fakebin = root / "fakebin"
            fakebin.mkdir()
            args_file = root / "xcodebuild-args.txt"
            (fakebin / "xcodebuild").write_text(f"#!/usr/bin/env bash\nprintf '%s\\n' \"$@\" > {args_file}\n")
            (fakebin / "xcodebuild").chmod(0o755)
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            self.commit_all(root)

            asset_dir = root / "Labstream" / "Assets.xcassets" / "New.imageset"
            asset_dir.mkdir(parents=True)
            (asset_dir / "Contents.json").write_text("{}\n")
            env = os.environ.copy()
            env["PATH"] = f"{fakebin}:{env['PATH']}"
            env["LABSTREAM_XCODE_LEASE_PATH"] = str(root / "xcode.lease")
            env.pop("LABSTREAM_XCODE_LEASE_FD", None)
            env.pop("LABSTREAM_XCODE_LEASE_TOKEN", None)
            subprocess.run(["scripts/xcodebuild-versioned.sh", "-project", "Labstream.xcodeproj"], cwd=root, env=env, check=True)
            args = (root / "xcodebuild-args.txt").read_text()
            self.assertRegex(args, r"LABSTREAM_BUILD_SLUG=.*-dirty")

    def test_build_date_is_head_timestamp_for_clean_debug_and_live_for_release_archive_or_dirty(self):
        with self.make_repo() as root:
            for helper in ("build-version-args.sh", "xcodebuild-versioned.sh", "xcodebuild-lease.py", "xcode_lease.py", "bounded_process.py"):
                self.copy_script(root, helper)
            fakebin = root / "fakebin"
            fakebin.mkdir()
            args_file = root / "xcodebuild-args.txt"
            (fakebin / "xcodebuild").write_text(f"#!/usr/bin/env bash\nprintf '%s\\n' \"$@\" > {args_file}\n")
            (fakebin / "xcodebuild").chmod(0o755)
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            subprocess.run(["git", "add", "."], cwd=root, check=True)
            env_commit = os.environ.copy()
            env_commit["GIT_AUTHOR_DATE"] = "2020-01-02T03:04:05Z"
            env_commit["GIT_COMMITTER_DATE"] = "2020-01-02T03:04:05Z"
            subprocess.run(["git", "commit", "-q", "-m", "pinned-date"], cwd=root, env=env_commit, check=True)

            # Clean explicit Debug build uses HEAD commit UTC timestamp.
            clean_debug_args = subprocess.check_output(
                ["scripts/build-version-args.sh", "-configuration", "Debug"], cwd=root, text=True
            )
            self.assertIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", clean_debug_args)

            env = os.environ.copy()
            env["PATH"] = f"{fakebin}:{env['PATH']}"
            env["LABSTREAM_XCODE_LEASE_PATH"] = str(root / "xcode.lease")
            env.pop("LABSTREAM_XCODE_LEASE_FD", None)
            env.pop("LABSTREAM_XCODE_LEASE_TOKEN", None)
            subprocess.run(["scripts/xcodebuild-versioned.sh", "-configuration", "Debug", "build"], cwd=root, env=env, check=True)
            self.assertIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", args_file.read_text())

            # Omitting -configuration defaults to Release in project.pbxproj and must use live UTC clock.
            default_args = subprocess.check_output(["scripts/build-version-args.sh"], cwd=root, text=True)
            self.assertNotIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", default_args)
            target_only_args = subprocess.check_output(
                ["scripts/build-version-args.sh", "-target", "LabstreamMac", "build"], cwd=root, text=True
            )
            self.assertNotIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", target_only_args)
            subprocess.run(["scripts/xcodebuild-versioned.sh", "-target", "LabstreamMac", "build"], cwd=root, env=env, check=True)
            self.assertNotIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", args_file.read_text())

            # Release and archive (even with -configuration Debug) use live UTC clock.
            release_args = subprocess.check_output(["scripts/build-version-args.sh", "-configuration", "Release"], cwd=root, text=True)
            self.assertNotIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", release_args)
            subprocess.run(["scripts/xcodebuild-versioned.sh", "-configuration", "Release", "build"], cwd=root, env=env, check=True)
            self.assertNotIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", args_file.read_text())
            subprocess.run(["scripts/xcodebuild-versioned.sh", "-configuration", "Debug", "archive"], cwd=root, env=env, check=True)
            self.assertNotIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", args_file.read_text())

            # Dirty tree uses live UTC clock even for explicit Debug.
            (root / "Labstream" / "Existing.swift").write_text("// edited\n")
            dirty_args = subprocess.check_output(
                ["scripts/build-version-args.sh", "-configuration", "Debug"], cwd=root, text=True
            )
            self.assertNotIn("LABSTREAM_BUILD_DATE_UTC=20200102T030405Z", dirty_args)

    def make_hygiene_repo(self, root: Path):
        self.copy_script(root, "ci-hygiene.sh")
        (root / "README.md").write_text("# Test\n")
        (root / "docs" / "archive").mkdir(parents=True)
        (root / "docs" / "DEVELOPMENT.md").write_text("Development notes\n")
        (root / "Signing.xcconfig").write_text("// template\n")

    def test_ci_hygiene_fused_scan_catches_redaction_and_archive_leaks(self):
        with self.make_repo() as root:
            self.make_hygiene_repo(root)
            (root / "notes.txt").write_text("safe content\n")
            self.commit_all(root)

            ok = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)

            # Extra forbidden string via env: fails and redacts the secret value.
            secret = "super-secret-fixture-marker-999"
            (root / "notes.txt").write_text(f"leaked {secret}\n")
            env = os.environ.copy()
            env["CI_EXTRA_FORBIDDEN"] = f"# comment\n\n{secret}\n"
            leaked = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, env=env, text=True, capture_output=True)
            self.assertNotEqual(leaked.returncode, 0)
            self.assertIn("notes.txt", leaked.stdout)
            self.assertNotIn(secret, leaked.stdout + leaked.stderr)
            (root / "notes.txt").write_text("safe content\n")

            # Archive local path check (while allowing /Users/AuthenticateByName).
            (root / "docs" / "archive" / "old.md").write_text("Endpoint /Users/AuthenticateByName\n")
            self.commit_all(root)
            allowed_endpoint = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True)
            self.assertEqual(allowed_endpoint.returncode, 0, allowed_endpoint.stderr)

            (root / "docs" / "archive" / "old.md").write_text("Local /Users/someone/dev/repo\n")
            self.commit_all(root)
            blocked_archive = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True)
            self.assertNotEqual(blocked_archive.returncode, 0)
            self.assertIn("public archive docs", blocked_archive.stderr)

    def test_ci_hygiene_binary_window_gitattributes_and_read_errors(self):
        marker = ("PLEX_" + "TOKEN=fixture").encode("ascii")
        # Git's binary heuristic checks the first 8,000 bytes (offsets 0..7999).
        for offset, should_catch in ((7999, False), (8000, True), (8191, True), (8192, True)):
            with self.subTest(nul_offset=offset):
                with self.make_repo() as root:
                    self.make_hygiene_repo(root)
                    payload = marker + (b"a" * (offset - len(marker))) + b"\x00tail\n"
                    (root / f"boundary_{offset}.txt").write_bytes(payload)
                    self.commit_all(root)
                    res = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True)
                    if should_catch:
                        self.assertNotEqual(res.returncode, 0, f"expected NUL at {offset} to be scanned")
                        self.assertIn(f"boundary_{offset}.txt", res.stdout)
                    else:
                        self.assertEqual(res.returncode, 0, res.stderr)

        # .gitattributes diff / binary overrides match `git grep -I`.
        with self.make_repo() as root:
            self.make_hygiene_repo(root)
            (root / "forced_binary.txt").write_bytes(marker + b"\n")
            (root / ".gitattributes").write_text("forced_binary.txt binary\n")
            self.commit_all(root)
            skipped = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True)
            self.assertEqual(skipped.returncode, 0, skipped.stderr)

            (root / "forced_text.bin").write_bytes(marker + b"\x00tail\n")
            (root / ".gitattributes").write_text("forced_binary.txt binary\nforced_text.bin diff\n")
            self.commit_all(root)
            caught = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True)
            self.assertNotEqual(caught.returncode, 0)
            self.assertIn("forced_text.bin", caught.stdout)

        # Unexpected filesystem read errors must fail loudly rather than silently skipping.
        if os.geteuid() != 0:
            with self.make_repo() as root:
                self.make_hygiene_repo(root)
                unreadable = root / "unreadable.txt"
                unreadable.write_text("safe\n")
                self.commit_all(root)
                # Keep `git diff` from failing earlier on stat/hash so execution reaches the scanner's read path.
                subprocess.run(["git", "update-index", "--assume-unchanged", "unreadable.txt"], cwd=root, check=True)
                unreadable.chmod(0o000)
                try:
                    res = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True)
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("failed to read tracked file unreadable.txt", res.stderr)
                finally:
                    unreadable.chmod(0o644)

    @unittest.skipUnless(shutil.which("uv"), "requires uv")
    def test_ci_hygiene_parallel_runner_large_stderr_skips_failures_and_crash(self):
        pyproject = textwrap.dedent("""\
            [project]
            name = "sandbox-tooling"
            version = "0.1.0"
            requires-python = ">=3.11"
            dependencies = []

            [tool.uv]
            package = false
            """)

        # pyproject.toml without scripts/tests must fail instead of silently bypassing tests.
        with self.make_repo() as root:
            self.make_hygiene_repo(root)
            (root / "pyproject.toml").write_text(pyproject)
            self.commit_all(root)
            missing = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True, timeout=60)
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("scripts/tests directory is missing", missing.stderr)

        # 1 MiB stderr output must not deadlock, and skipped tests + reasons must be reported.
        with self.make_repo() as root:
            self.make_hygiene_repo(root)
            (root / "pyproject.toml").write_text(pyproject)
            (root / "scripts" / "tests").mkdir(parents=True)
            (root / "scripts" / "tests" / "test_large_stderr_and_skip.py").write_text(textwrap.dedent("""\
                import sys, unittest

                class LargeStderrAndSkipTests(unittest.TestCase):
                    def test_writes_one_mib_to_stderr(self):
                        sys.stderr.write("x" * 1048576)
                        sys.stderr.flush()

                    @unittest.skip("documented skip reason 42")
                    def test_skipped_case(self):
                        pass
                """))
            self.commit_all(root)
            res = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True, timeout=60)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("1 skipped", res.stdout)
            self.assertIn("documented skip reason 42", res.stdout)

        # Failed tests must print FAIL (never ok) and surface captured stderr.
        with self.make_repo() as root:
            self.make_hygiene_repo(root)
            (root / "pyproject.toml").write_text(pyproject)
            (root / "scripts" / "tests").mkdir(parents=True)
            (root / "scripts" / "tests" / "test_failing_mod.py").write_text(textwrap.dedent("""\
                import sys, unittest

                class FailingModTests(unittest.TestCase):
                    def test_fails_with_stderr(self):
                        sys.stderr.write("diagnostic-stderr-marker-99\\n")
                        self.fail("intentional assertion failure")
                """))
            self.commit_all(root)
            failed = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True, timeout=60)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("FAIL test_failing_mod", failed.stdout)
            self.assertNotIn("ok   test_failing_mod", failed.stdout)
            self.assertIn("diagnostic-stderr-marker-99", failed.stderr)

        # Unexpected worker termination must fail cleanly and report stderr + exit code.
        with self.make_repo() as root:
            self.make_hygiene_repo(root)
            (root / "pyproject.toml").write_text(pyproject)
            (root / "scripts" / "tests").mkdir(parents=True)
            (root / "scripts" / "tests" / "test_worker_crash.py").write_text(textwrap.dedent("""\
                import os, sys, unittest

                class WorkerCrashTests(unittest.TestCase):
                    def test_exits_abruptly(self):
                        sys.stderr.write("worker-crash-marker-77\\n")
                        sys.stderr.flush()
                        os._exit(42)
                """))
            self.commit_all(root)
            crashed = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, capture_output=True, timeout=60)
            self.assertNotEqual(crashed.returncode, 0)
            self.assertIn("FAIL test_worker_crash", crashed.stdout)
            self.assertNotIn("ok   test_worker_crash", crashed.stdout)
            self.assertIn("Worker exited unexpectedly (code 42)", crashed.stderr)
            self.assertIn("worker-crash-marker-77", crashed.stderr)

    @unittest.skipUnless(sys.platform == "darwin", "requires macOS host deployment tools")
    def test_macos_deploy_labels_dev_build_and_deletes_all_staged_apps(self):
        with self.make_repo() as root:
            self.copy_script(root, "deploy-macos-to-host.sh")
            args_file = root / "build-args.txt"
            fake_builder = root / "scripts" / "xcodebuild-versioned.sh"
            fake_builder.write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -euo pipefail
                printf '%s\n' "$@" > {args_file}
                dd=''
                while [ "$#" -gt 0 ]; do
                  if [ "$1" = '-derivedDataPath' ]; then dd="$2"; shift 2; else shift; fi
                done
                mkdir -p "$dd/Build/Products/Debug/Labstream.app/Contents"
                printf '{{}}\n' > "$dd/Build/Products/Debug/Labstream.app/Contents/Info.plist"
                """))
            fake_builder.chmod(0o755)
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            self.commit_all(root)

            subprocess.run(["scripts/deploy-macos-to-host.sh"], cwd=root, check=True,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            args = args_file.read_text()
            self.assertIn("ENABLE_DEBUG_DYLIB=NO", args)
            branch = subprocess.run(["git", "branch", "--show-current"], cwd=root,
                                    check=True, capture_output=True, text=True).stdout.strip()
            self.assertIn(f"INFOPLIST_KEY_CFBundleDisplayName=Labstream Dev — {branch}", args)
            staged = root / "build" / "macos-host" / branch / "Labstream.app"
            self.assertTrue(staged.is_dir())

            extra = root / "build" / "macos-host" / "other" / "Labstream.app"
            extra.mkdir(parents=True)
            subprocess.run(["scripts/deploy-macos-to-host.sh", "--delete-all-staged"],
                           cwd=root, check=True, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, text=True)
            self.assertFalse(staged.exists())
            self.assertFalse(extra.exists())

            fakebin = root / "fakebin"
            fakebin.mkdir()
            (fakebin / "codesign").write_text(textwrap.dedent("""\
                #!/usr/bin/env bash
                if [[ "$*" == *'-dvvv'* ]]; then
                  echo 'TeamIdentifier=TESTTEAM' >&2
                else
                  echo '<plist version="1.0"><dict><key>keychain-access-groups</key><array><string>TESTTEAM.org.labstream.Labstream</string></array></dict></plist>'
                fi
                """))
            (fakebin / "codesign").chmod(0o755)
            (fakebin / "plutil").write_text("#!/usr/bin/env bash\ncat >/dev/null\n")
            (fakebin / "plutil").chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{fakebin}:{env['PATH']}"
            env["LABSTREAM_MAC_DEVELOPMENT_TEAM"] = "TESTTEAM"
            subprocess.run([
                "scripts/deploy-macos-to-host.sh", "--use-production-bundle-id"
            ], cwd=root, env=env, check=True, stdout=subprocess.PIPE,
               stderr=subprocess.PIPE, text=True)
            production_args = args_file.read_text()
            self.assertIn("ENABLE_DEBUG_DYLIB=NO", production_args)
            self.assertIn("-allowProvisioningUpdates", production_args)
            self.assertIn("-allowProvisioningDeviceRegistration", production_args)
            self.assertIn("DEVELOPMENT_TEAM=TESTTEAM", production_args)
            self.assertIn("CODE_SIGN_IDENTITY=Apple Development", production_args)

    def test_ci_hygiene_rejects_pbx_file_reference_churn(self):
        with self.make_repo() as root:
            self.copy_script(root, "ci-hygiene.sh")
            (root / "README.md").write_text("# Test\n")
            (root / "docs").mkdir()
            (root / "docs" / "DEVELOPMENT.md").write_text("Development notes\n")
            (root / "Signing.xcconfig").write_text("// template\n")
            pbx = root / "Labstream.xcodeproj" / "project.pbxproj"
            pbx.parent.mkdir()
            pbx.write_text("".join([
                "// !$*UTF8*$!\n",
                "{\n",
                "\tobjects = {\n",
                "\t/* Begin PBXFileReference section */\n",
                "\t\tAA0000000000000000000005 /* Labstream.app */ = {isa = PBXFileReference; path = Labstream.app; };\n",
                "\t/* End PBXFileReference section */\n",
                "\t};\n",
                "}\n",
            ]))
            self.commit_all(root)

            pbx.write_text(pbx.read_text().replace(
                "\t/* End PBXFileReference section */",
                "\t\tCC0000000000000000000001 /* LabstreamTV.app */ = {isa = PBXFileReference; path = LabstreamTV.app; };\n\t/* End PBXFileReference section */",
            ))
            allowed = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(allowed.returncode, 0, allowed.stderr)

            # SDK framework linkage (e.g. AVKit for the tvOS target) cannot be inferred
            # from a synchronized group, so both its PBXBuildFile and PBXFileReference
            # churn must pass the guard the same way the local PMSKit link does.
            pbx.write_text(pbx.read_text().replace(
                "\t/* End PBXFileReference section */",
                "\t\tDD0000000000000000000010 /* AVKit.framework in Frameworks */ = {isa = PBXBuildFile; fileRef = DD0000000000000000000011 /* AVKit.framework */; };\n"
                "\t\tDD0000000000000000000011 /* AVKit.framework */ = {isa = PBXFileReference; lastKnownFileType = wrapper.framework; name = AVKit.framework; path = System/Library/Frameworks/AVKit.framework; sourceTree = SDKROOT; };\n"
                "\t/* End PBXFileReference section */",
            ))
            framework_allowed = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertEqual(framework_allowed.returncode, 0, framework_allowed.stderr)

            # The framework exemption is an explicit list, not *.framework: an
            # unexpected framework must still trip the guard.
            pbx.write_text(pbx.read_text().replace(
                "\t/* End PBXFileReference section */",
                "\t\tEE0000000000000000000010 /* WebKit.framework in Frameworks */ = {isa = PBXBuildFile; fileRef = EE0000000000000000000011 /* WebKit.framework */; };\n"
                "\t/* End PBXFileReference section */",
            ))
            framework_blocked = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertNotEqual(framework_blocked.returncode, 0)
            self.assertIn("unexpected project.pbxproj file-reference/build-file churn", framework_blocked.stderr)
            self.commit_all(root)

            pbx.write_text(pbx.read_text().replace(
                "\t/* End PBXFileReference section */",
                "\t\tBB0000000000000000000001 /* NewView.swift */ = {isa = PBXFileReference; path = NewView.swift; };\n\t/* End PBXFileReference section */",
            ))
            result = subprocess.run(["scripts/ci-hygiene.sh"], cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("unexpected project.pbxproj file-reference/build-file churn", result.stderr)

    def test_worktree_sim_help_is_read_only(self):
        with self.make_repo() as root:
            self.copy_script(root, "worktree-sim.sh")

            result = subprocess.run(
                ["scripts/worktree-sim.sh", "--help"],
                cwd=root,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("usage: worktree-sim.sh", result.stdout)
            self.assertIn("closeout [PATH]", result.stdout)
            self.assertIn("visionos|iphone|iphone69|ipad|tvos", result.stdout)
            self.assertIn("-h|--help", result.stdout)
            self.assertEqual(result.stderr, "")

    def test_worktree_sim_id_replaces_stale_simid_with_hashed_clone(self):
        with self.make_repo() as root:
            self.copy_script(root, "worktree-sim.sh")
            (root / ".simid").write_text("GOLDEN-0000-0000-0000-000000000000\n")
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            self.commit_all(root)
            with tempfile.TemporaryDirectory(prefix=f"{root.name}-linked-", dir=root.parent) as linked_tmp:
                linked = Path(linked_tmp)
                subprocess.run(["git", "worktree", "add", "-q", "-b", "feature/collision", str(linked)], cwd=root, check=True)
                (linked / ".simid").write_text("STALE-0000-0000-0000-000000000000\n")

                state = root / "xcrun-state"
                clone_name = root / "xcrun-clone-name"
                fakebin = root / "fakebin"
                fakebin.mkdir()
                (fakebin / "xcrun").write_text(textwrap.dedent(f"""\
                    #!/usr/bin/env bash
                    set -euo pipefail
                    state={state}
                    clone_name={clone_name}
                    if [ "$1 $2 $3" = "simctl list devices" ] && [ "${{4:-}}" = "-j" ]; then
                      if [ -f "$state" ]; then
                        extra=',{{"name":"vpwt-feature-collision-deadbeef","udid":"NEW-0000-0000-0000-000000000000","state":"Shutdown"}}'
                      else
                        extra=''
                      fi
                      printf '{{"devices":{{"com.apple.CoreSimulator.SimRuntime.xrOS-26-0":[{{"name":"Golden","udid":"GOLDEN-0000-0000-0000-000000000000","state":"Shutdown"}}%s]}}}}\n' "$extra"
                      exit 0
                    fi
                    if [ "$1 $2" = "simctl clone" ]; then
                      printf '%s\n' "$4" > "$clone_name"
                      printf '%s\n' cloned > "$state"
                      printf '%s\n' "NEW-0000-0000-0000-000000000000"
                      exit 0
                    fi
                    if [ "$1 $2" = "simctl shutdown" ] || [ "$1 $2" = "simctl boot" ]; then
                      exit 0
                    fi
                    echo "unexpected xcrun $*" >&2
                    exit 2
                    """))
                (fakebin / "xcrun").chmod(0o755)
                env = os.environ.copy()
                env["PATH"] = f"{fakebin}:{env['PATH']}"

                result = subprocess.run(["scripts/worktree-sim.sh", "id"], cwd=linked, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
                self.assertEqual(result.stdout.strip(), "NEW-0000-0000-0000-000000000000")
                self.assertIn("stale .simid", result.stderr)
                self.assertEqual((linked / ".simid").read_text().strip(), "NEW-0000-0000-0000-000000000000")
                generated_name = clone_name.read_text().strip()
                self.assertRegex(generated_name, r"^vpwt-feature-collision-[0-9a-f]{8}$")


    def assert_worktree_sim_platform_creates_sim_without_golden_clone(
        self, *, platform, label, runtime, devicetype, devicetype_name, stock_devices,
        extra_separator, prefix, udid, allow_boot,
    ):
        with self.make_repo() as root:
            self.copy_script(root, "worktree-sim.sh")
            (root / ".simid").write_text("GOLDEN-0000-0000-0000-000000000000\n")
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            self.commit_all(root)
            with tempfile.TemporaryDirectory(prefix=f"{root.name}-linked-", dir=root.parent) as linked_tmp:
                linked = Path(linked_tmp)
                subprocess.run(["git", "worktree", "add", "-q", "-b", f"feature/{platform}", str(linked)], cwd=root, check=True)
                (linked / ".simplatform").write_text(f"{platform}\n")
                # The fake repo's golden .simid is committed for fixture simplicity, but the real
                # repo git-ignores simulator ids. Match production behavior so the iPad/iPhone/tvOS
                # platform proves it writes only .simid-<platform> and does not clone the visionOS
                # golden or write the legacy .simid file.
                (linked / ".simid").unlink(missing_ok=True)

                state = root / "xcrun-state"
                create_args = root / "xcrun-create-args"
                fakebin = root / "fakebin"
                fakebin.mkdir()
                # tvOS must not shut down or boot anything while resolving an id; the iOS
                # platforms tolerate it.
                boot_action = "exit 0" if allow_boot else 'echo "unexpected xcrun $*" >&2; exit 2'
                (fakebin / "xcrun").write_text(textwrap.dedent(f"""\
                    #!/usr/bin/env bash
                    set -euo pipefail
                    state={state}
                    create_args={create_args}
                    if [ "$1 $2 $3" = "simctl list devices" ] && [ "${{4:-}}" = "-j" ]; then
                      if [ -f "$state" ]; then
                        extra='{extra_separator}{{"name":"{prefix}-feature-{platform}-created","udid":"{udid}","state":"Shutdown"}}'
                      else
                        extra=''
                      fi
                      printf '{{"devices":{{"{runtime}":[{stock_devices}%s],"com.apple.CoreSimulator.SimRuntime.xrOS-26-5":[{{"name":"Golden","udid":"GOLDEN-0000-0000-0000-000000000000","state":"Shutdown"}}]}}}}\n' "$extra"
                      exit 0
                    fi
                    if [ "$1 $2 $3" = "simctl list runtimes" ] && [ "${{4:-}}" = "-j" ]; then
                      printf '{{"runtimes":[{{"identifier":"{runtime}","version":"27.0","isAvailable":true}}]}}\n'
                      exit 0
                    fi
                    if [ "$1 $2 $3" = "simctl list devicetypes" ] && [ "${{4:-}}" = "-j" ]; then
                      printf '{{"devicetypes":[{{"identifier":"{devicetype}","name":"{devicetype_name}","isAvailable":true}}]}}\n'
                      exit 0
                    fi
                    if [ "$1 $2" = "simctl create" ]; then
                      printf '%s\n' "$@" > "$create_args"
                      printf '%s\n' created > "$state"
                      printf '%s\n' "{udid}"
                      exit 0
                    fi
                    if [ "$1 $2" = "simctl clone" ]; then
                      echo "unexpected golden clone for {label} platform" >&2
                      exit 2
                    fi
                    if [ "$1 $2" = "simctl shutdown" ] || [ "$1 $2" = "simctl boot" ]; then
                      {boot_action}
                    fi
                    echo "unexpected xcrun $*" >&2
                    exit 2
                    """))
                (fakebin / "xcrun").chmod(0o755)
                env = os.environ.copy()
                env["PATH"] = f"{fakebin}:{env['PATH']}"

                result = subprocess.run(["scripts/worktree-sim.sh", "id"], cwd=linked, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
                self.assertEqual(result.stdout.strip(), udid)
                self.assertEqual((linked / f".simid-{platform}").read_text().strip(), udid)
                self.assertFalse((linked / ".simid").exists())
                args = create_args.read_text()
                self.assertIn("simctl\ncreate", args)
                self.assertIn(f"{prefix}-feature-{platform}-", args)
                self.assertIn(devicetype, args)
                self.assertIn(runtime, args)

    def test_worktree_sim_device_platforms_create_sims_without_golden_clone(self):
        cases = (
            dict(
                platform="ipad", label="iPad",
                runtime="com.apple.CoreSimulator.SimRuntime.iOS-27-0",
                devicetype="com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5-12GB",
                devicetype_name="iPad Pro 13-inch (M5)",
                stock_devices='{"name":"iPad Pro 13-inch (M5)","udid":"STOCK-IPAD-0000-0000-000000000000","state":"Shutdown"}',
                extra_separator=",", prefix="ipadwt",
                udid="IPAD-0000-0000-0000-000000000000", allow_boot=True,
            ),
            dict(
                platform="iphone", label="iPhone",
                runtime="com.apple.CoreSimulator.SimRuntime.iOS-27-0",
                devicetype="com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
                devicetype_name="iPhone 17 Pro",
                stock_devices='{"name":"iPhone 17 Pro","udid":"STOCK-IPHONE-0000-0000-000000000000","state":"Shutdown"}',
                extra_separator=",", prefix="iphonewt",
                udid="IPHONE-0000-0000-0000-000000000000", allow_boot=True,
            ),
            dict(
                platform="iphone69", label="6.9-inch iPhone",
                runtime="com.apple.CoreSimulator.SimRuntime.iOS-27-0",
                devicetype="com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max",
                devicetype_name="iPhone 17 Pro Max",
                stock_devices='{"name":"iPhone 17 Pro Max","udid":"STOCK-IPHONE69-0000-0000-000000000000","state":"Shutdown"}',
                extra_separator=",", prefix="iphone69wt",
                udid="IPHONE69-0000-0000-0000-000000000000", allow_boot=True,
            ),
            dict(
                platform="duo", label="iPhone Duo",
                runtime="com.apple.CoreSimulator.SimRuntime.iOS-27-1",
                devicetype="com.apple.CoreSimulator.SimDeviceType.iPhone-Duo",
                devicetype_name="iPhone Duo",
                stock_devices='{"name":"iPhone Duo","udid":"STOCK-DUO-0000-0000-000000000000","state":"Shutdown"}',
                extra_separator=",", prefix="duowt",
                udid="DUO-0000-0000-0000-000000000000", allow_boot=True,
            ),
            dict(
                platform="tvos", label="tvOS",
                runtime="com.apple.CoreSimulator.SimRuntime.tvOS-27-0",
                devicetype="com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K-3rd-generation-4K",
                devicetype_name="Apple TV 4K (3rd generation) (at 4K)",
                stock_devices="", extra_separator="", prefix="tvwt",
                udid="TVOS-0000-0000-0000-000000000000", allow_boot=False,
            ),
        )
        for case in cases:
            with self.subTest(platform=case["platform"]):
                self.assert_worktree_sim_platform_creates_sim_without_golden_clone(**case)

    def test_worktree_sim_duo_never_falls_back_to_slab_iphone(self):
        with self.make_repo() as root:
            self.copy_script(root, "worktree-sim.sh")
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            self.commit_all(root)
            (root / ".simplatform").write_text("duo\n")
            fakebin = root / "fakebin"
            fakebin.mkdir()
            (fakebin / "xcrun").write_text(textwrap.dedent("""\
                #!/usr/bin/env bash
                set -euo pipefail
                if [ "$1 $2 $3" = "simctl list devices" ] && [ "${4:-}" = "-j" ]; then
                  printf '{"devices":{}}\\n'
                  exit 0
                fi
                if [ "$1 $2 $3" = "simctl list runtimes" ] && [ "${4:-}" = "-j" ]; then
                  printf '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","version":"27.0","isAvailable":true}]}\\n'
                  exit 0
                fi
                if [ "$1 $2 $3" = "simctl list devicetypes" ] && [ "${4:-}" = "-j" ]; then
                  printf '{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","name":"iPhone 17 Pro","productFamily":"iPhone","isAvailable":true}]}\\n'
                  exit 0
                fi
                echo "unexpected xcrun $*" >&2
                exit 2
                """))
            (fakebin / "xcrun").chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{fakebin}:{env['PATH']}"

            result = subprocess.run(["scripts/worktree-sim.sh", "id"], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("no available iPhone Duo simulator device type found", result.stderr)
            self.assertFalse((root / ".simid-duo").exists())

    def test_worktree_sim_iphone69_never_falls_back_and_default_iphone_is_unchanged(self):
        script = (REPO / "scripts" / "worktree-sim.sh").read_text()
        default_block = script.split("IPHONE_DEVICE_TYPE_CANDIDATES=(", 1)[1].split(")", 1)[0]
        self.assertNotIn("Pro-Max", default_block)
        self.assertIn("iPhone-18-Pro", default_block.split()[0])
        with self.make_repo() as root:
            self.copy_script(root, "worktree-sim.sh")
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            self.commit_all(root)
            fakebin = root / "fakebin"
            fakebin.mkdir()
            (fakebin / "xcrun").write_text(textwrap.dedent("""\
                #!/usr/bin/env bash
                set -euo pipefail
                if [ "$1 $2 $3" = "simctl list devices" ] && [ "${4:-}" = "-j" ]; then
                  printf '{"devices":{}}\\n'
                  exit 0
                fi
                if [ "$1 $2 $3" = "simctl list runtimes" ] && [ "${4:-}" = "-j" ]; then
                  printf '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","version":"27.0","isAvailable":true}]}\\n'
                  exit 0
                fi
                if [ "$1 $2 $3" = "simctl list devicetypes" ] && [ "${4:-}" = "-j" ]; then
                  printf '{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro","name":"iPhone 17 Pro","isAvailable":true}]}\\n'
                  exit 0
                fi
                echo "unexpected xcrun $*" >&2
                exit 2
                """))
            (fakebin / "xcrun").chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{fakebin}:{env['PATH']}"

            result = subprocess.run(["scripts/worktree-sim.sh", "--platform", "iphone69", "id"], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("no available 6.9-inch iPhone simulator device type found", result.stderr)
            self.assertFalse((root / ".simid-iphone69").exists())

    def test_worktree_sim_tvos_fails_cleanly_without_runtime(self):
        with self.make_repo() as root:
            self.copy_script(root, "worktree-sim.sh")
            (root / "Labstream" / "Existing.swift").write_text("// baseline\n")
            self.commit_all(root)
            (root / ".simplatform").write_text("tvos\n")
            fakebin = root / "fakebin"
            fakebin.mkdir()
            (fakebin / "xcrun").write_text(textwrap.dedent("""\
                #!/usr/bin/env bash
                set -euo pipefail
                if [ "$1 $2 $3" = "simctl list devices" ] && [ "${4:-}" = "-j" ]; then
                  printf '{"devices":{}}\n'
                  exit 0
                fi
                if [ "$1 $2 $3" = "simctl list runtimes" ] && [ "${4:-}" = "-j" ]; then
                  printf '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","version":"27.0","isAvailable":true}]}\n'
                  exit 0
                fi
                echo "unexpected xcrun $*" >&2
                exit 2
                """))
            (fakebin / "xcrun").chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{fakebin}:{env['PATH']}"

            result = subprocess.run(["scripts/worktree-sim.sh", "id"], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("no available tvOS simulator runtime found", result.stderr)
            self.assertFalse((root / ".simid-tvos").exists())

    def test_deploy_masks_device_and_team_ids_by_default(self):
        device = "12345678-1234-1234-1234-123456789ABC"
        team = "TEAMID1234"
        with self.make_repo() as root:
            tmp_root = root
            script = self.copy_deploy_scripts(root, "deploy-to-device.sh")
            home = tmp_root / "home"
            app = root / "build" / "DerivedData-device-visionos" / "Build" / "Products" / "Debug-xros" / "Labstream.app"
            app.mkdir(parents=True)
            fakebin = tmp_root / "fakebin"
            fakebin.mkdir()
            (fakebin / "xcrun").write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -euo pipefail
                if [ "$1 $2 $3" = "devicectl list devices" ]; then
                  printf 'Vision Pro ({device}) available\n'
                  exit 0
                fi
                if [ "$1 $2 $3 $4" = "devicectl device install app" ]; then
                  printf 'installed on {device}\n'
                  exit 0
                fi
                echo "unexpected xcrun $*" >&2
                exit 2
                """))
            (fakebin / "codesign").write_text(f"#!/usr/bin/env bash\nprintf 'TeamIdentifier={team}\\n' >&2\n")
            (fakebin / "xcrun").chmod(0o755)
            (fakebin / "codesign").chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": f"{fakebin}:{env['PATH']}",
                "HOME": str(home),
                "VP_DEVICE_ID": device,
                "VP_DEVELOPMENT_TEAM": team,
            })

            masked = subprocess.run([str(script), "--no-build"], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            combined = masked.stdout + masked.stderr
            self.assertNotIn(device, combined)
            self.assertNotIn(team, combined)
            self.assertIn("1234…9ABC", combined)
            self.assertIn("TEAM…1234", combined)

            verbose = subprocess.run([str(script), "--no-build", "--verbose"], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            verbose_combined = verbose.stdout + verbose.stderr
            self.assertIn(device, verbose_combined)
            self.assertIn(team, verbose_combined)

    def test_headset_evidence_selects_visionos_platform_not_loose_vision_substring(self):
        ipad = "11111111-1111-1111-1111-111111111111"
        headset = "22222222-2222-2222-2222-222222222222"
        with tempfile.TemporaryDirectory() as tmp:
            tmp_root = Path(tmp)
            fakebin = tmp_root / "fakebin"
            fakebin.mkdir()
            fixture = tmp_root / "devices.json"
            fixture.write_text(textwrap.dedent(f"""\
                {{"result":{{"devices":[
                  {{"identifier":"{ipad}",
                    "capabilities":[{{"name":"Provisioning Vision Metadata"}}],
                    "hardwareProperties":{{"platform":"iOS","deviceType":"iPad","marketingName":"iPad Pro"}}}},
                  {{"identifier":"{headset}",
                    "hardwareProperties":{{"platform":"visionOS","deviceType":"realityDevice","marketingName":"Apple Vision Pro"}}}}
                ]}}}}
                """))
            (fakebin / "xcrun").write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -u
                if [ "$1 $2 $3" = "devicectl list devices" ]; then
                  json=''
                  while [ "$#" -gt 0 ]; do
                    if [ "$1" = "--json-output" ]; then json="$2"; break; fi
                    shift
                  done
                  cp {fixture} "$json"
                  exit 0
                fi
                exit 1
                """))
            (fakebin / "xcrun").chmod(0o755)
            out = tmp_root / "headset-evidence-test"
            env = os.environ.copy()
            env["PATH"] = f"{fakebin}:{env['PATH']}"
            subprocess.run(
                [str(REPO / "scripts" / "headset-evidence.sh"), "--out", str(out)],
                cwd=REPO,
                env=env,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=True,
            )
            summary = __import__("json").loads((out / "summary.json").read_text())
            self.assertEqual(summary["device"], headset)

    def test_deploy_build_uses_versioned_xcodebuild_args(self):
        device = "12345678-1234-1234-1234-123456789ABC"
        team = "TEAMID1234"
        with self.make_repo() as root:
            tmp_root = root
            script = self.copy_deploy_scripts(root, "deploy-to-device.sh")
            home = tmp_root / "home"
            app = root / "build" / "DerivedData-device-visionos" / "Build" / "Products" / "Debug-xros" / "Labstream.app"
            fakebin = tmp_root / "fakebin"
            fakebin.mkdir()
            args_file = tmp_root / "xcodebuild-args.txt"
            (fakebin / "xcodebuild").write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -euo pipefail
                printf '%s\n' "$@" > {args_file}
                mkdir -p {app}
                exit 0
                """))
            (fakebin / "xcrun").write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -euo pipefail
                if [ "$1 $2 $3" = "devicectl list devices" ]; then
                  printf 'Vision Pro ({device}) available\n'
                  exit 0
                fi
                if [ "$1 $2 $3 $4" = "devicectl device install app" ]; then
                  printf 'installed on {device}\n'
                  exit 0
                fi
                echo "unexpected xcrun $*" >&2
                exit 2
                """))
            (fakebin / "codesign").write_text(f"#!/usr/bin/env bash\nprintf 'TeamIdentifier={team}\\n' >&2\n")
            for tool in ("xcodebuild", "xcrun", "codesign"):
                (fakebin / tool).chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": f"{fakebin}:{env['PATH']}",
                "HOME": str(home),
                "VP_DEVICE_ID": device,
                "VP_DEVELOPMENT_TEAM": team,
            })

            # Another worktree's/global product must be neither deleted nor installed, and
            # this worktree's DerivedData must be wiped for a clean (no link-skip) build.
            decoy = home / "Library" / "Developer" / "Xcode" / "DerivedData" / "Labstream-OTHER" / "Build" / "Products" / "Debug-xros" / "Labstream.app"
            decoy.mkdir(parents=True)
            dd = root / "build" / "DerivedData-device-visionos"
            stale = dd / "stale-marker"
            stale.parent.mkdir(parents=True)
            stale.write_text("old")
            subprocess.run([str(script)], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            args = args_file.read_text()
            self.assertIn(f"-derivedDataPath\n{dd}\n", args)
            self.assertTrue(decoy.is_dir())
            self.assertFalse(stale.exists())
            self.assertIn("LABSTREAM_BUILD_SLUG=", args)
            self.assertIn("LABSTREAM_BUILD_DATE_UTC=", args)
            self.assertIn("DEVELOPMENT_TEAM=TEAMID1234", args)


    def test_mobile_deploy_masks_device_and_team_ids_by_default(self):
        device = "87654321-4321-4321-4321-CBA987654321"
        team = "TEAMID1234"
        with self.make_repo() as root:
            tmp_root = root
            script = self.copy_deploy_scripts(root, "deploy-mobile-to-device.sh")
            home = tmp_root / "home"
            app = root / "build" / "DerivedData-device-ios" / "Build" / "Products" / "Debug-iphoneos" / "Labstream.app"
            app.mkdir(parents=True)
            fakebin = tmp_root / "fakebin"
            fakebin.mkdir()
            (fakebin / "xcrun").write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -euo pipefail
                if [ "$1 $2 $3" = "devicectl list devices" ]; then
                  printf 'Jonathan iPad ({device}) available\n'
                  exit 0
                fi
                if [ "$1 $2 $3 $4" = "devicectl device install app" ]; then
                  printf 'installed on {device}\n'
                  exit 0
                fi
                echo "unexpected xcrun $*" >&2
                exit 2
                """))
            (fakebin / "codesign").write_text(f"#!/usr/bin/env bash\nprintf 'TeamIdentifier={team}\\n' >&2\n")
            (fakebin / "xcrun").chmod(0o755)
            (fakebin / "codesign").chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": f"{fakebin}:{env['PATH']}",
                "HOME": str(home),
                "IOS_DEVICE_ID": device,
                "IOS_DEVELOPMENT_TEAM": team,
                "IOS_REFRESH_SHORT_DEV_PROFILES": "0",
            })

            masked = subprocess.run([str(script), "--no-build"], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            combined = masked.stdout + masked.stderr
            self.assertNotIn(device, combined)
            self.assertNotIn(team, combined)
            self.assertIn("8765…4321", combined)
            self.assertIn("TEAM…1234", combined)

            verbose = subprocess.run([str(script), "--no-build", "--verbose"], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            verbose_combined = verbose.stdout + verbose.stderr
            self.assertIn(device, verbose_combined)
            self.assertIn(team, verbose_combined)

    def test_mobile_deploy_build_uses_labstreammobile_iphoneos_destination(self):
        device = "87654321-4321-4321-4321-CBA987654321"
        team = "TEAMID1234"
        with self.make_repo() as root:
            tmp_root = root
            script = self.copy_deploy_scripts(root, "deploy-mobile-to-device.sh")
            home = tmp_root / "home"
            app = root / "build" / "DerivedData-device-ios" / "Build" / "Products" / "Debug-iphoneos" / "Labstream.app"
            fakebin = tmp_root / "fakebin"
            fakebin.mkdir()
            args_file = tmp_root / "xcodebuild-args.txt"
            (fakebin / "xcodebuild").write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -euo pipefail
                printf '%s\n' "$@" > {args_file}
                mkdir -p {app}
                exit 0
                """))
            (fakebin / "xcrun").write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -euo pipefail
                if [ "$1 $2 $3" = "devicectl list devices" ]; then
                  printf 'Jonathan iPhone ({device}) available\n'
                  exit 0
                fi
                if [ "$1 $2 $3 $4" = "devicectl device install app" ]; then
                  printf 'installed on {device}\n'
                  exit 0
                fi
                echo "unexpected xcrun $*" >&2
                exit 2
                """))
            (fakebin / "codesign").write_text(f"#!/usr/bin/env bash\nprintf 'TeamIdentifier={team}\\n' >&2\n")
            for tool in ("xcodebuild", "xcrun", "codesign"):
                (fakebin / tool).chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": f"{fakebin}:{env['PATH']}",
                "HOME": str(home),
                "IOS_DEVICE_ID": device,
                "IOS_DEVELOPMENT_TEAM": team,
                "IOS_REFRESH_SHORT_DEV_PROFILES": "0",
            })

            # Another worktree's/global product must be neither deleted nor installed, and
            # this worktree's DerivedData must be wiped for a clean (no link-skip) build.
            decoy = home / "Library" / "Developer" / "Xcode" / "DerivedData" / "Labstream-OTHER" / "Build" / "Products" / "Debug-iphoneos" / "Labstream.app"
            decoy.mkdir(parents=True)
            dd = root / "build" / "DerivedData-device-ios"
            stale = dd / "stale-marker"
            stale.parent.mkdir(parents=True)
            stale.write_text("old")
            subprocess.run([str(script)], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            args = args_file.read_text()
            self.assertIn(f"-derivedDataPath\n{dd}\n", args)
            self.assertTrue(decoy.is_dir())
            self.assertFalse(stale.exists())
            self.assertIn("-scheme\nLabstreamMobile", args)
            self.assertIn(f"platform=iOS,id={device}", args)
            self.assertIn("DEVELOPMENT_TEAM=TEAMID1234", args)
            self.assertIn("LABSTREAM_BUILD_SLUG=", args)
            self.assertIn("LABSTREAM_BUILD_DATE_UTC=", args)

    def _assert_no_build_refuses_foreign_product(self, script_name, kind, device_line, env_prefix, device):
        with self.make_repo() as root:
            script = self.copy_deploy_scripts(root, script_name)
            home = root / "home"
            foreign = home / "Library" / "Developer" / "Xcode" / "DerivedData" / "Labstream-OTHER" / "Build" / "Products" / kind / "Labstream.app"
            foreign.mkdir(parents=True)
            fakebin = root / "fakebin"
            fakebin.mkdir()
            install_log = root / "install.log"
            (fakebin / "xcrun").write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                if [ "$1 $2 $3" = "devicectl list devices" ]; then
                  printf '{device_line} ({device}) available\\n'
                  exit 0
                fi
                if [ "$1 $2 $3 $4" = "devicectl device install app" ]; then
                  printf '%s\\n' "$*" >> {install_log}
                  exit 0
                fi
                exit 2
                """))
            (fakebin / "xcrun").chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": f"{fakebin}:{env['PATH']}",
                "HOME": str(home),
                f"{env_prefix}_DEVICE_ID": device,
                f"{env_prefix}_DEVELOPMENT_TEAM": "TEAMID1234",
                f"{env_prefix}_REFRESH_SHORT_DEV_PROFILES": "0",
            })
            result = subprocess.run([str(script), "--no-build"], cwd=root, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("for this worktree", result.stderr)
            self.assertFalse(install_log.exists())
            self.assertTrue(foreign.is_dir())

    def test_deploy_no_build_never_installs_another_worktrees_product(self):
        self._assert_no_build_refuses_foreign_product(
            "deploy-to-device.sh", "Debug-xros", "Vision Pro", "VP", "12345678-1234-1234-1234-123456789ABC")

    def test_mobile_deploy_no_build_never_installs_another_worktrees_product(self):
        self._assert_no_build_refuses_foreign_product(
            "deploy-mobile-to-device.sh", "Debug-iphoneos", "Jonathan iPhone", "IOS", "87654321-4321-4321-4321-CBA987654321")


if __name__ == "__main__":
    unittest.main()
