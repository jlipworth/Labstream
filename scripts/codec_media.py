#!/usr/bin/env python3
"""One short clip per video, film-audio and music format that real libraries use (#658).

    scripts/codec_media.py             build and verify every clip, then print the folder
    scripts/codec_media.py --list      print the clips without building

Nothing large is in the repository. Each machine generates the clips with pinned tools and downloads
a few samples (1.7 MB) for formats that have no free encoder. The samples state no licence, so they
are fetched from their original URL, checked by SHA-256 and never committed or republished.

Every output is probed before use, because FFmpeg can silently write something else: it writes 5.1
when asked for 7.1 E-AC-3 or TrueHD, and it can drop Dolby Vision or HDR10+ metadata. Generated
pictures carry colour bars, the clip name and a running clock. Generated audio has a different tone
in each channel. scripts/codec-check.py plays the clips.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import hashlib
import io
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path

from cache_lock import lock

CACHE = Path(os.environ.get("LABSTREAM_FIXTURE_CACHE", "~/.cache/labstream/fixture-servers")).expanduser() / "codecs"
# The Jellyfin image from scripts/fixture-servers.py, used only for its FFmpeg.
FFMPEG_IMAGE = "jellyfin/jellyfin:12.4@sha256:fea863d0cd9ec445985d9c75fc6ed64e38a1d2766cf0c250a33d553f4fc1b771"
MUX_DOCKERFILE = """FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends mkvtoolnix && rm -rf /var/lib/apt/lists/*
"""
MUX_IMAGE = "labstream-codec-mux:" + hashlib.sha256(MUX_DOCKERFILE.encode()).hexdigest()[:12]
GITHUB = "https://github.com/quietvoid"
# (URL, SHA-256) per container architecture.
TOOLS = {
    "dovi_tool": {
        "arm64": (f"{GITHUB}/dovi_tool/releases/download/2.3.5/dovi_tool-2.3.5-aarch64-unknown-linux-musl.tar.gz",
                  "92fa633f804045d0eba29c0fa6353b034c6920c22a52a13bf836d3b73146ecfc"),
        "amd64": (f"{GITHUB}/dovi_tool/releases/download/2.3.5/dovi_tool-2.3.5-x86_64-unknown-linux-musl.tar.gz",
                  "4b4aec111b84c2784a39468d5c23261a54c3acd33dd6a46bcc1572bc46318f87")},
    "hdr10plus_tool": {
        "arm64": (f"{GITHUB}/hdr10plus_tool/releases/download/1.7.2/hdr10plus_tool-1.7.2-aarch64-unknown-linux-musl.tar.gz",
                  "5fb90607cd94296640f1fc2355207b8107b67baac96d37481423d08a9fce437d"),
        "amd64": (f"{GITHUB}/hdr10plus_tool/releases/download/1.7.2/hdr10plus_tool-1.7.2-x86_64-unknown-linux-musl.tar.gz",
                  "06385f37a639d61ba21d4be3150c863846933bc3b58110e094d8fc8f1c2249f2")},
}
FATE = "https://fate-suite.ffmpeg.org/"
SAMPLES = {
    "eac3-atmos.eac3": ("eac3/the_great_wall_7.1.eac3", "d698981ddc1c10e65d234dd6a02ff2b0f4c88787595c9d3e5adf7f097f2c9e50"),
    "truehd-atmos.thd": ("truehd/atmos.thd", "020c9b9e67f80de105663af191740f8b60f550107c9f765b632f4cd5efb1c6ab"),
    "ma51.dtshd": ("dts/dcadec-suite/xll_51_24_48_768.dtshd", "c0830af121ec78a8271d008999cc54b99843f17b9b33203bb9adbcbc3271d0a9"),
    "ma71.dtshd": ("dts/dcadec-suite/xll_71_24_48_768_0.dtshd", "8d380d1323a6fff90a8885d65697217b1bbc4f2c027e30af870fa0dfa50f8eb3"),
    "hra51.dtshd": ("dts/dcadec-suite/xbr_51_24_48_3840.dtshd", "72af29c81314deeab71cd798f38fde136a01f72a1d6c57d981278c82fe1d3f27"),
    "dtsx.dts": ("dts/dtsx_7.1.4_24bit.dts", "f3b5ac8a758fbf341805d00878a91507c4c663f9466a1bb56a5a3a93813da517"),
    "vc1.vc1": ("vc1/SA20021.vc1", "99098ebb84a71b3a62d48988d79169843d73dbfd12c620961ab5f1973a9f1b05"),
    "dv7.mp4": ("mov/dovi-p7.mp4", "7e4b69c90f8b1ec8a284d2610ab465fded5751f34a50e56129bcf152d8943c79"),
}
SECONDS, RATE = 30, 24
FRAMES = SECONDS * RATE
JOBS = 6
CPU_SHARE = 0.5  # Leave the rest of the machine usable while generating.

# MARK: recipes. Each is a shell script. $FF is FFmpeg, and the output goes to `out.<ext>`.

FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
PQ = "setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv"
HLG = "setparams=color_primaries=bt2020:color_trc=arib-std-b67:colorspace=bt2020nc:range=tv"
X264 = "-c:v libx264 -preset veryfast -crf 28 -g 48"
X265 = "-c:v libx265 -preset veryfast -crf 30 -g 48"
QUIET = "log-level=error"
HDR10 = (f"{QUIET}:hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:"
         "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400")
HLGX = f"{QUIET}:repeat-headers=1:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc"
AAC = "-c:a aac -b:a 128k"
SMALL = "640x360"
# One tone per channel. Channel 4 is the subwoofer in 5.1 and 7.1, and encoders remove its higher tones.
TONES = (300, 400, 500, 60, 600, 700, 800, 900)
CHANNELS = {"stereo": 2, "5.1": 6, "5.1(side)": 6}


def picture(title: str, pix: str = "yuv420p", size: str = "1280x720", rate: int = RATE, extra: str = "") -> str:
    height = int(size.split("x")[1])
    text = (f"drawtext=fontfile={FONT}:text='{title}':fontsize={height // 12}:fontcolor=white:box=1:boxcolor=black:"
            f"x=(w-tw)/2:y=h*0.36,drawtext=fontfile={FONT}:text='%{{pts\\:hms}}':fontsize={height // 8}:"
            "fontcolor=white:box=1:boxcolor=black:x=(w-tw)/2:y=h*0.5,"
            # A white mark that crosses a black strip once, so a screenshot gives the time of the frame.
            # It is above the player's controls, which cover the lowest tenth.
            f"drawbox=x=0:y=ih*0.68:w=iw:h=ih*0.1:color=black:t=fill,drawtext=fontfile={FONT}:text=H:fontsize={height // 12}:"
            f"fontcolor=white:box=1:boxcolor=white:x=(w-tw)*t/{SECONDS}:y=h*0.68+(h*0.1-th)/2")
    chain = ",".join(filter(None, [f"testsrc2=s={size}:r={rate}:d={SECONDS}", text, f"format={pix}", extra]))
    return f'-f lavfi -i "{chain}"'


def tones(layout: str = "stereo") -> str:
    voices = "|".join(f"0.1*sin({hertz}*2*PI*t)" for hertz in TONES[:CHANNELS[layout]])
    return f"-f lavfi -i \"aevalsrc='{voices}':c={layout}:s=48000:d={SECONDS}\""


def film(title: str, video: str, extension: str, pix: str = "yuv420p", audio: str = AAC, output: str = "", **options) -> str:
    return f"$FF {picture(title, pix, **options)} {tones()} {video} {audio} {output} out.{extension}"


def sound(title: str, layout: str, audio: str, extension: str) -> str:
    return f"$FF {picture(title, size=SMALL)} {tones(layout)} {X264} {audio} out.{extension}"


def looped(title: str, sample: str, name: str, repeats: int, unpack: bool = False) -> str:
    """Repeat a very short sample. A .dtshd file has its own container, so joining needs the raw stream."""
    first = f"$FF -i /samples/{sample} -c copy -f dts one.dts" if unpack else f"cp /samples/{sample} one.{name}"
    return (f"{first}\nfor i in $(seq {repeats}); do cat one.*; done > all.{name}\n"
            f"$FF {picture(title, size=SMALL)} -i all.{name} -map 0:v -map 1:a {X264} -c:a copy -t {SECONDS} out.mkv")


SIDE_AUDIO = f"$FF {tones()} {AAC} audio.mka"


def dovi_config(length: int = FRAMES) -> str:
    return json.dumps({
        "cm_version": "V40", "length": length,
        "level5": {f"active_area_{side}_offset": 0 for side in ("left", "right", "top", "bottom")},
        "level6": {"max_display_mastering_luminance": 1000, "min_display_mastering_luminance": 1,
                   "max_content_light_level": 1000, "max_frame_average_light_level": 400},
        "default_metadata_blocks": [{"Level1": {"min_pq": 0, "max_pq": 3079, "avg_pq": 1229}}]})


def hdr10plus_metadata() -> str:
    scene = {
        "BezierCurveData": {"Anchors": [102, 205, 307, 410, 512, 614, 717, 819, 922], "KneePointX": 0, "KneePointY": 0},
        "LuminanceParameters": {
            "AverageRGB": 1200, "MaxScl": [10000, 10000, 10000],
            "LuminanceDistributions": {"DistributionIndex": [1, 5, 10, 25, 50, 75, 90, 95, 99],
                                       "DistributionValues": [10, 100, 95, 200, 600, 1500, 3000, 5000, 9000]}},
        "NumberOfWindows": 1, "TargetedSystemDisplayMaximumLuminance": 400, "SceneId": 0}
    frames = [scene | {"SceneFrameIndex": n, "SequenceFrameIndex": n} for n in range(FRAMES)]
    return json.dumps({"JSONInfo": {"HDR10plusProfile": "B", "Version": "1.0"}, "SceneInfo": frames,
                       "SceneInfoSummary": {"SceneFirstFrameIndex": [0], "SceneFrameNumbers": [FRAMES]},
                       "ToolInfo": {"Tool": "labstream", "Version": "1"}})


def dv5_lut(size: int = 33) -> str:
    """A 3D LUT from BT.709 RGB to the IPT picture that Dolby Vision 5 stores.

    Profile 5 has no ordinary fallback picture, so a player that ignores its metadata shows swapped
    colours. The matrices are the ones dovi_tool writes into profile 5 metadata.
    """
    def inverse(m):
        (a, b, c), (d, e, f), (g, h, i) = m
        det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        return [[(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
                [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
                [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det]]

    def times(m, v):
        return [sum(x * y for x, y in zip(row, v)) for row in m]

    def product(m, n):
        return [[sum(m[r][k] * n[k][c] for k in range(3)) for c in range(3)] for r in range(3)]

    def pq(x):
        power = max(x, 0) ** (2610 / 16384)
        return ((3424 / 4096 + 2413 / 128 * power) / (1 + 2392 / 128 * power)) ** (2523 / 32)

    to_ipt = inverse([[8192 / 8192, 799 / 8192, 1681 / 8192], [1, -933 / 8192, 1091 / 8192], [1, 267 / 8192, -5545 / 8192]])
    crosstalk = [[17081 / 16384 if r == c else -349 / 16384 for c in range(3)] for r in range(3)]
    lms_to_rgb = [[3.06441879, -2.16597676, 0.10155818], [-0.65612108, 1.78554118, -0.12943749], [0.01736321, -0.04725154, 1.03004253]]
    to_lms = product(inverse(product(lms_to_rgb, crosstalk)), [[.6274, .3293, .0433], [.0691, .9195, .0114], [.0164, .0880, .8956]])
    rows = [f"LUT_3D_SIZE {size}"]
    for blue in range(size):
        for green in range(size):
            for red in range(size):
                light = [(c / (size - 1)) ** 2.2 * 203 / 10000 for c in (red, green, blue)]
                i, p, t = times(to_ipt, [pq(x) for x in times(to_lms, light)])
                rows.append(" ".join(f"{min(max(x, 0), 1):.6f}" for x in (i, p + 0.5, t + 0.5)))
    return "\n".join(rows) + "\n"


def layered(title: str, dovi: str = "", plus: bool = False, base: str = HDR10, tags: str = PQ) -> str:
    """HEVC with Dolby Vision and/or HDR10+ metadata injected after encoding. mkvmerge adds the container."""
    steps = [f"$FF {picture(title, 'yuv420p10le', extra=tags)} {X265} -x265-params \"{base}\" base.hevc", SIDE_AUDIO, "mv base.hevc out.hevc"]
    if plus:
        steps.append("hdr10plus_tool inject -i out.hevc -j /work/hdr10plus.json -o plus.hevc\nmv plus.hevc out.hevc")
    if dovi:
        steps.append(f"dovi_tool generate -j /work/dovi.json -p {dovi} -o rpu.bin\n"
                     "dovi_tool inject-rpu -i out.hevc --rpu-in rpu.bin -o dv.hevc\nmv dv.hevc out.hevc")
    return "\n".join(steps)


def dual_layer(title: str, plus: bool = False) -> str:
    """Dolby Vision 7. dovi_tool cannot generate its metadata, so a sample's first frame is reused.
    The enhancement layer is plain grey (MEL), which leaves the base picture unchanged."""
    return "\n".join([
        "$FF -i /samples/dv7.mp4 -map 0:1 -c copy -bsf:v hevc_mp4toannexb sample.hevc",
        "dovi_tool -m 1 extract-rpu sample.hevc -o mel.bin",
        "frames=$(dovi_tool info -i mel.bin -s | grep -i frames | grep -oE '[0-9]+' | head -1)",
        f"echo \"{{\\\"duplicate\\\":[{{\\\"source\\\":0,\\\"offset\\\":$frames,\\\"length\\\":$(({FRAMES}-frames))}}]}}\" > more.json",
        "dovi_tool editor -i mel.bin -j more.json -o rpu.bin",
        layered(title, plus=plus),
        f"$FF -f lavfi -i color=gray:s=640x360:r={RATE}:d={SECONDS},format=yuv420p10le {X265} -x265-params {QUIET}:repeat-headers=1 grey.hevc",
        "dovi_tool inject-rpu -i grey.hevc --rpu-in rpu.bin -o el.hevc",
        "dovi_tool mux --bl out.hevc --el el.hevc -o dual.hevc", "mv dual.hevc out.hevc"])


def tagged(tag: str) -> str:
    return film(f"HEVC tagged {tag}", f"{X265} -x265-params {QUIET} -tag:v {tag}", "mp4", output="-movflags +faststart")


DV5 = "\n".join([
    f"$FF {picture('Dolby Vision 5', 'gbrp10le', extra='lut3d=/work/dv5.cube,mergeplanes=0x020001:yuv444p10le,format=yuv420p10le,setparams=range=pc')} "
    f"{X265} -x265-params {QUIET}:repeat-headers=1:range=full base.hevc",
    SIDE_AUDIO, "dovi_tool generate -j /work/dovi.json -p 5 -o rpu.bin",
    "dovi_tool inject-rpu -i base.hevc --rpu-in rpu.bin -o out.hevc"])


@dataclass(frozen=True)
class Clip:
    id: str
    group: str  # video, audio or music
    name: str
    script: str
    extension: str
    expect: dict = field(hash=False)  # What ffprobe must report. See `facts`.
    source: str = "out.mkv"  # What mkvmerge reads, for MKV clips. Empty keeps FFmpeg's file.
    mux: str = ""
    samples: tuple[str, ...] = ()
    generated: bool = True  # False when the picture or sound comes from a sample, so has no known pattern.
    layout: str = "stereo"
    macos: str = ""  # An afconvert format, for clips that only macOS can encode.


HEVC, HEVC10 = {"codec": "hevc", "profile": "Main"}, {"codec": "hevc", "profile": "Main 10"}
RAW: dict = {"source": "out.hevc audio.mka", "mux": f"--default-duration 0:{RATE}fps"}


def dts(id: str, name: str, sample: str, profile: str, channels: int, repeats: int = 500, unpack: bool = True) -> Clip:
    return Clip(id, "audio", name, looped(name, sample, "dts", repeats, unpack), "mkv",
                {"audio": "dts", "audio_profile": profile, "channels": channels}, samples=(sample,), generated=False)


VIDEO = [
    Clip("h264", "video", "H.264", film("H264 High", X264, "mp4", output="-movflags +faststart"), "mp4", {"codec": "h264", "profile": "High"}),
    Clip("h264-1080i", "video", "H.264 1080i",
         film("H264 1080i", f"{X264} -flags +ildct+ilme -x264-params tff=1", "ts", size="1920x1080", rate=50, extra="interlace"), "ts",
         {"codec": "h264", "interlaced": True, "height": 1080}),
    Clip("hevc-hvc1", "video", "HEVC 8-bit, hvc1 tag", tagged("hvc1"), "mp4", HEVC | {"tag": "hvc1"}),
    Clip("hevc-hev1", "video", "HEVC 8-bit, hev1 tag", tagged("hev1"), "mp4", HEVC | {"tag": "hev1"}),
    # Matches real interlaced films re-encoded to HEVC. mkvmerge would drop the container's interlace flag.
    Clip("hevc-interlaced", "video", "HEVC interlaced",
         film("HEVC interlaced", f"{X265} -x265-params {QUIET}", "mkv", size="1920x1080", rate=50, extra="interlace",
              output="-metadata:s:a:0 BPS=128000"), "mkv", HEVC | {"interlaced": True}, source=""),
    Clip("hevc-10bit", "video", "HEVC 10-bit SDR", film("HEVC 10 bit", f"{X265} -x265-params {QUIET}", "mkv", "yuv420p10le"), "mkv", HEVC10 | {"hdr": "SDR"}),
    Clip("hdr10-4k", "video", "HEVC HDR10 4K",
         film("HDR10 4K", f'{X265} -crf 38 -x265-params "{HDR10}"', "mkv", "yuv420p10le", size="3840x2160", extra=PQ), "mkv", HEVC10 | {"hdr": "HDR10", "height": 2160}),
    Clip("hdr10plus", "video", "HEVC HDR10+", layered("HDR10 plus", plus=True), "mkv", HEVC10 | {"hdr": "HDR10+"}, **RAW),
    Clip("hlg", "video", "HEVC HLG", film("HLG", f'{X265} -x265-params "{HLGX}"', "mkv", "yuv420p10le", extra=HLG), "mkv", HEVC10 | {"hdr": "HLG"}),
    Clip("dv5", "video", "Dolby Vision 5", DV5, "mkv", HEVC10 | {"hdr": "DV 5.0"}, **RAW),
    Clip("dv7", "video", "Dolby Vision 7", dual_layer("Dolby Vision 7"), "mkv", HEVC10 | {"hdr": "DV 7.6"}, samples=("dv7.mp4",), **RAW),
    Clip("dv7-hdr10plus", "video", "Dolby Vision 7 with HDR10+", dual_layer("Dolby Vision 7 HDR10 plus", plus=True), "mkv",
         HEVC10 | {"hdr": "DV 7.6 HDR10+"}, samples=("dv7.mp4",), **RAW),
    Clip("dv8", "video", "Dolby Vision 8.1", layered("Dolby Vision 8", "8.1"), "mkv", HEVC10 | {"hdr": "DV 8.1"}, **RAW),
    Clip("dv8-hdr10plus", "video", "Dolby Vision 8.1 with HDR10+", layered("Dolby Vision 8 HDR10 plus", "8.1", plus=True), "mkv",
         HEVC10 | {"hdr": "DV 8.1 HDR10+"}, **RAW),
    Clip("av1", "video", "AV1 10-bit", film("AV1 10 bit", "-c:v libsvtav1 -preset 10 -crf 42 -g 48", "mkv", "yuv420p10le"), "mkv", {"codec": "av1", "profile": "Main"}),
    Clip("vc1", "video", "VC-1",
         "for i in $(seq 13); do cat /samples/vc1.vc1; done > all.vc1\n"  # This FFmpeg sometimes crashes on raw VC-1, so mkvmerge reads it.
         + SIDE_AUDIO, "mkv",
         {"codec": "vc1", "profile": "Advanced"}, source="all.vc1 audio.mka", mux="--default-duration 0:25fps", samples=("vc1.vc1",), generated=False),
    Clip("mpeg2i", "video", "MPEG-2 576i",
         film("MPEG2 576i", "-c:v mpeg2video -b:v 3M -flags +ildct+ilme -aspect 16:9", "ts", audio="-c:a ac3 -b:a 192k", size="720x576", rate=50, extra="interlace"), "ts",
         {"codec": "mpeg2video", "interlaced": True}),
]
AUDIO = [
    Clip("eac3", "audio", "E-AC-3 5.1", sound("EAC3", "5.1(side)", "-c:a eac3 -b:a 384k", "mp4"), "mp4", {"audio": "eac3", "channels": 6}, layout="5.1(side)"),
    Clip("eac3-atmos", "audio", "E-AC-3 with Atmos", looped("EAC3 Atmos", "eac3-atmos.eac3", "eac3", 6), "mkv",
         {"audio": "eac3", "audio_profile": "Dolby Digital Plus + Dolby Atmos", "channels": 8}, samples=("eac3-atmos.eac3",), generated=False),
    Clip("ac3", "audio", "AC-3 5.1", sound("AC3", "5.1(side)", "-c:a ac3 -b:a 448k", "mkv"), "mkv", {"audio": "ac3", "channels": 6}, layout="5.1(side)"),
    Clip("aac", "audio", "AAC-LC 5.1", sound("AAC", "5.1", "-c:a aac -b:a 320k", "mkv"), "mkv", {"audio": "aac", "audio_profile": "LC", "channels": 6}, layout="5.1"),
    Clip("he-aac", "audio", "HE-AAC 5.1", f"$FF {picture('HE AAC', size=SMALL)} -i /work/aach.m4a -map 0:v -map 1:a {X264} -c:a copy -t {SECONDS} out.mkv", "mkv",
         {"audio": "aac", "audio_profile": "HE-AAC", "channels": 6}, layout="5.1", macos="aach"),
    Clip("truehd", "audio", "TrueHD 5.1", sound("TrueHD", "5.1(side)", "-c:a truehd -strict -2", "mkv"), "mkv", {"audio": "truehd", "channels": 6}, layout="5.1(side)"),
    Clip("truehd-atmos", "audio", "TrueHD 7.1 with Atmos", looped("TrueHD Atmos", "truehd-atmos.thd", "thd", 300), "mkv",
         {"audio": "truehd", "audio_profile": "Dolby TrueHD + Dolby Atmos", "channels": 8}, samples=("truehd-atmos.thd",), generated=False),
    Clip("dts", "audio", "DTS 5.1", sound("DTS", "5.1(side)", "-c:a dca -strict -2 -b:a 1509k", "mkv"), "mkv", {"audio": "dts", "audio_profile": "DTS", "channels": 6}, layout="5.1(side)"),
    dts("dts-hd-ma", "DTS-HD MA 5.1", "ma51.dtshd", "DTS-HD MA", 6),
    dts("dts-hd-ma-71", "DTS-HD MA 7.1", "ma71.dtshd", "DTS-HD MA", 8),
    dts("dts-hd-hra", "DTS-HD HRA 5.1", "hra51.dtshd", "DTS-HD HRA", 6),
    dts("dts-x", "DTS-X", "dtsx.dts", "DTS-HD MA + DTS:X", 8, repeats=1500, unpack=False),
    Clip("flac", "audio", "FLAC 5.1", sound("FLAC", "5.1", "-c:a flac", "mkv"), "mkv", {"audio": "flac", "channels": 6}, layout="5.1"),
    Clip("opus", "audio", "Opus 5.1", sound("Opus", "5.1", "-c:a libopus -b:a 256k", "mkv"), "mkv", {"audio": "opus", "channels": 6}, layout="5.1"),
    Clip("pcm", "audio", "PCM 24-bit 5.1", sound("PCM", "5.1", "-c:a pcm_s24le", "mkv"), "mkv", {"audio": "pcm_s24le", "channels": 6}, layout="5.1"),
]


def song(id: str, name: str, extension: str, options: str, codec: str) -> Clip:
    number = f"{len(MUSIC) + 1:02d}"
    tags = " ".join(f'-metadata {key}="{value}"' for key, value in {
        "title": f"Song {number}", "artist": "Codec Check", "album_artist": "Codec Check", "album": "Codec Formats", "track": number}.items())
    return Clip(f"music-{id}", "music", name, f"$FF {tones()} {options} {tags} out.{extension}", extension, {"audio": codec, "channels": 2})


MUSIC: list[Clip] = []
for _row in [("mp3", "MP3", "mp3", "-c:a libmp3lame -b:a 192k", "mp3"), ("aac", "AAC", "m4a", "-c:a aac -b:a 192k", "aac"),
             ("alac", "ALAC", "m4a", "-c:a alac", "alac"), ("flac", "FLAC", "flac", "-c:a flac -sample_fmt s16", "flac"),
             ("flac-hires", "FLAC 24-bit 96 kHz", "flac", "-ar 96000 -c:a flac -sample_fmt s32 -bits_per_raw_sample 24", "flac"),
             ("opus", "Opus", "opus", "-c:a libopus -b:a 128k", "opus"), ("vorbis", "Ogg Vorbis", "ogg", "-c:a libvorbis", "vorbis"),
             ("wav", "WAV", "wav", "-c:a pcm_s16le", "pcm_s16le"), ("aiff", "AIFF", "aiff", "-c:a pcm_s16be -write_id3v2 1", "pcm_s16be"),
             ("wma", "WMA", "wma", "-c:a wmav2 -b:a 192k", "wmav2"), ("wavpack", "WavPack", "wv", "-c:a wavpack", "wavpack")]:
    MUSIC.append(song(*_row))
CLIPS = VIDEO + AUDIO + MUSIC
YEAR = 2026


def title(clip: Clip) -> str:
    """The name in every server library. It is neutral because servers remove words such as HDR10 or
    1080i from titles, and Plex reads some codec names as season and episode numbers."""
    if clip.group == "music":
        return f"Song {MUSIC.index(clip) + 1:02d}"
    return f"Clip {(VIDEO + AUDIO).index(clip) + 1:02d}"


def library_path(clip: Clip) -> Path:
    if clip.group == "music":
        return Path("Music/Codec Check/Codec Formats") / f"{MUSIC.index(clip) + 1:02d} - {title(clip)}.{clip.extension}"
    name = f"{title(clip)} ({YEAR})"
    return Path("Movies") / name / f"{name}.{clip.extension}"


# MARK: building

def _docker(*arguments: object) -> subprocess.CompletedProcess:
    return subprocess.run(["docker", *map(str, arguments)], capture_output=True, text=True)


def _run(*arguments: object) -> subprocess.CompletedProcess:
    return _docker("run", "--rm", "--label", _label(), *arguments)


def _label() -> str:
    return "org.labstream.codec-build=" + hashlib.sha256(str(CACHE.resolve()).encode()).hexdigest()[:12]


def remove_containers() -> None:
    """Stop builds and checks of clips in this cache that a killed run left behind."""
    names = _docker("ps", "-aq", "--filter", f"label={_label()}").stdout.split()
    if names:
        _docker("rm", "-f", *names)


@contextlib.contextmanager
def _workspace(prefix: str):
    with tempfile.TemporaryDirectory(prefix=prefix, dir=CACHE) as name:
        try:
            yield Path(name)
        finally:
            remove_containers()  # Ctrl-C ends the docker command, but not always the container.


def _checked(result: subprocess.CompletedProcess, what: str) -> str:
    if result.returncode:
        raise SystemExit(f"{what} failed:\n{(result.stdout + result.stderr)[-3000:]}")
    return result.stdout


def fetch(url: str, sha256: str, target: Path) -> Path:
    if not target.exists():
        # No identifying user agent: the default names only Python.
        with urllib.request.urlopen(url, timeout=60) as response:
            data = response.read()
        if hashlib.sha256(data).hexdigest() != sha256:
            raise ValueError(f"{url} does not match its recorded SHA-256")
        target.parent.mkdir(parents=True, exist_ok=True)
        partial = target.with_name(target.name + ".partial")
        partial.write_bytes(data)
        partial.rename(target)
    return target


def _tools(architecture: str) -> Path:
    folder = CACHE / f"tools-{architecture}"
    for name, builds in TOOLS.items():
        url, sha256 = builds[architecture]
        binary = folder / name
        if not binary.exists():
            archive = fetch(url, sha256, folder / Path(url).name)
            with tarfile.open(fileobj=io.BytesIO(archive.read_bytes())) as opened:
                member = next(m for m in opened.getmembers() if m.isfile() and Path(m.name).name == name)
                data = opened.extractfile(member).read()
            partial = binary.with_suffix(".partial")
            partial.write_bytes(data)
            partial.chmod(0o755)
            partial.rename(binary)
    return folder


def merged(clip: Clip) -> bool:
    return clip.extension == "mkv" and bool(clip.source)


def _key(clip: Clip) -> str:
    parts = [FFMPEG_IMAGE, MUX_DOCKERFILE, SECONDS, clip.script, clip.source, clip.mux, clip.macos, clip.extension,
             [SAMPLES[name] for name in clip.samples], "layered" if "/work/" in clip.script or "_tool" in clip.script else ""]
    if parts[-1]:
        parts += [TOOLS, dovi_config(), hdr10plus_metadata(), dv5_lut(3)]
    return hashlib.sha256(json.dumps(parts).encode()).hexdigest()[:20]


def stored(clip: Clip) -> Path:
    return CACHE / "clips" / f"{clip.id}-{_key(clip)}.{clip.extension}"


def _mac_audio(clip: Clip, work: Path) -> None:
    """AAC formats that the pinned FFmpeg cannot encode. FFmpeg makes the source, so the layout is tagged."""
    _checked(_run("-v", f"{work}:/work", "--entrypoint", "sh", FFMPEG_IMAGE, "-c",
                     f"/usr/lib/jellyfin-ffmpeg/ffmpeg -v error -y {tones(clip.layout)} -c:a pcm_s16le /work/{clip.macos}.wav"), clip.id)
    encoded = subprocess.run(["afconvert", "-f", "m4af", "-d", clip.macos, "-b", "160000", "-l", "AAC_5_1", str(work / f"{clip.macos}.wav"),
                              str(work / f"{clip.macos}.m4a")], capture_output=True, text=True)
    if encoded.returncode:
        raise OSError(f"afconvert: {encoded.stderr.strip()[:200]}")


def _build(clips: list[Clip], architecture: str, cpus: int) -> dict[str, str]:
    """Encode the missing clips and return {id: error}."""
    errors: dict[str, str] = {}
    # Left by earlier runs. Containers go first, because they could still write.
    remove_containers()
    for folder in [*CACHE.glob("build-*"), *CACHE.glob("verify-*")]:
        shutil.rmtree(folder, ignore_errors=True)
    for unchecked in [*(CACHE / "clips").glob("*.rejected"), *(CACHE / "clips").glob("*.new")]:
        unchecked.unlink()
    tools = _tools(architecture)
    if _docker("image", "inspect", MUX_IMAGE).returncode:
        _checked(subprocess.run(["docker", "build", "-q", "-t", MUX_IMAGE, "-"], input=MUX_DOCKERFILE, capture_output=True, text=True), "docker build")
    with _workspace("build-") as work:
        (work / "dovi.json").write_text(dovi_config())
        (work / "hdr10plus.json").write_text(hdr10plus_metadata())
        (work / "dv5.cube").write_text(dv5_lut())
        ready = []
        for clip in clips:
            try:
                for sample in clip.samples:
                    path, sha256 = SAMPLES[sample]
                    fetch(FATE + path, sha256, CACHE / "samples" / sample)
                if clip.macos:
                    if sys.platform != "darwin":
                        raise OSError("only macOS can encode this format")
                    _mac_audio(clip, work)
            except (OSError, ValueError) as error:
                errors[clip.id] = f"unavailable: {error}"
                continue
            (work / clip.id).mkdir()
            (work / clip.id / "run.sh").write_text("set -e\n" + clip.script + "\n")
            ready.append(clip)
        # The 4K encode takes longest, so it goes first and never runs alone at the end.
        order = sorted(ready, key=lambda c: "3840" not in c.script)
        runner = ("cd /work/$0 && bash run.sh > log 2>&1 || touch failed")
        _checked(_run("--cpus", cpus, "-e", "SVT_LOG=1", "-e", "FF=/usr/lib/jellyfin-ffmpeg/ffmpeg -nostdin -hide_banner -v error -y",
                         "-e", "PATH=/tools:/usr/local/bin:/usr/bin:/bin", "-v", f"{work}:/work", "-v", f"{tools}:/tools:ro",
                         "-v", f"{CACHE / 'samples'}:/samples:ro", "--entrypoint", "sh", FFMPEG_IMAGE, "-c",
                         f"printf '%s\\n' {' '.join(c.id for c in order)} | xargs -P {JOBS} -I@ sh -c '{runner}' @"), "encoding")
        # mkvmerge writes the statistics tags most real files have. Without them Plex re-encodes AAC films.
        merges = "\n".join(f"cd /work/{c.id} && [ ! -e failed ] && {{ mkvmerge -q -o final.mkv {c.mux} {c.source} >> log 2>&1; [ $? -le 1 ] || touch failed; }}"
                           for c in ready if merged(c))
        if merges:
            _checked(_run("--cpus", cpus, "-v", f"{work}:/work", MUX_IMAGE, "sh", "-c", merges + "\ntrue"), "muxing")
        (CACHE / "clips").mkdir(parents=True, exist_ok=True)
        for clip in ready:
            folder = work / clip.id
            output = folder / ("final.mkv" if merged(clip) else f"out.{clip.extension}")
            if (folder / "failed").exists() or not output.exists():
                errors[clip.id] = "build failed: " + (folder / "log").read_text()[-600:]
                continue
            shutil.move(output, stored(clip).with_suffix(".new"))
    return errors


PROBE = """cd /clips && for f in "$@"; do
  timeout 100 $FP -v error -show_streams -show_format -show_frames -read_intervals %+#40 -of json "$f" > /out/"$f".json 2>/dev/null
  timeout 100 $FP -v error -show_entries packet=codec_type,pts_time,dts_time,duration_time -of json "$f" > /out/"$f".packets 2>/dev/null
  timeout 100 $FF -nostdin -v error -i "$f" -f null - 2> /out/"$f".err || echo failed >> /out/"$f".err
done"""


def facts(probe: dict) -> dict:
    """Reduce an ffprobe result to the names used in `Clip.expect`."""
    streams = probe.get("streams", [])
    video = next((s for s in streams if s["codec_type"] == "video" and not s.get("disposition", {}).get("attached_pic")), None)
    audio = next((s for s in streams if s["codec_type"] == "audio"), {})
    found = {"audio": audio.get("codec_name"), "audio_profile": audio.get("profile"), "channels": audio.get("channels")}
    if video:
        sides = {d["side_data_type"] for f in probe.get("frames", []) for d in f.get("side_data_list", [])}
        record = next((d for d in video.get("side_data_list", []) if "dv_profile" in d), None)
        plus = any("2094-40" in side or "HDR10+" in side for side in sides)
        curve = {"smpte2084": "HDR10", "arib-std-b67": "HLG"}.get(video.get("color_transfer"), "SDR")
        hdr = f"DV {record['dv_profile']}.{record['dv_bl_signal_compatibility_id']}{' HDR10+' if plus else ''}" if record else "HDR10+" if plus else curve
        found |= {"codec": video["codec_name"], "profile": video.get("profile"), "tag": video.get("codec_tag_string"), "height": video.get("height"),
                  "interlaced": video.get("field_order", "progressive") not in ("progressive", "unknown"), "hdr": hdr}
    return found


def lengths(probe: dict) -> dict[str, float]:
    """How long the picture and the sound really last. The file's own duration is only that of its longest track,
    and the app stops as soon as either one runs out."""
    spans: dict[str, tuple[float, float]] = {}
    for packet in probe.get("packets", []):
        time = next((float(packet[key]) for key in ("pts_time", "dts_time") if key in packet), None)
        if time is not None:
            start, end = spans.get(packet["codec_type"], (time, time))
            spans[packet["codec_type"]] = min(start, time), max(end, time + float(packet.get("duration_time", 0)))
    return {kind: end - start for kind, (start, end) in spans.items()}


def _verify(clips: list[Clip], cpus: int) -> dict[str, str]:
    """Probe and fully decode new clips. Only a clip that matches its recipe gets its final name."""
    errors = {}
    with _workspace("verify-") as output:
        names = {stored(c).with_suffix(".new").name: c for c in clips}
        groups = [list(names)[n::JOBS] for n in range(JOBS)]
        with concurrent.futures.ThreadPoolExecutor(JOBS) as pool:
            try:
                list(pool.map(lambda group: group and _checked(_run(
                    "--cpus", max(1, cpus // JOBS), "-e", "FF=/usr/lib/jellyfin-ffmpeg/ffmpeg", "-e", "FP=/usr/lib/jellyfin-ffmpeg/ffprobe",
                    "-v", f"{CACHE / 'clips'}:/clips:ro", "-v", f"{output}:/out", "--entrypoint", "bash", FFMPEG_IMAGE, "-c", PROBE, "probe", *group), "probing"), groups))
            except BaseException:
                remove_containers()  # Or leaving the pool would wait for every probe to finish.
                raise
        for file, clip in names.items():
            found = facts(json.loads((output / f"{file}.json").read_text() or "{}"))
            tracks = lengths(json.loads((output / f"{file}.packets").read_text() or "{}"))
            wrong = {key: found.get(key) for key, value in clip.expect.items() if found.get(key) != value}
            decode = (output / f"{file}.err").read_text().strip()
            if wrong:
                errors[clip.id] = f"wrong format: got {wrong}, want { {k: clip.expect[k] for k in wrong} }"
            elif not tracks or any(not SECONDS - 0.5 < length < SECONDS + 1.5 for length in tracks.values()):
                errors[clip.id] = f"wrong length: { {kind: round(length, 1) for kind, length in tracks.items()} }"
            elif decode:
                errors[clip.id] = f"decode errors: {decode[:300]}"
            path = stored(clip)
            path.with_suffix(".new").rename(path if clip.id not in errors else path.with_suffix(".rejected"))
    return errors


def ensure(clips: list[Clip] = CLIPS) -> tuple[Path, dict[str, str]]:
    """Return the library folder and {clip id: reason} for clips that could not be made. The caller holds the cache's lock."""
    CACHE.mkdir(parents=True, exist_ok=True)
    missing = [clip for clip in clips if not stored(clip).exists()]
    errors = {}
    if missing:
        count, architecture = _checked(_docker("info", "--format", "{{.NCPU}} {{.Architecture}}"), "docker info").split()
        architecture = {"aarch64": "arm64", "x86_64": "amd64"}.get(architecture, architecture)
        cpus = max(1, int(int(count) * CPU_SHARE))
        errors = _build(missing, architecture, cpus)
        errors |= _verify([clip for clip in missing if clip.id not in errors], cpus)
    have = [clip for clip in clips if clip.id not in errors]
    root = CACHE / ("library-" + hashlib.sha256("".join(stored(c).name for c in have).encode()).hexdigest()[:12])
    if not root.is_dir():
        partial = root.with_suffix(".partial")
        shutil.rmtree(partial, ignore_errors=True)
        for clip in have:
            target = partial / library_path(clip)
            target.parent.mkdir(parents=True, exist_ok=True)
            os.link(stored(clip), target)
        partial.rename(root)
    return root, errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--list", action="store_true", help="print the clips without building")
    parser.add_argument("--only", nargs="+", metavar="ID", choices=[clip.id for clip in CLIPS], help="build these clips")
    args = parser.parse_args()
    clips = [clip for clip in CLIPS if not args.only or clip.id in args.only]
    if args.list:
        for clip in clips:
            print(f"{title(clip)}  {clip.id:<16} {clip.name}{'' if clip.generated else ' (sample)'}")
        return 0
    with lock(CACHE, "codec_media.py"):
        root, errors = ensure(clips)
    for clip in clips:
        size = "" if clip.id in errors else f"{stored(clip).stat().st_size / 1e6:6.1f} MB"
        print(f"{title(clip)}  {clip.id:<16} {errors.get(clip.id) or size}")
    print(f"{len(clips) - len(errors)} of {len(clips)} clips, {sum(stored(c).stat().st_size for c in clips if c.id not in errors) / 1e6:.0f} MB: {root}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
