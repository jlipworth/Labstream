#!/usr/bin/env python3
"""Run real Plex, Jellyfin and Emby servers in Docker with one synthetic library.

    scripts/fixture-servers.py up        generate media, start and provision (idempotent)
    scripts/fixture-servers.py reset     restore the saved state, dropping all watch history
    scripts/fixture-servers.py rewind    put watched marks and positions back, in a second or two
    scripts/fixture-servers.py status    show servers, item counts and the film guide
    scripts/fixture-servers.py verify    compare the libraries with fixture-servers-manifest.json
    scripts/fixture-servers.py down      delete the servers; media and saved states are kept
    scripts/fixture-servers.py launch-args plex|jellyfin|emby    app arguments for a direct session

The servers listen on loopback only and hold nothing private. Plex runs unclaimed, without an
account. `up` writes <backend>-live.env files that scripts/live-probe.sh --fixtures reads.

Needs only Docker and Python 3.9. Nothing large is in the repository: each machine generates the
media from fixture_media.py with a pinned image, and `up` fails if a server then reports a library
that differs from the checked-in manifest. Item IDs and tokens do differ between machines, so tests
must read them from state.json or the env files. After an intended change to the media, run
`reset`, then `verify --update`.

`up`, `reset`, `rewind` and `down` take turns when several run at once with the same cache directory.
"""
from __future__ import annotations

import argparse
import ast
import concurrent.futures
import dataclasses
import datetime
import difflib
import functools
import hashlib
import inspect
import json
import os
import shlex
import shutil
import subprocess
import sys
import textwrap
import time
import types
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

import fixture_media as media
from cache_lock import lock

CACHE = Path(os.environ.get("LABSTREAM_FIXTURE_CACHE", "~/.cache/labstream/fixture-servers")).expanduser()
MANIFEST = Path(__file__).with_name("fixture-servers-manifest.json")
LABEL = "org.labstream.fixture-server"
USER, PASSWORD = "fixture", "fixture-password"
JSON = {"Content-Type": "application/json", "Accept": "application/json"}
# Pinned by digest so results stay comparable. Update the version and digest together.
IMAGES = {
    "jellyfin": "jellyfin/jellyfin:12.4@sha256:fea863d0cd9ec445985d9c75fc6ed64e38a1d2766cf0c250a33d553f4fc1b771",
    "emby": "emby/embyserver@sha256:b5c1a00316672f54d91fbc96b8e5376d6a06590ddf728fcb7dd59976bbf8bab5",
    "plex": "plexinc/pms-docker:1.43.6.11212-fa660d0cd@sha256:78be67b5a53da4ca21c9c78614486b9e54a39715f2c4eb558b451c7ff49e02ff",
}
# Live transcoding would otherwise take every core. A fixed cap also keeps timings comparable.
SERVER_CPUS = 4
PORTS = {"jellyfin": (18096, 8096), "emby": (18097, 8096), "plex": (18098, 32400)}
LIBRARIES = [("Movies", "movies"), ("TV Shows", "tvshows"), ("Music", "music"), ("Catalog", "movies")]
# Where Docker Desktop, Homebrew and other installers put docker.
DOCKER_FOLDERS = [Path("/usr/local/bin"), Path("/opt/homebrew/bin"), Path.home() / ".docker/bin",
                  Path("/Applications/Docker.app/Contents/Resources/bin")]
FOLDERS = {"Movies": "Movies", "TV Shows": "Shows", "Music": "Music", "Catalog": "Catalog"}
EXPECTED = {"Movies": len(media.MOVIES), "TV Shows": len(media.SHOWS), "Music": len(media.ALBUMS),
            "Catalog": media.CATALOG_COUNT}


def base_url(backend: str) -> str:
    return f"http://127.0.0.1:{PORTS[backend][0]}" + ("/emby" if backend == "emby" else "")


def container(backend: str) -> str:
    return f"labstream-fixture-{backend}"


def find_docker() -> None:
    """A noninteractive command on a Mac often lacks Docker's folder, which also holds helpers docker needs."""
    if shutil.which("docker"):
        return
    for folder in DOCKER_FOLDERS:
        if (folder / "docker").is_file():
            os.environ["PATH"] = os.pathsep.join(filter(None, (os.environ.get("PATH"), str(folder))))
            return
    raise SystemExit("docker isn't on the PATH or in its usual folders, so the fixture servers can't be checked or started.")


def docker(*args: str, check: bool = True) -> str:
    try:
        result = subprocess.run(["docker", *args], capture_output=True, text=True)
    except FileNotFoundError:
        find_docker()
        result = subprocess.run(["docker", *args], capture_output=True, text=True)
    if check and result.returncode:
        raise SystemExit(f"docker {args[0]} failed: {result.stderr.strip()}")
    return result.stdout.strip()


def call(backend: str, path: str, method: str = "GET", body: object = None, headers: dict | None = None,
         query: dict | None = None) -> bytes:
    url = base_url(backend) + path + ("?" + urllib.parse.urlencode(query, doseq=True) if query else "")
    data = body if isinstance(body, bytes) else None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(url, data=data, method=method, headers={**JSON, **(headers or {})})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return response.read()
    except urllib.error.HTTPError as error:
        raise RuntimeError(f"{backend} {method} {path}: HTTP {error.code} {error.read()[:200]!r}") from error


def wait_for(what: str, check, timeout: float = 120, interval: float = 0.25):
    """Poll `check` until it returns a truthy value. Connection errors and `NotYet` mean not ready.

    Gives up after `timeout` seconds without a change, so a busy computer can take longer to scan.
    """
    deadline, last = time.monotonic() + timeout, None
    while time.monotonic() < deadline:
        try:
            if result := check():
                return result
        except (OSError, RuntimeError, ValueError) as error:
            result = error
        if repr(result) != repr(last):
            deadline, last = time.monotonic() + timeout, result
        time.sleep(interval)
    raise RuntimeError(f"Timed out waiting for {what}. Last result: {last!r}")


class NotYet(RuntimeError):
    """Carries the current progress into a timeout message."""


def expect(actual: dict, expected: dict) -> dict:
    if actual != expected:
        raise NotYet(f"have {actual}, want {expected}")
    return actual


# MARK: Jellyfin and Emby

def media_browser_headers(backend: str, token: str | None = None) -> dict:
    identity = 'Client="Labstream Fixtures", Device="host", DeviceId="labstream-fixtures", Version="1"'
    if backend == "emby":
        return {"X-Emby-Authorization": f"Emby {identity}"} | ({"X-Emby-Token": token} if token else {})
    return {"Authorization": f"MediaBrowser {identity}" + (f', Token="{token}"' if token else "")}


def provision_media_browser(backend: str) -> dict:
    wait_for(f"{backend} startup", lambda: json.loads(call(backend, "/System/Info/Public")).get("Id"))
    # Reading the initial user creates it, which the POST below requires.
    wait_for(f"{backend} setup", lambda: json.loads(call(backend, "/Startup/User")))
    call(backend, "/Startup/Configuration", "POST", {"UICulture": "en-US", "MetadataCountryCode": "US",
                                                      "PreferredMetadataLanguage": "en"})
    call(backend, "/Startup/User", "POST", {"Name": USER, "Password": PASSWORD})
    call(backend, "/Startup/Complete", "POST")
    session = json.loads(call(backend, "/Users/AuthenticateByName", "POST", {"Username": USER, "Pw": PASSWORD},
                              media_browser_headers(backend)))
    token, user = session["AccessToken"], session["User"]["Id"]
    headers = media_browser_headers(backend, token)
    for name, kind in LIBRARIES:
        path = f"/media/{FOLDERS[name]}"
        rich = name in ("Movies", "TV Shows")  # Seek previews for the films, not 1,500 catalog clips.
        options = {"EnableRealtimeMonitor": False, "EnableInternetProviders": False, "PathInfos": [{"Path": path}],
                   "EnableChapterImageExtraction": rich, "ExtractChapterImagesDuringLibraryScan": rich,
                   "EnableTrickplayImageExtraction": rich, "ExtractTrickplayImagesDuringLibraryScan": rich,
                   "TypeOptions": [{"Type": item, "MetadataFetchers": [], "ImageFetchers": []}
                                   for item in ("Movie", "Series", "Season", "Episode", "MusicAlbum", "MusicArtist", "Audio")]}
        query = {"name": name, "collectionType": kind, "paths": path, "refreshLibrary": "false"}
        body = {"LibraryOptions": options}
        if backend == "emby":
            query, body = None, {"Name": name, "CollectionType": kind, "Paths": [path], "RefreshLibrary": False} | body
        call(backend, "/Library/VirtualFolders", "POST", body, headers, query)
    call(backend, "/Library/Refresh", "POST", headers=headers)

    def items(**query) -> dict:
        return json.loads(call(backend, f"/Users/{user}/Items", headers=headers, query={"Recursive": "true", **query}))

    def complete() -> dict:
        views = {v["Name"]: v["Id"] for v in json.loads(call(backend, f"/Users/{user}/Views", headers=headers))["Items"]}
        kinds = {"Movies": "Movie", "TV Shows": "Series", "Music": "MusicAlbum", "Catalog": "Movie"}
        counts = {name: items(ParentId=views[name], IncludeItemTypes=kinds[name], Limit=0)["TotalRecordCount"]
                  for name in EXPECTED if name in views}
        counts["episodes"] = items(IncludeItemTypes="Episode", Limit=0)["TotalRecordCount"]
        return expect(counts, {**EXPECTED, "episodes": media.episode_count()})

    counts = wait_for(f"{backend} library scan", complete)
    wait_for(f"{backend} scan task", lambda: not any(
        task["State"] == "Running" for task in json.loads(call(backend, "/ScheduledTasks", headers=headers))
        if task.get("Key") == "RefreshLibrary"))
    films = {i["Name"]: i["Id"] for i in items(IncludeItemTypes="Movie", SearchTerm="", Limit=5000)["Items"]}
    episodes = {f"{i['ParentIndexNumber']}x{i['IndexNumber']}": i["Id"] for i in items(IncludeItemTypes="Episode")["Items"]
                if i["SeriesName"] == media.SHOWS[0].title}
    session = {"url": f"http://127.0.0.1:{PORTS[backend][0]}", "token": token, "user": user,
               "server": session["User"]["ServerId"], "counts": counts, "episodes": episodes,
               "movies": {movie.title: films[movie.title] for movie in media.MOVIES}}
    reset_progress(backend, session)
    return session


def progress(session: dict) -> tuple[list[str], list[str]]:
    """The items that start watched, and the items that start part-way through."""
    def episode(pair: tuple[int, int]) -> str:
        return session["episodes"]["{}x{}".format(*pair)]
    return ([session["movies"][media.WATCHED], *map(episode, media.WATCHED_EPISODES)],
            [session["movies"][media.IN_PROGRESS], episode(media.EPISODE_IN_PROGRESS)])


def reset_progress(backend: str, session: dict) -> None:
    """Put every film and the first show back to its starting watch state. Playing changes it."""
    watched, started = progress(session)
    every = [*session["movies"].values(), *session["episodes"].values()]
    if backend == "plex":
        library = {"identifier": "com.plexapp.plugins.library"}
        for key in every:
            call("plex", "/:/unscrobble", query=library | {"key": key})
        for key in watched:
            call("plex", "/:/scrobble", query=library | {"key": key})
        for key in started:
            call("plex", "/:/progress", query=library | {"key": key, "state": "stopped", "time": media.RESUME_SECONDS * 1000})

        def settled() -> bool:
            videos = [plex_xml(f"/library/metadata/{key}").find("Video") for key in every]
            return ({v.get("ratingKey") for v in videos if v.get("viewCount")} == set(watched)
                    and {v.get("ratingKey") for v in videos if v.get("viewOffset")} == set(started))
    else:
        headers = media_browser_headers(backend, session["token"])
        user = f"/Users/{session['user']}"
        for key in every:
            call(backend, f"{user}/PlayedItems/{key}", "DELETE", headers=headers)
        for key in watched:
            call(backend, f"{user}/PlayedItems/{key}", "POST", headers=headers)
        for key in started:
            call(backend, f"{user}/Items/{key}/UserData", "POST",
                 {"PlaybackPositionTicks": media.RESUME_SECONDS * 10_000_000}, headers)

        def settled() -> bool:
            data = {key: json.loads(call(backend, f"{user}/Items/{key}", headers=headers))["UserData"] for key in every}
            return ({key for key in every if data[key]["Played"]} == set(watched)
                    and {key for key in every if data[key]["PlaybackPositionTicks"]} == set(started))
    wait_for(f"{backend} watch state", settled)


# MARK: Plex

def plex_xml(path: str, method: str = "GET", **query) -> ET.Element:
    raw = call("plex", path, method, headers={"Accept": "application/xml"}, query=query or None)
    return ET.fromstring(raw) if raw.strip() else ET.Element("MediaContainer")


def configure_plex() -> None:
    # The pinned server can throttle its remux job just as a seek requests a new
    # segment, then leave that request unanswered. Let it prepare all of Amber Coast.
    # AVPlayer still has a shorter buffer and must fetch the chapter at 8:00.
    call("plex", "/:/prefs", "PUT", query={
        "FriendlyName": "Labstream Fixtures", "sendCrashReports": 0, "PublishServerOnPlexOnlineKey": 0,
        "DlnaEnabled": 0, "GdmEnabled": 0, "RelayEnabled": 0, "AcceptedEULA": 1, "OnDeckWindow": 16,
        "TranscoderThrottleBuffer": 600})


def provision_plex(root: Path) -> dict:
    machine = wait_for("plex startup", lambda: plex_xml("/identity").get("machineIdentifier"))
    configure_plex()
    # The "none" agent never looks titles up online.
    kinds = {"movies": ("movie", "Plex Movie"), "tvshows": ("show", "Plex TV Series"), "music": ("artist", "Plex Music")}
    keys = {}
    for name, kind in LIBRARIES:
        type_name, scanner = kinds[kind]
        created = plex_xml("/library/sections", "POST", name=name, type=type_name, scanner=scanner,
                           agent="tv.plex.agents.none", language="en-US", location=f"/media/{FOLDERS[name]}")
        keys[name] = created.find("Directory").get("key")

    def total(name: str, type_id: int) -> int:
        page = plex_xml(f"/library/sections/{keys[name]}/all", type=type_id,
                        **{"X-Plex-Container-Start": 0, "X-Plex-Container-Size": 0})
        return int(page.get("totalSize", 0))

    def complete() -> dict:
        counts = {name: total(name, type_id) for name, type_id in (("Movies", 1), ("TV Shows", 2), ("Music", 9), ("Catalog", 1))}
        counts["episodes"] = total("TV Shows", 4)
        # Without its online agent Plex lists the two Copper Lantern files as separate films.
        return expect(counts, {**EXPECTED, "Movies": EXPECTED["Movies"] + 1, "episodes": media.episode_count()})

    counts = wait_for("plex library scan", complete) | {"Movies": EXPECTED["Movies"]}
    wait_for("plex scanners", lambda: all(d.get("refreshing") == "0" for d in plex_xml("/library/sections").iter("Directory")))
    movies = plex_describe_movies(keys["Movies"], root)
    plex_describe_catalog(keys["Catalog"])
    plex_describe_episodes(keys["TV Shows"])
    plex_describe_tracks(keys["Music"])
    films = ",".join(movies[title] for title in media.COLLECTION_FILMS)
    plex_xml("/library/collections", "POST", type=1, title=media.COLLECTION, smart=0, sectionId=keys["Movies"],
             uri=f"server://{machine}/com.plexapp.plugins.library/library/metadata/{films}")
    episodes = {f"{v.get('parentIndex')}x{v.get('index')}": v.get("ratingKey")
                for v in plex_xml(f"/library/sections/{keys['TV Shows']}/all", type=4).iter("Video")
                if v.get("grandparentTitle").startswith(media.SHOWS[0].title)}
    shows = {d.get("title"): d.get("ratingKey") for d in plex_xml(f"/library/sections/{keys['TV Shows']}/all").iter("Directory")}
    session = {"url": base_url("plex"), "token": "fixture-token", "server": machine, "sections": keys, "counts": counts,
               "movies": movies, "shows": shows, "episodes": episodes}
    reset_progress("plex", session)
    return session


def plex_edit(section: str, key: str, type_id: int = 1, **fields: object) -> None:
    query = {"type": type_id, "id": key}
    for field, value in fields.items():
        query |= {f"{field}.value": value, f"{field}.locked": 1}
    call("plex", f"/library/sections/{section}/all", "PUT", query=query)


def plex_describe_catalog(section: str) -> None:
    videos = {v.get("title"): v.get("ratingKey") for v in plex_xml(f"/library/sections/{section}/all").iter("Video")}

    def describe(index: int) -> None:
        title, year = media.catalog_title(index)
        # Added in 2020, so the catalog doesn't crowd the films out of Recently Added.
        plex_edit(section, videos[f"{title} ({year})"], title=title, titleSort=title, year=year,
                  addedAt=1_577_836_800 + index * 60)

    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        list(pool.map(describe, range(media.CATALOG_COUNT)))


def plex_describe_episodes(section: str) -> None:
    """Plex gives some episodes the year they were scanned, and others none."""
    for episode in plex_xml(f"/library/sections/{section}/all", type=4).iter("Video"):
        show = next(show for show in media.SHOWS if episode.get("grandparentTitle").startswith(show.title))
        date = media.aired(show, int(episode.get("parentIndex")), int(episode.get("index")))
        plex_edit(section, episode.get("ratingKey"), type_id=4, year=date[:4], originallyAvailableAt=date)


def plex_describe_tracks(section: str) -> None:
    """Plex dates tracks by the year they were scanned, which would differ between machines."""
    years = {album: year for _, album, year, *_ in media.ALBUMS}
    for track in plex_xml(f"/library/sections/{section}/all", type=10).iter("Track"):
        plex_edit(section, track.get("ratingKey"), type_id=10, year=years[track.get("parentTitle")])


def plex_describe_movies(section: str, root: Path) -> dict[str, str]:
    """The "none" agent keeps the year in the title and ignores NFO files, so set the details here."""
    found = {}
    videos = {v.get("title"): v.get("ratingKey") for v in plex_xml(f"/library/sections/{section}/all").iter("Video")}
    versions = "Copper Lantern (2019)"
    videos[versions] = videos[f"{versions} - 1080p"]
    call("plex", f"/library/metadata/{videos[versions]}/merge", "PUT", query={"ids": videos[f"{versions} - 480p"]})
    for movie in media.MOVIES:
        name = f"{movie.title} ({movie.year})"
        key = videos[name]
        plex_edit(section, key, title=movie.title, titleSort=movie.title, year=movie.year,
                  originallyAvailableAt=f"{movie.year}-06-01",
                  addedAt=int(media.added(movie.title).timestamp()), summary=f"Synthetic fixture. {movie.proves}.")
        for kind, file in (("posters", "poster.jpg"), ("arts", "fanart.jpg")):
            call("plex", f"/library/metadata/{key}/{kind}", "POST", (root / "Movies" / name / file).read_bytes(),
                 {"Content-Type": "image/jpeg"})
        found[movie.title] = key
    return found


# MARK: manifest

def library_manifest(backend: str, session: dict) -> dict:
    """What the server reports about the library, without IDs, file dates, sizes or bit rates.
    Those vary between machines; everything listed here must not."""
    if backend == "plex":
        def tracks(item: ET.Element) -> list[str]:
            kinds = {"1": "video", "2": "audio", "3": "subtitle"}
            return [" ".join(filter(None, [kinds[s.get("streamType")], s.get("codec"), s.get("languageCode"), s.get("height"),
                                           s.get("channels") and f"{s.get('channels')}ch", s.get("colorTrc")]))
                    for s in item.iter("Stream") if s.get("streamType") in kinds]

        def film(key: str) -> dict:
            video = plex_xml(f"/library/metadata/{key}", includeChapters=1).find("Video")
            added = datetime.datetime.fromtimestamp(int(video.get("addedAt")), datetime.timezone.utc)
            return {"title": video.get("title"), "added": f"{added:%Y-%m-%d}", "year": int(video.get("year")), "seconds": round(int(video.get("duration")) / 1000),
                    "versions": sorted(tracks(version) for version in video.findall("Media")),
                    "chapters": len(video.findall("Chapter")), "watched": bool(video.get("viewCount")),
                    "resume": int(video.get("viewOffset", 0)) // 1000}

        def names(section: str, type_id: int, parent: str, tag: str) -> list[str]:
            page = plex_xml(f"/library/sections/{session['sections'][section]}/all", type=type_id)
            return sorted(" / ".join(filter(None, [i.get(parent), i.get("title"), i.get("year")])) for i in page.iter(tag))

        episodes = names("TV Shows", 4, "grandparentTitle", "Video")
        songs, catalog = names("Music", 10, "parentTitle", "Track"), names("Catalog", 1, "", "Video")
        collections = {c.get("title"): sorted(v.get("title") for v in plex_xml(f"/library/collections/{c.get('ratingKey')}/children").iter("Video"))
                       for c in plex_xml(f"/library/sections/{session['sections']['Movies']}/collections").iter("Directory")}
    else:
        collections = {}
        def fetch(path: str = "", **query) -> dict:
            return json.loads(call(backend, f"/Users/{session['user']}/Items{path}", query=query,
                                   headers=media_browser_headers(backend, session["token"])))

        def track(s: dict) -> str:
            return " ".join(str(part) for part in [
                s["Type"].lower(), s.get("Codec"), s.get("Language"), s.get("Height"),
                s.get("Channels") and f"{s['Channels']}ch", s.get("VideoRange")] if part)

        def film(key: str) -> dict:
            item = fetch(f"/{key}")
            return {"title": item["Name"], "added": item["DateCreated"][:10], "year": item["ProductionYear"], "seconds": round(item["RunTimeTicks"] / 10_000_000),
                    "versions": sorted([track(s) for s in source["MediaStreams"]] for source in item["MediaSources"]),
                    "chapters": len(item.get("Chapters", [])), "watched": item["UserData"]["Played"],
                    "resume": item["UserData"]["PlaybackPositionTicks"] // 10_000_000}

        def names(kind: str, *parents: str) -> list[str]:
            page = fetch(Recursive="true", IncludeItemTypes=kind, Fields="ProductionYear,Path", Limit=5000)["Items"]
            return sorted(" / ".join(str(i[k]) for k in (*parents, "Name", "ProductionYear") if i.get(k)) for i in page
                          if kind != "Movie" or i["Path"].startswith("/media/Catalog/"))

        episodes, songs, catalog = names("Episode", "SeriesName"), names("Audio", "Album"), names("Movie")
    return {"films": [film(session["movies"][movie.title]) for movie in media.MOVIES], "episodes": episodes, "songs": songs,
            "collections": collections, "catalog": {"count": len(catalog), "sha256": hashlib.sha256("\n".join(catalog).encode()).hexdigest()}}


def verify(state: dict, update: bool = False) -> int:
    with concurrent.futures.ThreadPoolExecutor(len(IMAGES)) as pool:
        found = dict(zip(IMAGES, pool.map(lambda backend: library_manifest(backend, state[backend]), IMAGES)))
    text = json.dumps(found, indent=1, sort_keys=True) + "\n"
    if update:
        MANIFEST.write_text(text)
        print(f"Wrote {MANIFEST.name}.")
        return 0
    expected = MANIFEST.read_text() if MANIFEST.exists() else ""
    if text == expected:
        print("Libraries match the manifest.")
        return 0
    print("Libraries differ from the manifest. Playback also changes watch state, so try `reset` first.")
    print("\n".join(difflib.unified_diff(expected.splitlines(), text.splitlines(), "manifest", "servers", lineterm="", n=2)))
    return 1


# MARK: lifecycle

def server_options(backend: str, root: Path | str) -> list[str]:
    """The Docker options that a server can notice. They are part of its revision, so add new ones here."""
    host, inner = PORTS[backend]
    # Loopback only: anyone who can reach these ports is an administrator.
    extra = ["-e", "ALLOWED_NETWORKS=0.0.0.0/0.0.0.0", "-e", "TZ=UTC"] if backend == "plex" else []
    return ["-p", f"127.0.0.1:{host}:{inner}", "-v", f"{root}:/media:ro", *extra]


def create(backend: str, root: Path) -> None:
    cpus = min(SERVER_CPUS, int(docker("info", "--format", "{{.NCPU}}")))
    docker("create", "--name", container(backend), "--label", LABEL, "--label", f"{LABEL}.revision={revision(backend)}",
           "--cpus", str(cpus), *server_options(backend, root), IMAGES[backend])


def setup_recipe(entry: types.FunctionType) -> dict[str, object]:
    """The source of a function, and of every function and value it uses from the scripts in this folder.

    Following the code keeps a new helper or constant from being forgotten.
    """
    found: dict[str, object] = {}

    def local(module: object) -> bool:
        return Path(getattr(module, "__file__", None) or "/").resolve().parent == Path(__file__).resolve().parent

    def visit(module: types.ModuleType, name: str) -> None:
        value, key = getattr(module, name), f"{Path(module.__file__).stem}.{name}"
        if key in found or name in WAITING or isinstance(value, types.ModuleType):
            return
        if not isinstance(value, (types.FunctionType, type)):
            found[key] = value
            return
        home = sys.modules.get(value.__module__)
        if not local(home):
            return  # Python's own.
        found[key] = inspect.getsource(value)
        for node in ast.walk(ast.parse(textwrap.dedent(found[key]))):
            if isinstance(node, ast.Name) and hasattr(home, node.id):
                visit(home, node.id)
            elif isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name):
                owner = getattr(home, node.value.id, None)
                if isinstance(owner, types.ModuleType) and local(owner):
                    visit(owner, node.attr)

    visit(sys.modules[entry.__module__], entry.__name__)
    return found


# How long to wait for a server doesn't change what it ends up with.
WAITING = {"wait_for"}
# Servers built while the hash covered the whole media file (#778), by the revision that describes the same
# media and setup today. Any real change gives a new revision, which is not listed, so they then need `up`.
BUILT_BEFORE = {
    "000aa38ea6cb": {"b2745571364a", "c635af529e78"},  # Jellyfin
    "c53663cae3c5": {"c5bed4f765c9", "24cdb0139cc4"},  # Emby
    "b454a6c427c2": {"c16527ef1244", "62d726b2d8ac"},  # Plex
}


@functools.cache  # Read the source once, so an edit during a run cannot change the key.
def revision(backend: str) -> str:
    """Identifies a provisioned state: the media, the server image and the code that set it up."""
    setup = setup_recipe(provision_plex if backend == "plex" else provision_media_browser)
    # JSON rejects a value it can't describe, instead of hashing something that differs per run.
    parts = [media.recipe_hash(IMAGES["jellyfin"]), IMAGES[backend], server_options(backend, "media"), setup,
             *map(inspect.getsource, (bring_up, save_snapshot))]
    return hashlib.sha256(json.dumps(parts, sort_keys=True, default=dataclasses.asdict).encode()).hexdigest()[:12]


def is_current(backend: str, found: str | None) -> bool:
    return found == revision(backend) or found in BUILT_BEFORE.get(revision(backend), ())


def all_current(live: dict[str, str]) -> bool:
    return set(live) == set(map(container, IMAGES)) and all(is_current(b, live[container(b)]) for b in IMAGES)


def snapshot(backend: str) -> Path:
    return CACHE / "states" / f"{backend}-{revision(backend)}"


def save_snapshot(backend: str, session: dict) -> None:
    """Archive /config with the server stopped, so its databases are complete on disk."""
    folder = snapshot(backend)
    partial = folder.with_suffix(".partial")
    shutil.rmtree(partial, ignore_errors=True)
    partial.mkdir(parents=True)
    docker("stop", "-t", "30", container(backend))
    with (partial / "config.tar").open("wb") as archive:
        subprocess.run(["docker", "cp", "-a", f"{container(backend)}:/config/.", "-"], stdout=archive, check=True)
    private_write(partial / "session.json", json.dumps(session))
    partial.rename(folder)
    docker("start", container(backend))


def restore_snapshot(backend: str) -> dict:
    folder = snapshot(backend)
    with (folder / "config.tar").open("rb") as archive:
        subprocess.run(["docker", "cp", "-a", "-", f"{container(backend)}:/config"], stdin=archive, check=True)
    docker("start", container(backend))
    return json.loads((folder / "session.json").read_text())


def wait_until_ready(backend: str, session: dict) -> None:
    if backend == "plex":
        wait_for("plex", lambda: plex_xml(f"/library/metadata/{session['movies']['Amber Coast']}").find("Video") is not None)
    else:
        path = f"/Users/{session['user']}/Items/{session['movies']['Amber Coast']}"
        wait_for(backend, lambda: json.loads(call(backend, path, headers=media_browser_headers(backend, session["token"]))))


def bring_up(backend: str, root: Path) -> dict:
    began, saved = time.monotonic(), snapshot(backend).is_dir()
    create(backend, root)
    if saved:
        session = restore_snapshot(backend)
    else:
        docker("start", container(backend))
        session = provision_plex(root) if backend == "plex" else provision_media_browser(backend)
        save_snapshot(backend, session)
    wait_until_ready(backend, session)
    print(f"{backend:<9} {'restored' if saved else 'provisioned'} in {time.monotonic() - began:.0f}s", flush=True)
    return session


def state_file() -> Path:
    return CACHE / "state.json"


def load_state() -> dict:
    return json.loads(state_file().read_text()) if state_file().exists() else {}


def running() -> dict[str, str]:
    rows = docker("ps", "--filter", f"label={LABEL}", "--format", f'{{{{.Names}}}} {{{{.Label "{LABEL}.revision"}}}}')
    return dict(row.split() for row in rows.splitlines())


def remove() -> None:
    media.remove_encoder(CACHE)
    names = docker("ps", "-aq", "--filter", f"label={LABEL}").split()
    if names:
        docker("rm", "-f", "-v", *names)
    state_file().unlink(missing_ok=True)


def private_write(path: Path, content: str) -> None:
    """Replace the file in one step, so a killed run cannot leave half of it."""
    path.parent.mkdir(parents=True, exist_ok=True)
    partial = path.with_name(f"{path.name}.partial")
    partial.unlink(missing_ok=True)
    partial.touch(mode=0o600)
    partial.write_text(content)
    os.replace(partial, path)


def discard(folder: Path) -> None:
    """Delete a generated folder. It loses its final name first, so a killed run cannot leave part of it there."""
    partial = folder.with_suffix(".partial")
    if folder != partial:
        if partial.exists():
            shutil.rmtree(partial)
        folder.rename(partial)
    if partial.exists():
        shutil.rmtree(partial)


def env_files(state: dict) -> dict[str, dict[str, str]]:
    plex, jellyfin, emby = state["plex"], state["jellyfin"], state["emby"]
    movie = lambda title: f"/library/metadata/{plex['movies'][title]}"  # noqa: E731
    return {
        "plex": {
            "PLEX_LIVE_SERVER": plex["url"], "PLEX_LIVE_TOKEN": plex["token"],
            "PLEX_LIVE_METADATA_KEY": movie("Amber Coast"),
            "PLEX_LIVE_HDR_METADATA_KEY": movie("Basalt Ridge"),
            "PLEX_LIVE_SUBTITLE_METADATA_KEY": movie("Fen Light"),
            "PLEX_LIVE_SIDECAR_SUBTITLE_METADATA_KEY": movie("Amber Coast"),
            "PLEX_LIVE_SUBTITLE_OFF_QUERY": "Fen Light", "PLEX_LIVE_SECTION_KEY": plex["sections"]["Movies"],
            "PLEX_LIVE_SHOW_METADATA_KEY": f"/library/metadata/{plex['shows']['Atlas Station']}",
            "PLEX_LIVE_OFFLINE_FILE": f"{state['media']}/Movies/Amber Coast (2020)/Amber Coast (2020).mp4",
            "PLEX_LIVE_PLAYQUEUE_METADATA_KEY": movie("Amber Coast"),
            "PLEX_LIVE_PLAYQUEUE_NEXT_METADATA_KEY": movie("Echo Valley"),
            "PLEX_LIVE_TIMELINE_OFFSET_SECONDS": "120", "PLEX_LIVE_OFFSET_SECONDS": "300"},
        "jellyfin": {
            "JELLYFIN_SERVER_URL": jellyfin["url"], "JELLYFIN_ACCESS_TOKEN": jellyfin["token"],
            "JELLYFIN_USER_ID": jellyfin["user"], "JELLYFIN_LIVE_ITEM_ID": jellyfin["movies"]["Amber Coast"],
            "JELLYFIN_LIVE_ALLOW_TIMELINE_WRITE": "1", "JELLYFIN_LIVE_TIMELINE_OFFSET_SECONDS": "120"},
        "emby": {
            "EMBY_LIVE_SERVER": emby["url"], "EMBY_LIVE_TOKEN": emby["token"], "EMBY_LIVE_USER_ID": emby["user"],
            "EMBY_LIVE_ITEM_ID": emby["movies"]["Amber Coast"],
            "EMBY_LIVE_SUBTITLE_ITEM_ID": emby["movies"]["Fen Light"],
            "EMBY_LIVE_ALLOW_TIMELINE_WRITE": "1", "EMBY_LIVE_TIMELINE_OFFSET_SECONDS": "120"},
    }


def write_env_files(state: dict) -> None:
    for backend, values in env_files(state).items():
        private_write(CACHE / f"{backend}-live.env", "".join(f"{k}={shlex.quote(v)}\n" for k, v in values.items()))


def up() -> int:
    for backend in IMAGES:
        revision(backend)  # Reads the source now. Encoding takes minutes, and an edit meanwhile must not count.
    if state_file().exists() and all_current(running()):
        write_env_files(load_state())  # Newer code can add variables without needing new servers.
        print("Fixture servers are already up.")
        return 0
    remove()
    with concurrent.futures.ThreadPoolExecutor(len(IMAGES)) as pool:
        list(pool.map(lambda image: docker("images", "-q", image) or docker("pull", "-q", image), IMAGES.values()))
        root = media.ensure(CACHE, IMAGES["jellyfin"])
        jobs = {backend: pool.submit(bring_up, backend, root) for backend in IMAGES}
        state = {backend: job.result() for backend, job in jobs.items()} | {"media": str(root)}
    # Outdated generated files, once nothing mounts them.
    keep = {root, *map(snapshot, IMAGES)}
    for stale in [*CACHE.glob("media-*"), *CACHE.glob("states/*")]:
        if stale not in keep:
            discard(stale)
    write_env_files(state)
    private_write(state_file(), json.dumps(state, indent=2))
    print(f"Sign in with {USER} / {PASSWORD}. Plex has no account; use launch-args plex.")
    return verify(state)


def launch_args(backend: str) -> list[str]:
    session = load_state().get(backend)
    if not session:
        raise SystemExit("Run scripts/fixture-servers.py up first.")
    args = ["--fixture-server-backend", backend, "--fixture-server-url", session["url"],
            "--fixture-server-token", session["token"], "--fixture-server-id", session["server"]]
    if backend != "plex":
        args += ["--fixture-server-user", session["user"]]
    return args


def status() -> int:
    live, state = running(), load_state()
    for backend in IMAGES:
        found = live.get(container(backend))
        label = ("down" if found is None else "outdated, run up" if not is_current(backend, found)
                 else "up" if backend in state else "incomplete, run up")
        counts = ", ".join(f"{k} {v}" for k, v in state.get(backend, {}).get("counts", {}).items())
        print(f"{backend:<9} {label:<17} {base_url(backend):<29} {counts}")
    if not state or not all_current(live):
        print("Run scripts/fixture-servers.py up first.", file=sys.stderr)
        return 1
    print("\nFilms")
    for movie in media.MOVIES:
        print(f"  {movie.title:<15} {movie.proves}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["up", "reset", "rewind", "status", "verify", "down", "launch-args"])
    parser.add_argument("backend", nargs="?", choices=list(IMAGES))
    parser.add_argument("--update", action="store_true", help="verify: rewrite the manifest from the running servers")
    args = parser.parse_args()
    if args.update and args.command != "verify":
        parser.error("--update belongs to verify")
    if (args.command == "launch-args") != (args.backend is not None):
        parser.error("launch-args takes one backend; the other commands take none")
    if args.command == "launch-args":
        print("\n".join(launch_args(args.backend)))
        return 0
    if args.command in ("up", "reset", "status", "down"):  # The others only talk to the servers.
        find_docker()
    if args.command == "status":
        return status()
    if args.command == "verify":
        if not load_state():
            raise SystemExit("Run scripts/fixture-servers.py up first.")
        return verify(load_state(), args.update)
    with lock(CACHE, f"fixture-servers.py {args.command}"):
        if args.command == "rewind":
            state = load_state()
            if not state:
                raise SystemExit("Run scripts/fixture-servers.py up first.")
            with concurrent.futures.ThreadPoolExecutor(len(IMAGES)) as pool:
                list(pool.map(lambda backend: reset_progress(backend, state[backend]), IMAGES))
            return 0
        if args.command in ("down", "reset"):
            remove()
        return up() if args.command in ("up", "reset") else 0


if __name__ == "__main__":
    sys.exit(main())
