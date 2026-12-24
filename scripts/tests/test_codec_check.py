import contextlib
import io
import itertools
import json
import math
import pathlib
import re
import sys
import tempfile
import unittest
from unittest import mock

from _script_loader import load_script

SCRIPTS = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import codec_media as media  # noqa: E402

check = load_script("codec_check", SCRIPTS / "codec-check.py")
COLOURS = [tuple(230 if c in check.HIGH[name] else 20 for c in range(3)) for name in check.BARS]


def frame(seconds: float = 5, colours=COLOURS, width: int = 320, height: int = 260):
    """A window with the 16:9 test pattern centred in it, as `bitmap` returns it."""
    top, tall, pixels = (height - width * 9 // 16) // 2, width * 9 // 16, []
    mark = (width - 12) * seconds / media.SECONDS
    for row in range(height):
        y = (row - top) / tall
        for column in range(width):
            if not 0 <= y < 1:
                pixels.append((0, 0, 0))
            elif 0.68 <= y < 0.78:
                pixels.append((255,) * 3 if mark <= column < mark + 12 else (0, 0, 0))
            else:
                pixels.append(colours[min(5, int(column / width * 6))])
    return width, height, pixels


def tone(*hertz: float, volume: float = 0.2, seconds: float = 0.25):
    return tuple(sum(volume * math.sin(2 * math.pi * h * n / 48000) for h in hertz) for n in range(int(48000 * seconds)))


class PictureTests(unittest.TestCase):
    BLACK = (320, 260, [(0, 0, 0)] * (320 * 260))

    def judge(self, first, second, pattern=True, clocks=(5, 7)):
        with mock.patch.object(check, "bitmap", side_effect=[first, second]):
            return check.picture(pathlib.Path("a"), pathlib.Path("b"), pattern, clocks)

    def test_moving_pattern_in_step_with_the_clock_passes(self):
        self.assertEqual(self.judge(frame(5), frame(7)), "ok")

    def test_time_mark_is_read_to_a_fraction_of_a_second(self):
        for seconds in (0, 4.5, 16, 29):
            self.assertAlmostEqual(check.mark_seconds(frame(seconds)), seconds, delta=0.2)

    def test_black_picture_fails_even_without_a_known_pattern(self):
        self.assertEqual(self.judge(self.BLACK, self.BLACK), "black")
        self.assertEqual(self.judge(self.BLACK, self.BLACK, pattern=False), "black")

    def test_second_picture_going_black_fails(self):
        self.assertEqual(self.judge(frame(5), self.BLACK), "black")

    def test_same_frame_twice_is_frozen(self):
        self.assertEqual(self.judge(frame(5), frame(5)), "frozen")

    def test_picture_left_behind_by_a_seek_fails(self):
        self.assertEqual(self.judge(frame(5), frame(6.5), clocks=(5, 17)), "out of step with the player clock")

    def test_dolby_vision_shown_without_its_colours_fails(self):
        tinted = [(20, 230, 20), (120, 20, 200)] * 3
        self.assertIn("wrong colours", self.judge(frame(5, tinted), frame(7, tinted)))


class SoundTests(unittest.TestCase):
    def setUp(self):
        self.right = [tone(h) for h in media.TONES[:6]]

    def test_each_channel_carrying_its_tone_passes(self):
        self.assertEqual(check.sound(self.right, [], "5.1(side)"), "ok")

    def test_swapped_channels_fail(self):
        swapped = [self.right[n] for n in (2, 1, 0, 3, 4, 5)]
        self.assertEqual(check.sound(swapped, [], "5.1(side)"), "wrong: channel 1, channel 3")

    def test_silent_channel_fails(self):
        self.right[4] = (0.0,) * len(self.right[4])
        self.assertEqual(check.sound(self.right, [], "5.1(side)"), "wrong: channel 5")

    def test_stereo_mix_may_lose_only_the_subwoofer(self):
        mix = [tone(300, 500, 600, volume=0.06), tone(400, 500, 700, volume=0.06)]
        self.assertEqual(check.sound(mix, [], "5.1(side)"), "ok")
        self.assertEqual(check.sound([mix[0], mix[0]], [], "5.1(side)"), "wrong: 400 Hz missing, 700 Hz missing")

    def test_sample_is_compared_with_its_source(self):
        quiet = [tone(300, volume=0.02), *self.right[1:]]
        self.assertEqual(check.sound(self.right, self.right, None), "ok")
        self.assertEqual(check.sound(quiet, self.right, None), "wrong: channel 1 level")

    def test_missing_audio_fails(self):
        self.assertEqual(check.sound([], [], "stereo"), "no audio")


class RecorderTests(unittest.TestCase):
    def test_stream_follows_the_playlist_and_not_the_arrival_order(self):
        recorder = check.Recorder(1)
        self.addCleanup(recorder.server_close)
        self.addCleanup(recorder.shutdown)
        recorder.record("/v/2.m4s?t=1", 200, "video/mp4", b"two")
        recorder.record("/v/1.m4s?t=1", 200, "video/mp4", b"one")
        recorder.record("/v/init.mp4?t=1", 200, "video/mp4", b"\0\0\0\x18ftypinit")
        recorder.record("/v/main.m3u8", 200, "application/x-mpegurl",
                        b'#EXTM3U\n#EXT-X-MAP:URI="init.mp4?t=1"\n#EXTINF:3,\n1.m4s?t=1\n#EXTINF:3,\n2.m4s?t=1\n#EXTINF:3,\n3.m4s?t=1\n')
        self.assertEqual(recorder.stream(), (b"\0\0\0\x18ftypinitonetwo", "mp4"))
        self.assertFalse(recorder.direct)

    def test_byte_ranges_of_the_file_count_as_direct(self):
        recorder = check.Recorder(1)
        self.addCleanup(recorder.server_close)
        self.addCleanup(recorder.shutdown)
        recorder.record("/library/parts/1/2/file.mp4?X-Plex-Token=t", 206, "video/mp4", b"")
        self.assertEqual((recorder.stream()[0], recorder.direct), (b"", {"/library/parts/1/2/file.mp4"}))


class SkipTests(unittest.TestCase):
    """Skip from 5 seconds with a clock that runs one second per read. A clock of None is hidden."""

    def skip(self, clocks, playing=True):
        reads, now = iter([5, *clocks]), itertools.count()
        app = mock.Mock(lines=lambda: ["playback.surface"] if playing else [], ui=mock.Mock(return_value={"status": "passed"}))
        with mock.patch.object(check, "clock", side_effect=lambda lines: next(reads)), \
                mock.patch.object(check.time, "monotonic", side_effect=lambda: next(now)), mock.patch.object(check.time, "sleep"):
            return check.skip_ahead(app, pathlib.Path("a"))

    def test_total_time_is_not_taken_for_the_clock(self):
        self.assertEqual(check.clock(["AXStaticText AXValue=0:07", "AXStaticText AXValue=0:30"]), 7)
        self.assertIsNone(check.clock(["AXStaticText AXValue=0:30"]))

    def test_hidden_clock_is_brought_back(self):
        self.assertEqual(self.skip([15, None, None, 18]), ("ok", 18.5))

    def test_clock_that_stays_put_is_stuck(self):
        self.assertEqual(self.skip([5] * 30)[0], "stuck")

    def test_player_that_closes_itself_mid_clip_ended_early(self):
        self.assertEqual(self.skip([15, 16, None], playing=False)[0], "ended early")

    def test_player_that_closes_at_the_real_end_did_not_end_early(self):
        with mock.patch.object(check.time, "monotonic", return_value=100):
            self.assertTrue(check.ended_early(98, 16))
            self.assertFalse(check.ended_early(88, 16))

    def test_error_after_a_skip_is_reported_as_one(self):
        app = mock.Mock(lines=lambda: ["playback.surface", "Playback failed"], ui=mock.Mock(return_value={"status": "passed"}))
        self.assertEqual(check.skip_ahead(app, pathlib.Path("a"))[0], "playback failed")

    def test_clock_first_seen_as_the_clip_ends_is_not_stuck(self):
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaises(check.CheckFailed):
                check.stuck([(30, 29), (31, 29)], pathlib.Path(folder))
            self.assertEqual(check.stuck([(0, 3), (20, 3)], pathlib.Path(folder))[:5], "stuck")

    def test_unreadable_clock_or_ended_clip_is_not_a_playback_failure(self):
        for playing, reason in ((True, "could not be read"), (False, "clip ended")):
            with self.assertRaisesRegex(check.CheckFailed, reason):
                self.skip([None] * 30, playing)


class ReportTests(unittest.TestCase):
    def report(self, found, expected):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            return check.report({"emby": {"hevc-hev1": found}}, {"emby": {"hevc-hev1": expected}}), output.getvalue()

    def test_known_problem_passes_until_it_changes(self):
        known = {"picture": "black", "problem": "#658"}
        self.assertEqual(self.report({"picture": "black"}, known)[0], 0)
        status, output = self.report({"picture": "ok"}, known)
        self.assertEqual(status, 1)
        self.assertIn("black -> ok", output)

    def test_a_problem_that_varies_accepts_only_the_outcomes_seen(self):
        known = {"seek": ["ok", "frozen"], "problem": "#658"}
        self.assertEqual(self.report({"seek": "ok"}, known)[0], 0)
        self.assertEqual(self.report({"seek": "frozen"}, known)[0], 0)
        self.assertEqual(self.report({"seek": "black"}, known)[0], 1)

    def test_unrecorded_result_fails(self):
        self.assertEqual(self.report({"picture": "ok"}, {})[0], 1)


class ClipTests(unittest.TestCase):
    def test_length_is_measured_for_picture_and_sound_separately(self):
        packets = [{"codec_type": "video", "dts_time": str(1.4 + n), "duration_time": "1"} for n in range(19)]
        packets += [{"codec_type": "audio", "pts_time": str(1.4 + n), "duration_time": "1"} for n in range(30)]
        self.assertEqual({k: round(v) for k, v in media.lengths({"packets": packets}).items()}, {"video": 19, "audio": 30})

    def test_clips_have_unique_ids_and_titles_without_codec_words(self):
        self.assertEqual(len({clip.id for clip in media.CLIPS}), len(media.CLIPS))
        titles = [media.title(clip) for clip in media.CLIPS]
        self.assertEqual(len(set(titles)), len(titles))
        self.assertTrue(all(re.fullmatch(r"(Clip|Song) \d\d", title) for title in titles), titles)

    def test_every_recorded_result_belongs_to_a_clip_and_problems_are_explained(self):
        if not check.EXPECTED.exists():
            self.skipTest("nothing recorded yet")
        names = {clip.id for clip in media.CLIPS}
        for backend, results in json.loads(check.EXPECTED.read_text()).items():
            self.assertIn(backend, check.BACKENDS)
            self.assertLessEqual(results.keys(), names)
            for clip, result in results.items():
                good = result["delivery"].split(":")[0] not in ("refused", "blocked", "stuck") and all(
                    result.get(key, "ok") in ("ok", "original file") for key in ("picture", "seek", "sound"))
                self.assertTrue(good or result.get("problem"), f"{backend} {clip} needs a `problem` note")


if __name__ == "__main__":
    unittest.main()
