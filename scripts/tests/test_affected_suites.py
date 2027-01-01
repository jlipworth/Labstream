import contextlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from _script_loader import load_script

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import affected_suites as affected

matrix = load_script("native_test_matrix", ROOT / "scripts/native-test-matrix.py")
REDUCER = "PMSKit/Sources/PMSKit/Reducer.swift"
STORE = "Labstream/Capabilities/Downloads/Store.swift"
# The shape of #475: no app test names the reducer, only a store method that leads to it.
SOURCES = {
    REDUCER: "public enum Reducer {\n    static func reduce() {}\n}\n\nstruct Unrelated {\n    var a = 1\n}\n",
    STORE: "final class Store {\n    func reconcile() { worker() }\n    private func worker() { Reducer.reduce() }\n"
           "    func rename() {}\n}\nextension String {\n    func retry() { Reducer.reduce() }\n}\n",
    "LabstreamTests/StoreTests.swift":
        "import struct PMSKit.Imported\n@Suite(\"Has { a brace\")\nstruct ReconcileTests {\n"
        "    @Test func a() { makeStore().reconcile() }\n}\n\n"
        "private func makeStore() -> Store { Store() }\n",
    "LabstreamTests/OtherTests.swift":
        "struct RenameTests {\n    @Test func a() { Store().rename() }\n}\n\n"
        "final class TextTests: XCTestCase {\n    func testRetry() { String().retry() } // Reducer\n}\n",
    "LabstreamTests/MacTests.swift":
        "#if os(macOS)\nstruct MacTests {\n    @Test func a() { Reducer.reduce() }\n}\n#endif\n",
}


def everything(*paths):
    return {path: affected.Change(new=SOURCES[path], new_lines=None) for path in paths}


class SelectionTests(unittest.TestCase):
    def pick(self, changes, platform="iOS"):
        return affected.select(SOURCES, changes, platform)

    def test_a_suite_is_found_through_the_method_that_leads_to_the_change(self):
        found = self.pick(everything(REDUCER))
        self.assertEqual(found.suites, ["ReconcileTests"])
        self.assertEqual(found.available, {"ReconcileTests", "RenameTests", "TextTests"})
        self.assertEqual((found.reached, found.unclear), ({REDUCER}, set()))

    def test_only_suites_that_the_platform_compiles_are_picked(self):
        self.assertEqual(self.pick(everything(REDUCER), "macOS").suites, ["MacTests", "ReconcileTests"])

    def test_only_changed_declarations_count(self):
        line = affected.Change(SOURCES[REDUCER], SOURCES[REDUCER], set(), {6})
        self.assertEqual(self.pick({REDUCER: line}).suites, [])

    def test_a_deleted_declaration_still_finds_the_suites_that_use_it(self):
        old = "final class Store {\n}\nstruct Gone {\n    var a = 1\n}\n"
        change = affected.Change(old, "final class Store {\n}\n", {3, 4, 5}, set())
        sources = {**SOURCES, "LabstreamTests/GoneTests.swift": "struct GoneTests {\n @Test func a() { Gone() }\n}\n"}
        self.assertEqual(affected.select(sources, {STORE: change}, "iOS").suites, ["GoneTests"])

    def test_a_stored_property_leads_to_the_change_but_a_local_variable_does_not(self):
        path = "Labstream/Shared/Log.swift"
        for body, expected in (("static let shared = Reducer()\n    func log() { shared.add() }", ["LogTests"]),
                               ("func other() { let log = Reducer() }", [])):
            sources = {**SOURCES, path: f"enum Log {{\n    {body}\n}}\n",
                       "LabstreamTests/LogTests.swift": "struct LogTests {\n @Test func a() { Log.log() }\n}\n"}
            found = affected.select(sources, everything(REDUCER), "iOS").suites
            self.assertEqual([name for name in found if name == "LogTests"], expected)

    def test_each_file_that_reaches_no_suite_is_reported(self):
        unused = "PMSKit/Sources/PMSKit/Unused.swift"
        text = "struct Unused {\n}\n"
        changes = {**everything(REDUCER), unused: affected.Change(new=text, new_lines=None)}
        found = affected.select({**SOURCES, unused: text}, changes, "iOS")
        self.assertEqual((found.suites, found.unclear), (["ReconcileTests"], {unused}))

    def test_a_global_above_a_type_does_not_belong_to_it(self):
        text = "let limit = 1\n@MainActor\nstruct Below {\n}\n"
        self.assertEqual(affected._touched(text, {1}, {"Below"}), (set(), True))
        self.assertEqual(affected._touched(text, {2}, {"Below"}), ({"Below"}, False))

    def test_an_extension_of_a_system_type_is_reported_as_unclear(self):
        change = affected.Change(SOURCES[STORE], SOURCES[STORE], set(), {7})
        found = self.pick({STORE: change})
        self.assertEqual((found.suites, found.unclear), ([], {STORE}))

    def test_a_changed_suite_picks_itself(self):
        self.assertIn("RenameTests", self.pick(everything("LabstreamTests/OtherTests.swift")).suites)

    def test_conditions(self):
        for condition, platform, expected in (
            ("!os(tvOS)", "tvOS", False), ("os(iOS) || os(visionOS)", "iOS", True),
            ("DEBUG && !os(macOS)", "macOS", False), ("canImport(UIKit)", "macOS", None),
            ("!canImport(FoundationNetworking)", "iOS", None), ("compiler(>=6.0)", "iOS", None),
            ("os(tvOS) && !canImport(UIKit)", "iOS", False), ("LABSTREAM_HANGING_TESTS", "macOS", False),
            ("DEBUG && (os(macOS) || SIGNAL_LAB_HOST)", "macOS", True), ("!SIGNAL_LAB_HOST", "iOS", True),
        ):
            with self.subTest(condition=condition):
                self.assertEqual(affected._holds(condition, platform), expected)
        text = "#if os(macOS)\na\n#elseif os(iOS)\nb\n#else\nc\n#endif\nd"
        self.assertEqual(affected.for_platform(text, "iOS").split(), ["b", "d"])
        self.assertEqual(affected.for_platform(text, "tvOS").split(), ["c", "d"])
        unknown = "#if canImport(A)\na\n#elseif os(iOS)\nb\n#else\nc\n#endif"
        self.assertEqual(affected.for_platform(unknown, "iOS").split(), ["a", "b"])

    def test_the_real_sources_are_read_completely(self):
        """A brace that is matched wrongly would hide every declaration after it."""
        sources = affected.read_sources(ROOT)
        for path, text in sources.items():
            code = affected.without_literals(text)
            self.assertEqual(code.count("{"), code.count("}"), path)
        found = affected.suites({path: affected.compiled(text, "macOS") for path, text in sources.items()})
        self.assertIn("DownloadStorePersistenceTests", found)
        project = (ROOT / "Labstream.xcodeproj/project.pbxproj").read_text()
        excluded = affected.excluded_tests(project, "LabstreamTVTests")
        self.assertIn("LabstreamTests/DownloadStorePersistenceTests.swift", excluded)
        self.assertLessEqual(excluded, sources.keys())

    def test_git_changes_cover_edits_deletions_and_new_files(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)

            def git(*args):
                subprocess.run(["git", "-c", "user.email=a@example.invalid", "-c", "user.name=A", *args],
                               cwd=repo, check=True, capture_output=True)
            for path, text in SOURCES.items():
                (repo / path).parent.mkdir(parents=True, exist_ok=True)
                (repo / path).write_text(text)
            git("init", "-q", "-b", "main")
            git("add", ".")
            git("commit", "-qm", "base")
            (repo / REDUCER).write_text(SOURCES[REDUCER].replace("reduce() {}", "reduce() { }"))
            (repo / STORE).unlink()
            git("commit", "-qam", "change")
            changes = affected.read_changes(repo, "HEAD^", "HEAD")
            self.assertEqual(changes.keys(), {REDUCER, STORE})
            self.assertEqual((changes[REDUCER].old_lines, changes[REDUCER].new_lines), ({2}, {2}))
            self.assertEqual((changes[STORE].old_lines, changes[STORE].new_lines), (set(range(1, 9)), set()))
            (repo / "Labstream/New.swift").write_text("struct New {}\n")
            self.assertIn("Labstream/New.swift", affected.read_changes(repo, "HEAD", None))


class EarlyCheckTests(unittest.TestCase):
    def plan(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(matrix.main(["affected", *args]), 0)
        return out.getvalue()

    def check(self, *args):
        return json.loads(self.plan("--format", "json", *args))["early_check"]

    def test_the_mac_lane_covers_what_it_can_and_the_full_lanes_stay(self):
        path = "PMSKit/Sources/PMSKit/Downloads/DownloadLifecycleReducer.swift"
        plan = json.loads(self.plan("--format", "json", "--changed-file", path))
        self.assertTrue({"macos-hosted", "mobile-hosted"} <= {lane["name"] for lane in plan["lanes"]})
        first = plan["early_check"]["runs"][0]
        self.assertEqual(first["lane"], "macos-hosted")
        # Both suites went stale after #475 and were only found by the full run.
        self.assertLessEqual({"DownloadLifecycleStoreTests", "DownloadStorePersistenceTests"}, set(first["suites"]))
        self.assertEqual(first["command"][:5],
                         ["scripts/native-test-matrix.py", "full", "--run", "--lane", "macos-hosted"])

    def test_a_suite_the_mac_lane_did_not_pick_is_left_for_a_simulator_lane(self):
        # The iOS half of this suite uses a layout that the Mac app doesn't compile.
        check = self.check("--changed-file", "Labstream/Shared/Player/PlayerChromeComponents.swift")
        lanes = {run["lane"]: run for run in check["runs"]}
        self.assertNotIn("PlaybackTransportStatusStateTests", lanes["macos-hosted"]["suites"])
        self.assertIn("PlaybackTransportStatusStateTests", lanes["mobile-hosted"]["suites"])
        self.assertIn("--iphone-sim-id", lanes["mobile-hosted"]["command"])

    def test_too_many_suites_name_the_full_lane(self):
        run = self.check("--changed-file", "LabstreamTests/TestSupport.swift")["runs"][0]
        self.assertTrue(run["too_many"])
        self.assertNotIn("command", run)
        self.assertIn("run macos-hosted in full", self.plan("--changed-file", "LabstreamTests/TestSupport.swift"))

    def test_files_that_cannot_be_traced_name_the_full_lanes(self):
        text = self.plan("--changed-file", "Config/Example.xcconfig")
        self.assertIn("no hosted suite was found", text)
        self.assertIn("no suite found, only the full lanes cover it: Config/Example.xcconfig", text)
        self.assertNotIn("early check", self.plan("--changed-file", "docs/README.md"))


class SuiteRunTests(unittest.TestCase):
    def run_suites(self, nodes, *args, code=0):
        result = subprocess.CompletedProcess([], 0, json.dumps({"testNodes": nodes}), "")
        errors = io.StringIO()
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stderr(errors), \
                contextlib.redirect_stdout(io.StringIO()), \
                mock.patch.object(matrix, "run_command", return_value=code) as ran, \
                mock.patch.object(matrix.subprocess, "run", return_value=result):
            status = matrix.main(["full", "--output-dir", directory, "--run", "--lane", "macos-hosted", *args])
        return status, errors.getvalue(), ran.call_args.args[0] if ran.called else None

    @staticmethod
    def case(name, result="Passed"):
        return {"nodeType": "Test Suite", "children": [
            {"nodeType": "Test Case", "nodeIdentifier": name, "result": result}]}

    def test_only_the_named_suites_run_through_the_wrapper(self):
        status, _, command = self.run_suites([self.case("MovieVersionCollapserTests/a()")],
                                             "--suite", "MovieVersionCollapserTests")
        self.assertEqual(status, 0)
        self.assertEqual(command[0], "scripts/xcodebuild-versioned.sh")
        self.assertEqual([part for part in command if part.startswith("-only-testing:")],
                         ["-only-testing:LabstreamMacTests/MovieVersionCollapserTests"])
        self.assertIn("test", command)

    def test_a_filter_that_selects_nothing_fails(self):
        wanted = ("--suite", "MovieVersionCollapserTests", "--suite", "PlexStartRequestTests")
        for nodes in ([], [self.case("MovieVersionCollapserTests/a()")],
                      [self.case("MovieVersionCollapserTests/a()"), self.case("PlexStartRequestTests/a()", "Skipped")]):
            status, errors, _ = self.run_suites(nodes, *wanted)
            self.assertEqual(status, 1)
            self.assertIn("PlexStartRequestTests", errors)

    def test_a_failed_run_keeps_its_exit_code(self):
        self.assertEqual(self.run_suites([], "--suite", "MovieVersionCollapserTests", code=65)[0], 65)

    def test_an_unknown_or_uncompiled_suite_never_starts_a_run(self):
        for name in ("NoSuchTests", "CinemaAppRoutingTests", "DebugPlexBrowseProbeTests", "TestLimitXCTestHang"):
            status, errors, command = self.run_suites([], "--suite", name)
            self.assertEqual((status, command), (2, None))
            self.assertIn(name, errors)

    def test_suites_need_a_hosted_lane_and_a_run(self):
        for args in (["full", "--suite", "A"], ["full", "--run", "--lane", "macos-build", "--suite", "A"]):
            with contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(matrix.main(args), 2)


if __name__ == "__main__":
    unittest.main()
