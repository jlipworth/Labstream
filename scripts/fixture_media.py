"""Synthetic media catalog for scripts/fixture-servers.py.

Everything is generated: test patterns, tones and invented titles. Each video burns in its title
and a running clock, so a captured frame shows which item is playing and where a seek landed.
"""
from __future__ import annotations

import datetime
import functools
import hashlib
import json
import os
import shlex
import shutil
import struct
import subprocess
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from xml.sax.saxutils import escape

FFMPEG = "/usr/lib/jellyfin-ffmpeg/ffmpeg"
ENCODE = [FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y"]
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"
ENCODE_JOBS = 8
ENCODE_CPU_SHARE = 0.5  # Leave the rest of the machine usable while generating.
CATALOG_COUNT = 1500
CATALOG_POSTERS = 48


@dataclass(frozen=True)
class Movie:
    title: str
    year: int
    seconds: int
    proves: str
    genre: str = "Drama"


# One film per playback path. `proves` is documentation and is printed by `status`. UI tests expect
# Fen Light to stay last by title.
MOVIES = [
    Movie("Amber Coast", 2020, 600, "H.264/AAC MP4 with chapters and a sidecar SRT: direct play, resume"),
    Movie("Basalt Ridge", 2021, 150, "HEVC Main10 HDR10 with E-AC-3 5.1 in MKV: remux and HDR", "Adventure"),
    Movie("Copper Lantern", 2019, 150, "Separate 1080p and 480p files: version chooser", "Mystery"),
    Movie("Drift Harbor", 2018, 600, "MPEG-2 with AC-3 in MKV: forced video transcode. Starts half-watched"),
    Movie("Dusk Meridian", 2018, 7200, "Two hours of small MPEG-2 in MKV with chapters: long playlists and far jumps"),
    Movie("Echo Valley", 2022, 150, "AV1 with AAC in MP4. Starts watched", "Science Fiction"),
    Movie("Fen Light", 2017, 150, "Two audio languages with SRT, ASS and PGS subtitles", "Mystery"),
]


# Oldest first, one day apart. Without fixed dates the servers use the files' own, which follow the order
# they finished encoding in, so Recently Added would differ between machines. UI tests rely on this order.
ADDED = ["Dusk Meridian", "Echo Valley", "Copper Lantern", "Amber Coast", "Basalt Ridge", "Fen Light", "Drift Harbor"]


def added(title: str) -> datetime.datetime:
    return datetime.datetime(2024, 1, 1 + ADDED.index(title), 12, tzinfo=datetime.timezone.utc)


@dataclass(frozen=True)
class Show:
    title: str
    year: int
    seasons: dict[int, int]


WATCHED = "Echo Valley"
IN_PROGRESS, RESUME_SECONDS = "Drift Harbor", 240
# One show is part-way through: (season, episode) pairs already watched, then the one in progress.
WATCHED_EPISODES, EPISODE_IN_PROGRESS = [(1, 1), (1, 2)], (1, 3)
SHOWS = [Show("Atlas Station", 2021, {0: 1, 1: 4, 2: 3}), Show("Tidewater", 2023, {1: 2})]
EPISODE_SECONDS = 90
LONG_EPISODE_SECONDS = 600  # Jellyfin forgets the position in anything under five minutes.
COLLECTION, COLLECTION_FILMS = "Movie Night", ["Amber Coast", "Copper Lantern"]  # Plex only.
# Artist, album, year, track count, extension, seconds per track. The MP3 albums cover the lossy path.
# Blue Hour is longer than Search's first 20 songs, and its songs outlast a slow UI test.
ALBUMS = [
    ("Paper Lanterns", "First Light", 2015, 5, "flac", 20),
    ("Paper Lanterns", "Second Wind", 2018, 4, "mp3", 20),
    ("The Quiet Engines", "Night Shift", 2020, 6, "flac", 20),
    ("The Quiet Engines", "Blue Hour", 2022, 25, "mp3", 300),
]


def aired(show: Show, season: int, episode: int) -> str:
    return f"{show.year + season}-01-{episode:02d}"


def episode_count() -> int:
    return sum(count for show in SHOWS for count in show.seasons.values())


def track_count() -> int:
    return sum(album[3] for album in ALBUMS)


def catalog_title(index: int) -> tuple[str, int]:
    """A distinct title per index, spread over the alphabet so the A-Z rail has every letter."""
    first = ["Arbor", "Beacon", "Cinder", "Delta", "Ember", "Fable", "Glacier", "Hollow", "Iris",
             "Juniper", "Kestrel", "Lantern", "Meridian", "Nimbus", "Orbit", "Prism", "Quarry",
             "Raven", "Summit", "Tidal", "Umbra", "Vesper", "Willow", "Xenon", "Yarrow", "Zephyr"]
    return f"{first[index % 26]} {index:04d}", 1970 + index % 55


# MARK: subtitles

def _clock(seconds: float, comma: bool = True) -> str:
    text = f"{int(seconds // 3600):02d}:{int(seconds // 60 % 60):02d}:{seconds % 60:06.3f}"
    return text.replace(".", ",") if comma else text


def srt(seconds: int, label: str) -> str:
    """A cue every five seconds that names its own language and start time."""
    return "".join(f"{n}\n{_clock(start)} --> {_clock(start + 4)}\n{label} subtitle at {start}s\n\n"
                   for n, start in enumerate(range(0, seconds - 4, 5), 1))


def ass(seconds: int) -> str:
    def stamp(value: int) -> str:
        return f"{value // 3600}:{value // 60 % 60:02d}:{value % 60:02d}.00"
    events = "".join(f"Dialogue: 0,{stamp(s)},{stamp(s + 4)},Default,,0,0,0,,{{\\i1}}Styled subtitle at {s}s\n"
                     for s in range(0, seconds - 4, 5))
    return ("[Script Info]\nScriptType: v4.00+\nPlayResX: 1280\nPlayResY: 720\n\n[V4+ Styles]\n"
            "Format: Name, Fontname, Fontsize, PrimaryColour, OutlineColour, BorderStyle, Outline, Alignment, MarginV\n"
            "Style: Default,DejaVu Sans,40,&H0000FFFF,&H00000000,1,2,2,40\n\n[Events]\n"
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n" + events)


def pgs(seconds: int, width: int = 1280, height: int = 720) -> bytes:
    """A minimal PGS stream: a white box with a black border, on for four of every five seconds.

    FFmpeg has no PGS encoder, and only an image-based track exercises server-side burn-in.
    """
    box_w, box_h, x, y = 480, 60, 400, 620

    def segment(kind: int, at: float, body: bytes) -> bytes:
        return b"PG" + struct.pack(">IIBH", int(at * 90_000), 0, kind, len(body)) + body

    def run(color: int, count: int) -> bytes:
        return bytes([0, 0xC0 | (count >> 8), count & 0xFF, color])

    rows = []
    for row in range(box_h):
        edge = row < 4 or row >= box_h - 4
        rows.append((run(2, box_w) if edge else run(2, 4) + run(1, box_w - 8) + run(2, 4)) + b"\0\0")
    rle = b"".join(rows)
    window = struct.pack(">BBHHHH", 1, 0, x, y, box_w, box_h)
    palette = bytes([0, 0]) + bytes([1, 235, 128, 128, 255]) + bytes([2, 16, 128, 128, 255])
    image = (struct.pack(">HBB", 0, 0, 0xC0) + (len(rle) + 4).to_bytes(3, "big")
             + struct.pack(">HH", box_w, box_h) + rle)
    out, number = [], 0
    for start in range(0, seconds - 4, 5):
        shown = struct.pack(">HHBHBBBB", width, height, 0x10, number, 0x80, 0, 0, 1) + struct.pack(">HBBHH", 0, 0, 0, x, y)
        hidden = struct.pack(">HHBHBBBB", width, height, 0x10, number + 1, 0, 0, 0, 0)
        out += [segment(0x16, start, shown), segment(0x17, start, window), segment(0x14, start, palette),
                segment(0x15, start, image), segment(0x80, start, b""),
                segment(0x16, start + 4, hidden), segment(0x17, start + 4, window), segment(0x80, start + 4, b"")]
        number += 2
    return b"".join(out)


# MARK: files

def _nfo(root: str, **fields: object) -> str:
    rows = "".join(f"  <{key}>{escape(str(value))}</{key}>\n" for key, value in fields.items() if value is not None)
    return f'<?xml version="1.0" encoding="utf-8"?>\n<{root}>\n{rows}  <lockdata>true</lockdata>\n</{root}>\n'


def _write(path: Path, content: str | bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content.encode() if isinstance(content, str) else content)


def _video(title: str, size: str, seconds: int, hdr: bool = False) -> list[str]:
    height = int(size.split("x")[1])
    text = (f"drawtext=fontfile={FONT}:text='{title}':fontsize={height // 12}:fontcolor=white:box=1:"
            f"boxcolor=black:x=(w-tw)/2:y=h*0.36,drawtext=fontfile={FONT}:text='%{{pts\\:hms}}':"
            f"fontsize={height // 8}:fontcolor=white:box=1:boxcolor=black:x=(w-tw)/2:y=h*0.5")
    # The frames carry the colour tags. Output options alone leave the encoded stream untagged.
    tags = ",setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv" if hdr else ""
    return ["-f", "lavfi", "-i", f"testsrc2=s={size}:r=24:d={seconds},{text}{tags}"]


def _tone(hertz: int, seconds: int, layout: str = "stereo") -> list[str]:
    channels = {"stereo": 2, "5.1": 6}[layout]
    voices = "|".join(f"0.1*sin({hertz + 40 * n}*2*PI*t)" for n in range(channels))
    return ["-f", "lavfi", "-i", f"aevalsrc='{voices}':c={layout}:s=48000:d={seconds}"]


H264 = ["-c:v", "libx264", "-preset", "ultrafast", "-crf", "26", "-pix_fmt", "yuv420p", "-g", "48"]
AAC = ["-c:a", "aac", "-b:a", "128k"]


def _chapters(count: int, seconds: int) -> str:
    return ";FFMETADATA1\n" + "".join(
        f"[CHAPTER]\nTIMEBASE=1/1\nSTART={n * seconds}\nEND={(n + 1) * seconds}\ntitle=Part {n + 1}\n" for n in range(count))


def _poster(path: str, title: str, index: int, size: str = "600x900") -> list[str]:
    colors = ["0x23395B", "0x8E3B46", "0x3A6B35", "0xB4622D", "0x5B3A8C", "0x1F7A8C", "0x7A5C1F", "0x40434E"]
    a, b = colors[index % 8], colors[(index * 3 + 5) % 8]
    text = (f"drawtext=fontfile={FONT}:text='{title}':fontsize=54:fontcolor=white:"
            "x=(w-tw)/2:y=h*0.75")
    return ["-f", "lavfi", "-i", f"gradients=s={size}:c0={a}:c1={b}:x0=0:y0=0:x1=600:y1=900:d=1:r=1,{text}",
            "-frames:v", "1", "-q:v", "4", path]


def _plan(root: Path) -> list[list[str]]:
    """Write sidecar files and return the FFmpeg argument lists. Output paths are relative."""
    jobs: list[list[str]] = []
    by_title = {movie.title: movie for movie in MOVIES}
    for index, movie in enumerate(MOVIES):
        folder = f"Movies/{movie.title} ({movie.year})"
        _write(root / folder / "movie.nfo", _nfo("movie", title=movie.title, year=movie.year, genre=movie.genre,
                                                  plot=f"Synthetic fixture. {movie.proves}.", mpaa="PG",
                                                  rating=6 + index * 0.5, premiered=f"{movie.year}-06-01",
                                                  dateadded=f"{added(movie.title):%Y-%m-%d %H:%M:%S}"))
        # Real libraries mix poster shapes. One landscape poster per rail shows a card that changes size.
        shape = "900x600" if movie.title == "Drift Harbor" else "600x900"
        jobs.append(_poster(f"{folder}/poster.jpg", movie.title, index, shape))
        jobs.append(_poster(f"{folder}/fanart.jpg", movie.title, index + 3, "1280x720"))

    def target(title: str, suffix: str) -> str:
        movie = by_title[title]
        return f"Movies/{title} ({movie.year})/{title} ({movie.year}){suffix}"

    title, seconds = "Amber Coast", by_title["Amber Coast"].seconds
    _write(root / "work/chapters.txt", _chapters(5, 120))
    _write(root / target(title, ".en.srt"), srt(seconds, "English"))
    jobs.append(_video(title, "1920x1080", seconds) + _tone(220, seconds)
                + ["-i", "work/chapters.txt", "-map", "0:v", "-map", "1:a", "-map_metadata", "2"]
                + H264 + AAC + ["-movflags", "+faststart", target(title, ".mp4")])

    title, seconds = "Basalt Ridge", 150
    _write(root / "work/en.srt", srt(seconds, "English"))
    _write(root / "work/fr.srt", srt(seconds, "French"))
    hdr = ("hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:"
           "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400:log-level=error")
    jobs.append(_video(title, "1920x1080", seconds, hdr=True) + _tone(260, seconds, "5.1")
                + ["-i", "work/en.srt", "-i", "work/fr.srt", "-map", "0:v", "-map", "1:a", "-map", "2", "-map", "3",
                   "-c:v", "libx265", "-preset", "ultrafast", "-crf", "28", "-pix_fmt", "yuv420p10le", "-g", "48",
                   "-x265-params", hdr, "-c:a", "eac3", "-b:a", "384k", "-c:s", "srt",
                   "-metadata:s:a:0", "language=eng", "-metadata:s:s:0", "language=eng",
                   "-metadata:s:s:1", "language=fra", target(title, ".mkv")])

    title = "Copper Lantern"
    for size, suffix in (("1920x1080", " - 1080p.mp4"), ("854x480", " - 480p.mp4")):
        jobs.append(_video(f"{title} {suffix[3:-4]}", size, seconds) + _tone(300, seconds) + H264 + AAC
                    + ["-movflags", "+faststart", target(title, suffix)])

    title, seconds = "Drift Harbor", by_title["Drift Harbor"].seconds
    jobs.append(_video(title, "1280x720", seconds) + _tone(340, seconds)
                + ["-c:v", "mpeg2video", "-b:v", "6M", "-pix_fmt", "yuv420p", "-c:a", "ac3", "-b:a", "192k",
                   target(title, ".mkv")])

    title, seconds = "Echo Valley", 150
    jobs.append(_video(title, "1280x720", seconds) + _tone(380, seconds)
                + ["-c:v", "libsvtav1", "-preset", "12", "-crf", "40", "-pix_fmt", "yuv420p", "-g", "48"] + AAC
                + ["-movflags", "+faststart", target(title, ".mp4")])

    title = "Fen Light"
    _write(root / "work/styled.ass", ass(seconds))
    _write(root / "work/image.sup", pgs(seconds))
    jobs.append(_video(title, "1280x720", seconds) + _tone(420, seconds) + _tone(520, seconds, "5.1")
                + ["-i", "work/en.srt", "-i", "work/styled.ass", "-i", "work/image.sup",
                   "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3", "-map", "4", "-map", "5"] + H264
                + ["-c:a:0", "aac", "-b:a:0", "128k", "-c:a:1", "ac3", "-b:a:1", "384k",
                   "-c:s:0", "srt", "-c:s:1", "ass", "-c:s:2", "copy",
                   "-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=jpn",
                   "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=fra",
                   "-metadata:s:s:2", "language=deu", "-disposition:s", "0", target(title, ".mkv")])

    # Servers list every segment of a converted film, so length matters here and picture size does not.
    title, seconds = "Dusk Meridian", by_title["Dusk Meridian"].seconds
    _write(root / "work/long-chapters.txt", _chapters(12, 600))
    jobs.append(_video(title, "640x360", seconds) + _tone(460, seconds)
                + ["-i", "work/long-chapters.txt", "-map", "0:v", "-map", "1:a", "-map_metadata", "2",
                   "-c:v", "mpeg2video", "-b:v", "800k", "-pix_fmt", "yuv420p", "-c:a", "ac3", "-b:a", "96k",
                   target(title, ".mkv")])

    for index, show in enumerate(SHOWS):
        folder = f"Shows/{show.title} ({show.year})"
        _write(root / folder / "tvshow.nfo", _nfo("tvshow", title=show.title, year=show.year, genre="Drama",
                                                  plot="Synthetic fixture series.", mpaa="TV-PG"))
        jobs.append(_poster(f"{folder}/poster.jpg", show.title, index + 9))
        jobs.append(_poster(f"{folder}/fanart.jpg", show.title, index + 12, "1280x720"))
        for season, episodes in show.seasons.items():
            for number in range(1, episodes + 1):
                code = f"S{season:02d}E{number:02d}"
                stem = f"{folder}/Season {season:02d}/{show.title} - {code}"
                _write(root / f"{stem}.nfo", _nfo("episodedetails", title=f"Episode {code}", season=season,
                                                  episode=number, plot=f"Synthetic fixture {code}.",
                                                  aired=aired(show, season, number)))
                long = index == 0 and (season, number) == EPISODE_IN_PROGRESS
                seconds = LONG_EPISODE_SECONDS if long else EPISODE_SECONDS
                jobs.append(_video(f"{show.title} {code}", "1280x720", seconds)
                            + _tone(200 + 30 * number, seconds) + H264 + AAC
                            + ["-movflags", "+faststart", f"{stem}.mp4"])

    for index, (artist, album, year, tracks, extension, seconds) in enumerate(ALBUMS):
        folder = f"Music/{artist}/{album}"
        (root / folder).mkdir(parents=True, exist_ok=True)
        jobs.append(_poster(f"{folder}/cover.jpg", album, index + 15, "600x600"))
        for number in range(1, tracks + 1):
            title = f"{album} Track {number:02d}"
            tags = {"title": title, "artist": artist, "album_artist": artist, "album": album,
                    "track": f"{number}/{tracks}", "date": year, "genre": "Electronic"}
            jobs.append(_tone(200 + 50 * index + 25 * number, seconds)
                        + [part for key, value in tags.items() for part in ("-metadata", f"{key}={value}")]
                        + [f"{folder}/{number:02d} - {title}.{extension}"])

    jobs.append(_video("Catalog", "320x180", 3) + _tone(440, 3) + H264 + AAC + ["work/clip.mp4"])
    jobs += [_poster(f"work/poster-{n}.jpg", f"No. {n}", n, "400x600") for n in range(CATALOG_POSTERS)]
    return jobs


def _link_catalog(root: Path) -> None:
    """Put one tiny clip under many titles, so a large library needs almost no disk or encoding.

    Plex merges byte-identical files into one item, so each copy ends in a unique `free` box.
    """
    clip = (root / "work/clip.mp4").read_bytes()
    for index in range(CATALOG_COUNT):
        title, year = catalog_title(index)
        folder = root / f"Catalog/{title} ({year})"
        folder.mkdir(parents=True)
        (folder / f"{title} ({year}).mp4").write_bytes(clip + struct.pack(">I4sQ", 16, b"free", index))
        os.link(root / f"work/poster-{index % CATALOG_POSTERS}.jpg", folder / "poster.jpg")
        _write(folder / "movie.nfo", _nfo("movie", title=title, year=year, genre=["Drama", "Comedy", "Mystery"][index % 3],
                                          plot="Synthetic catalog entry.", rating=1 + index % 90 / 10))


def _key(root: Path, job: list[str], image: str) -> str:
    """Identifies an encode by everything that decides its content: the image, the command and its input files."""
    *arguments, output = map(str, job)
    inputs = [(root / a).read_bytes() for a in arguments if a.startswith("work/") and (root / a).is_file()]
    command = [image, *ENCODE, *arguments, Path(output).suffix]
    return hashlib.sha256(json.dumps(command).encode() + b"".join(inputs)).hexdigest()[:24]


def _generate(root: Path, image: str, encode) -> None:
    """Make every file of the library. `recipe_hash` runs this too, so a step added here is always in the hash."""
    encode(root, _plan(root), image)
    _link_catalog(root)
    shutil.rmtree(root / "work")


def digest(root: Path) -> str:
    """Hash every path and file content, and each date that was set on purpose. Other dates are from just now."""
    total, now = hashlib.sha256(), time.time()
    for name in sorted(path.relative_to(root).as_posix() for path in root.rglob("*")):
        path = root / name
        content = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else ""
        date = int(path.stat().st_mtime)
        total.update(f"{name}\0{content}\0{date if abs(now - date) > 3600 else ''}\n".encode())
    return total.hexdigest()[:12]


@functools.cache
def recipe_hash(image: str) -> str:
    """Changes whenever a generated file would, so stale media is never reused.

    This generates the library with each encode replaced by its key. Nothing else counts, so how the
    encode container is started or cleaned up can change without making healthy servers look outdated.
    """
    def pretend(root: Path, jobs: list[list[str]], image: str) -> None:
        for job in jobs:
            _write(root / job[-1], _key(root, job, image))

    with tempfile.TemporaryDirectory(prefix="labstream-fixture-recipe-") as folder:
        _generate(Path(folder), image, pretend)
        return digest(Path(folder))


def _encode(root: Path, jobs: list[list[str]], image: str, store: Path) -> None:
    """Run the jobs in one container. Each output is stored by content key, so an edited recipe
    only encodes what changed. Docker options here are not in the key, so none may change the output."""
    store.mkdir(parents=True, exist_ok=True)
    scripts, links = [], []
    for job in jobs:
        *arguments, output = map(str, job)
        stored = store / f"{_key(root, job, image)}{Path(output).suffix}"
        links.append((stored, root / output))
        if not stored.exists():
            seconds = max([int(part.split("d=")[1].split(",")[0].split(":")[0]) for part in arguments if "d=" in part])
            command = [*ENCODE, *arguments, f"/store/tmp-{stored.name}"]
            text = f"cd /out && {shlex.join(command)} && mv /store/tmp-{stored.name} /store/{stored.name}\n"
            scripts.append((seconds, "1920" in " ".join(arguments), text))
    # Longest first, so a slow encode never starts last and runs alone.
    for number, (_, _, text) in enumerate(sorted(scripts, key=lambda s: s[:2], reverse=True)):
        _write(root / f"work/jobs/{number:03d}.sh", text)
    if scripts:
        available = int(subprocess.run(["docker", "info", "--format", "{{.NCPU}}"], capture_output=True, text=True,
                                       check=True).stdout)
        # On Linux the files would otherwise belong to root, and linking them would fail.
        try:
            subprocess.run(["docker", "run", "--rm", "--name", encoder(root.parent), "--user", f"{os.getuid()}:{os.getgid()}",
                            "--cpus", str(max(1, available * ENCODE_CPU_SHARE)), "-e", "SVT_LOG=1", "--entrypoint", "sh", "-v", f"{root}:/out:ro",
                            "-v", f"{store}:/store", image, "-c",
                            f"ls /out/work/jobs/*.sh | xargs -P {ENCODE_JOBS} -n 1 sh -e"], check=True)
        finally:
            remove_encoder(root.parent)  # Ctrl-C ends the docker command, but not always the container.
    for stored, output in links:
        output.parent.mkdir(parents=True, exist_ok=True)
        os.link(stored, output)


def encoder(cache: Path) -> str:
    return f"labstream-fixture-encode-{hashlib.sha256(str(cache.resolve()).encode()).hexdigest()[:12]}"


def remove_encoder(cache: Path) -> None:
    """Stop an encode that a killed run left behind."""
    subprocess.run(["docker", "rm", "-f", encoder(cache)], capture_output=True)


def ensure(cache: Path, image: str) -> Path:
    """Return the generated media directory, building it once per recipe. The caller holds the cache's lock."""
    remove_encoder(cache)  # First, because it writes to the same temporary files.
    for leftover in (cache / "encoded").glob("tmp-*"):
        leftover.unlink()
    final = cache / f"media-{recipe_hash(image)}"
    if final.is_dir():
        return final
    root = final.with_suffix(".partial")
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    _generate(root, image, functools.partial(_encode, store=cache / "encoded"))
    root.rename(final)
    return final
