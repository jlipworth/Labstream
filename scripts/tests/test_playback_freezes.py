import pathlib
import unittest

from _script_loader import load_script

freezes = load_script("playback_freezes", pathlib.Path(__file__).resolve().parents[1] / "playback-freezes.py")


def log(*rows):
    """(second, name, fields) rows as the app writes them."""
    return [{"timestamp": f"2026-01-01T00:{at // 60:02d}:{at % 60:02d}Z", "category": "Playback", "name": f"playback.{name}",
             "fields": {"process_run_id": "a", **fields}} for at, name, fields in rows]


def status(at, value):
    return (at, "time_control_status", {"status": value})


def ended(at, milliseconds):
    return (at, "stall_watchdog_cancelled", {"waited_ms": milliseconds})


class PlaybackFreezesTests(unittest.TestCase):
    def freezes(self, *rows):
        [run] = freezes.summarize(log(*rows))
        return run["freezes"]

    def test_the_start_is_not_a_freeze_but_later_waits_are(self):
        self.assertEqual(self.freezes(status(0, "waiting"), status(4, "playing"), ended(4, 4000),
                                      status(20, "waiting"), status(26, "playing"), ended(26, 6200),
                                      status(40, "waiting"), status(43, "playing"), ended(43, 2900)),
                         [(20, 6.2), (40, 2.9)])

    def test_waits_after_a_seek_or_a_pause_are_not_freezes(self):
        self.assertEqual(self.freezes(status(0, "playing"), (9, "user_seek", {}), status(9, "waiting"), status(12, "playing"),
                                      ended(12, 3000), status(20, "paused"), (25, "play_requested", {}),
                                      status(25, "waiting"), status(26, "playing"), ended(26, 900)), [])

    def test_a_freeze_that_is_cut_short_still_counts(self):
        for cut in [status(32, "paused"), (32, "startup_deadline_retry", {}), (32, "remote_reopen", {}),
                    (32, "user_seek", {}), (32, "snapshot", {})]:  # After the last one, the log just ends.
            with self.subTest(cut[1]):
                self.assertEqual(self.freezes(status(0, "playing"), status(20, "waiting"), cut), [(20, 12)])

    def test_a_freeze_that_ends_in_a_lower_quality_counts_once(self):
        change = {"from_kbps": 8000, "to_kbps": 4000, "reason": "sustained_stall"}
        self.assertEqual(self.freezes(status(0, "playing"), status(10, "waiting"), (40, "adaptive_bitrate_change", change),
                                      ended(40, 30000), status(41, "waiting"), status(44, "playing"), ended(44, 3000)),
                         [(10, 30)])

    def test_what_followed_an_automatic_change_and_a_launch_that_never_played(self):
        change = {"from_kbps": 4000, "to_kbps": 8000, "reason": "sustained_healthy_playback"}
        [run] = freezes.summarize(log(status(0, "playing"), (10, "adaptive_bitrate_change", change), status(11, "waiting"),
                                      (40, "failure_surfaced", {})))
        self.assertEqual((run["picture"], run["freezes"], run["events"][-1]), (0, [], "40 s: failed, 30 s after the change"))
        [run] = freezes.summarize(log(status(0, "waiting"), (30, "failure_surfaced", {})))
        self.assertEqual((run["picture"], run["freezes"]), (None, []))


if __name__ == "__main__":
    unittest.main()
