#!/usr/bin/env python3
"""Archive, validate, upload, and select coordinated Labstream TestFlight builds.

Subcommands (run in this order; each is safe to rerun):

  preflight      clean public source, version/build per scheme, App Store profiles,
                 Apple Distribution identity, and (with credentials) that the
                 version/build has not already been uploaded.
  archive        preflight, then one manual-distribution-signed Release archive per
                 platform into Xcode's Organizer archive folder.
  validate       inspect the archives: identity, version/build, clean source slug,
                 signature, profile, entitlements, and privacy manifests.
  upload --yes   upload validated archives to App Store Connect with the API key.
                 --internal-only restricts the builds to internal testers for good.
  status         read-only processing, audience, TestFlight group, and version-selection state.
  select-build   show which platform versions would change; --yes attaches the build.
                 Refuses builds that are not App Store eligible.
  distribute     add processed builds to an internal TestFlight group (--group, --yes).
  ship --yes     on-demand continuous build: archive, validate, upload, wait, distribute,
                 then prune old archives.
  prune-archives keep the newest uploaded archive sets plus any build attached to an App
                 Store version; --yes deletes the rest.

--build-number auto stamps the commit count of HEAD as CFBundleVersion, so an on-demand
upload does not need a version-bump commit. Without it the project's
CURRENT_PROJECT_VERSION is used.

--version stamps CFBundleShortVersionString the same way. Pass the same --version and
--build-number to every step of one build set, including retries.

App Review submission is intentionally not implemented.

The App Store Connect API key is read from 1Password at run time. Set
LABSTREAM_ASC_OP_ITEM (an op://<vault>/<item> reference to an item with key_id,
issuer_id, app_id fields and the PEM private key in its notes) in the environment
or in the gitignored scripts/asc.local.env. Alternatively set LABSTREAM_ASC_KEY_ID,
LABSTREAM_ASC_ISSUER_ID, LABSTREAM_ASC_APP_ID, and LABSTREAM_ASC_KEY_PATH. Set
LABSTREAM_OP_SA_KEYCHAIN_SERVICE to read a read-only 1Password service account token
from the login Keychain so unattended runs do not trigger 1Password prompts. The key
is written only to a private temporary file that is removed when the command exits.
Account identifiers are masked in output; pass --verbose to show them.
"""
from __future__ import annotations

import argparse
import base64
import contextlib
import datetime as dt
import importlib.util
import json
import os
import pathlib
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from typing import Any, Callable, Generator

REPO = pathlib.Path(__file__).resolve().parents[1]
BUNDLE_ID = "org.labstream.Labstream"
PROJECT = "Labstream.xcodeproj"
LOCAL_ENV = REPO / "scripts" / "asc.local.env"
ARCHIVES_ROOT = pathlib.Path.home() / "Library/Developer/Xcode/Archives"
ARCHIVE_SETS_TO_KEEP = 3
DERIVED_DATA = REPO / "build" / "DerivedData-archive"
PROFILE_DIRS = [
    pathlib.Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
    pathlib.Path.home() / "Library/MobileDevice/Provisioning Profiles",
]
API_ROOT = "https://api.appstoreconnect.apple.com"
PROFILE_EXPIRY_WARN_DAYS = 30
# Apple rejects a Mac installer whose signed files only their owner can read, so Xcode never
# inherits a restrictive umask. The API key keeps its own explicit 0700/0600 modes.
XCODE_UMASK = 0o022
INTERNAL_ONLY_OPTION = "testFlightInternalTestingOnly"
INTERNAL_ONLY = "INTERNAL_ONLY"
APP_STORE_ELIGIBLE = "APP_STORE_ELIGIBLE"


@dataclass(frozen=True)
class Platform:
    key: str
    scheme: str
    destination: str
    profile_platforms: frozenset[str]
    asc_platform: str
    macos: bool = False


PLATFORMS: dict[str, Platform] = {
    p.key: p
    for p in (
        Platform("visionos", "Labstream", "generic/platform=visionOS", frozenset({"xrOS", "visionOS"}), "VISION_OS"),
        Platform("ios", "LabstreamMobile", "generic/platform=iOS", frozenset({"iOS"}), "IOS"),
        Platform("tvos", "LabstreamTV", "generic/platform=tvOS", frozenset({"tvOS"}), "TV_OS"),
        Platform("macos", "LabstreamMac", "generic/platform=macOS", frozenset({"OSX"}), "MAC_OS", macos=True),
    )
}


class ReleaseError(RuntimeError):
    pass


class APIError(ReleaseError):
    """An App Store Connect HTTP error; `status` lets read-only callers degrade gracefully."""

    def __init__(self, message: str, status: int) -> None:
        super().__init__(message)
        self.status = status


# --- Output and redaction ------------------------------------------------------


class Redactor:
    """Masks account identifiers in anything this script prints."""

    def __init__(self, verbose: bool = False) -> None:
        self.verbose = verbose
        self.secrets: set[str] = set()

    def add(self, *values: str) -> None:
        for value in values:
            if value and len(value) >= 4:
                self.secrets.add(value)

    @staticmethod
    def mask(value: str) -> str:
        return value if len(value) <= 4 else f"{value[:2]}…{value[-2:]}"

    def __call__(self, text: str, *, force: bool = False) -> str:
        if self.verbose and not force:
            return text
        for secret in sorted(self.secrets, key=len, reverse=True):
            text = text.replace(secret, self.mask(secret))
        return text


REDACT = Redactor()


def say(message: str = "") -> None:
    print(REDACT(message), flush=True)


def warn(message: str) -> None:
    print(REDACT(f"warning: {message}"), file=sys.stderr, flush=True)


def run(cmd: list[str], *, cwd: pathlib.Path = REPO, check: bool = True, **kw: Any) -> subprocess.CompletedProcess:
    result = subprocess.run(cmd, cwd=cwd, text=True, capture_output=True, **kw)
    if check and result.returncode != 0:
        tail = "\n".join((result.stdout + result.stderr).strip().splitlines()[-40:])
        raise ReleaseError(f"{cmd[0]} failed ({result.returncode}):\n{tail}")
    return result


# --- Credentials ---------------------------------------------------------------


@dataclass
class Credentials:
    key_id: str
    issuer_id: str
    app_id: str
    private_key_pem: str = field(repr=False)


def read_local_env(path: pathlib.Path = LOCAL_ENV) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip().strip("'\"")
    return values


def setting(name: str, local: dict[str, str]) -> str:
    return os.environ.get(name) or local.get(name, "")


def extract_pem(text: str) -> str:
    match = re.search(r"-----BEGIN PRIVATE KEY-----.*?-----END PRIVATE KEY-----", text.replace("\\n", "\n"), re.S)
    if not match:
        raise ReleaseError("App Store Connect private key not found (expected a PEM PRIVATE KEY block)")
    lines = [line.strip() for line in match.group(0).splitlines() if line.strip()]
    return "\n".join(lines) + "\n"


def parse_op_item(item: dict[str, Any]) -> Credentials:
    fields = {f.get("label"): f.get("value") or "" for f in item.get("fields", [])}
    missing = [name for name in ("key_id", "issuer_id", "app_id") if not fields.get(name)]
    if missing:
        raise ReleaseError(f"1Password item is missing field(s): {', '.join(missing)}")
    pem_source = fields.get("private_key") or fields.get("notesPlain") or ""
    return Credentials(fields["key_id"], fields["issuer_id"], fields["app_id"], extract_pem(pem_source))


def op_environment(local: dict[str, str]) -> dict[str, str]:
    """Use a read-only 1Password service account token from the login Keychain when configured.

    The desktop-app integration prompts for every new terminal session; a service account
    token does not. The token is passed only to the `op` child process.
    """
    env = dict(os.environ)
    service = setting("LABSTREAM_OP_SA_KEYCHAIN_SERVICE", local)
    if service and not env.get("OP_SERVICE_ACCOUNT_TOKEN"):
        token = subprocess.run(
            ["security", "find-generic-password", "-a", os.environ.get("USER", ""), "-s", service, "-w"],
            text=True, capture_output=True,
        )
        if token.returncode != 0 or not token.stdout.strip():
            raise ReleaseError(f"Keychain has no 1Password service account token under service {service!r}")
        env["OP_SERVICE_ACCOUNT_TOKEN"] = token.stdout.strip()
    return env


def load_credentials() -> Credentials:
    creds = optional_credentials()
    if creds is None:
        raise ReleaseError(
            "App Store Connect credentials are not configured; set LABSTREAM_ASC_OP_ITEM "
            "in scripts/asc.local.env (gitignored)"
        )
    return creds


def optional_credentials() -> Credentials | None:
    local = read_local_env()
    item_ref = setting("LABSTREAM_ASC_OP_ITEM", local)
    if item_ref:
        match = re.fullmatch(r"op://([^/]+)/([^/]+)/?", item_ref)
        if not match:
            raise ReleaseError("LABSTREAM_ASC_OP_ITEM must look like op://<vault>/<item>")
        vault, item = match.groups()
        if not shutil.which("op"):
            raise ReleaseError("1Password CLI `op` is not installed")
        result = subprocess.run(
            ["op", "item", "get", item, "--vault", vault, "--format", "json", "--reveal"],
            text=True, capture_output=True, env=op_environment(local),
        )
        if result.returncode != 0:
            raise ReleaseError("could not read the App Store Connect key from 1Password (approve the prompt or run `op signin`)")
        creds = parse_op_item(json.loads(result.stdout))
    else:
        key_path = setting("LABSTREAM_ASC_KEY_PATH", local)
        key_id = setting("LABSTREAM_ASC_KEY_ID", local)
        issuer_id = setting("LABSTREAM_ASC_ISSUER_ID", local)
        app_id = setting("LABSTREAM_ASC_APP_ID", local)
        if not (key_path and key_id and issuer_id and app_id):
            return None
        REDACT.add(key_id, issuer_id, app_id)
        creds = Credentials(key_id, issuer_id, app_id, extract_pem(pathlib.Path(key_path).expanduser().read_text()))
    REDACT.add(creds.key_id, creds.issuer_id, creds.app_id)
    return creds


@contextlib.contextmanager
def private_key_file(creds: Credentials) -> Generator[pathlib.Path, None, None]:
    """Materialize the key for tools that need a path; always removed afterwards."""
    directory = pathlib.Path(tempfile.mkdtemp(prefix="ls-asc-"))
    try:
        os.chmod(directory, 0o700)
        path = directory / "signing-key.p8"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as handle:
            handle.write(creds.private_key_pem)
        yield path
    finally:
        shutil.rmtree(directory, ignore_errors=True)


# --- App Store Connect API -----------------------------------------------------


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw_signature(der: bytes, size: int = 32) -> bytes:
    """Convert an ASN.1 DER ECDSA signature into the JOSE r||s form."""
    if len(der) < 8 or der[0] != 0x30:
        raise ValueError("not a DER ECDSA signature")
    index = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    parts = []
    for _ in range(2):
        if der[index] != 0x02:
            raise ValueError("malformed DER integer")
        length = der[index + 1]
        value = der[index + 2 : index + 2 + length].lstrip(b"\x00")
        if len(value) > size:
            raise ValueError("DER integer too large")
        parts.append(value.rjust(size, b"\x00"))
        index += 2 + length
    return parts[0] + parts[1]


def make_jwt(creds: Credentials, key_path: pathlib.Path, now: int | None = None) -> str:
    now = int(time.time()) if now is None else now
    header = {"alg": "ES256", "kid": creds.key_id, "typ": "JWT"}
    payload = {"iss": creds.issuer_id, "iat": now, "exp": now + 15 * 60, "aud": "appstoreconnect-v1"}
    signing_input = f"{b64url(json.dumps(header, separators=(',', ':')).encode())}.{b64url(json.dumps(payload, separators=(',', ':')).encode())}"
    der = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key_path)],
        input=signing_input.encode(), capture_output=True, check=True,
    ).stdout
    return f"{signing_input}.{b64url(der_to_raw_signature(der))}"


def build_components(version: str) -> tuple[int, ...]:
    """Compare CFBundleVersion numerically, treating omitted components as zero."""
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", version):
        raise ReleaseError("expected a build number with one to three numeric components")
    components = tuple(map(int, version.split(".")))
    return components + (0,) * (3 - len(components))


class ASCClient:
    def __init__(self, token: str, app_id: str) -> None:
        self.token = token
        self.app_id = app_id

    def request(self, method: str, path: str, params: dict[str, str] | None = None, body: Any = None) -> Any:
        url = API_ROOT + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode(errors="replace")
            with contextlib.suppress(Exception):
                detail = "; ".join(e.get("detail") or e.get("title", "") for e in json.loads(detail)["errors"])
            raise APIError(f"App Store Connect API {method} {path} -> HTTP {exc.code}: {detail}", exc.code) from None
        return json.loads(raw) if raw else None

    def highest_build(self, version: str | None, platform: Platform) -> str:
        """Highest build across all upload pages for this platform and version (None: every version)."""
        params = {
            "filter[app]": self.app_id,
            "filter[preReleaseVersion.platform]": platform.asc_platform,
            "sort": "-uploadedDate",
            "fields[builds]": "version",
            "limit": "200",
        }
        if version is not None:
            params["filter[preReleaseVersion.version]"] = version
        res = self.request("GET", "/v1/builds", params)
        highest = "0"
        while True:
            for build in res["data"]:
                version_number = build["attributes"]["version"]
                if build_components(version_number) > build_components(highest):
                    highest = version_number
            next_url = res.get("links", {}).get("next")
            if not next_url:
                return highest
            if not next_url.startswith(API_ROOT + "/v1/builds?"):
                raise ReleaseError("unexpected App Store Connect builds pagination URL")
            res = self.request("GET", next_url.removeprefix(API_ROOT))

    def builds(self, version: str, build: str, platform: Platform) -> list[dict[str, Any]]:
        res = self.request("GET", "/v1/builds", {
            "filter[app]": self.app_id,
            "filter[version]": build,
            "filter[preReleaseVersion.version]": version,
            "filter[preReleaseVersion.platform]": platform.asc_platform,
            "include": "buildBetaDetail",
            "fields[builds]": "version,processingState,uploadedDate,expired,buildAudienceType,buildBetaDetail",
            "fields[buildBetaDetails]": "internalBuildState,externalBuildState",
        })
        details = {i["id"]: i["attributes"] for i in res.get("included", []) if i["type"] == "buildBetaDetails"}
        out = []
        for item in res["data"]:
            rel = ((item.get("relationships") or {}).get("buildBetaDetail") or {}).get("data") or {}
            out.append({"id": item["id"], **item["attributes"], "beta": details.get(rel.get("id"), {})})
        return out

    def upload_state(self, version: str, build: str, platform: Platform) -> str | None:
        """Delivery state from `buildUploads`, which knows a build before `/v1/builds` lists it.

        A retry can leave several records for one build. Any delivered one counts first; a state
        this script does not know may mean delivered. Otherwise the newest attempt counts.
        """
        res = self.request("GET", f"/v1/apps/{self.app_id}/buildUploads", {
            "filter[cfBundleShortVersionString]": version,
            "filter[cfBundleVersion]": build,
            "filter[platform]": platform.asc_platform,
            "fields[buildUploads]": "cfBundleVersion,createdDate,state",
            "limit": "200",
        })
        attempts = [item.get("attributes") or {} for item in res["data"]]
        attempts.sort(key=lambda a: a.get("createdDate") or "", reverse=True)
        states = [(a.get("state") or {}).get("state") or "UNKNOWN" for a in attempts]
        delivered = [state for state in states if state not in ("AWAITING_UPLOAD", "FAILED")]
        return next(iter(delivered or states), None)

    def beta_groups(self, build_id: str) -> list[str]:
        res = self.request("GET", "/v1/betaGroups", {"filter[builds]": build_id, "fields[betaGroups]": "name"})
        return [g["attributes"]["name"] for g in res["data"]]

    def app_store_version(self, version: str, platform: Platform) -> dict[str, Any] | None:
        res = self.request("GET", f"/v1/apps/{self.app_id}/appStoreVersions", {
            "filter[platform]": platform.asc_platform,
            "filter[versionString]": version,
            "fields[appStoreVersions]": "versionString,platform,appStoreState,build",
            "include": "build",
        })
        if not res["data"]:
            return None
        item = res["data"][0]
        rel = ((item.get("relationships") or {}).get("build") or {}).get("data") or {}
        return {"id": item["id"], **item["attributes"], "build_id": rel.get("id")}

    def build_label(self, build_id: str) -> str:
        res = self.request("GET", f"/v1/builds/{build_id}", {
            "include": "preReleaseVersion", "fields[builds]": "version,preReleaseVersion",
            "fields[preReleaseVersions]": "version",
        })
        pre = next((i["attributes"]["version"] for i in res.get("included", [])), "?")
        return f"{pre} ({res['data']['attributes']['version']})"

    def build_exists(self, version: str, build: str) -> bool:
        res = self.request("GET", "/v1/builds", {
            "filter[app]": self.app_id, "filter[version]": build,
            "filter[preReleaseVersion.version]": version, "fields[builds]": "version", "limit": "1",
        })
        return bool(res["data"])

    def attached_builds(self) -> set[tuple[str, str]]:
        """(version, build) pairs attached to any App Store version on any platform."""
        res = self.request("GET", f"/v1/apps/{self.app_id}/appStoreVersions", {
            "fields[appStoreVersions]": "versionString,build", "include": "build", "limit": "200",
        })
        out = set()
        for item in res["data"]:
            rel = ((item.get("relationships") or {}).get("build") or {}).get("data") or {}
            if rel.get("id"):
                label = self.build_label(rel["id"])
                match = re.fullmatch(r"(.+) \((.+)\)", label)
                if match:
                    out.add((match.group(1), match.group(2)))
        return out

    def group_id(self, name: str) -> str:
        res = self.request("GET", f"/v1/apps/{self.app_id}/betaGroups", {
            "fields[betaGroups]": "name,isInternalGroup", "limit": "200",
        })
        matches = [g for g in res["data"] if g["attributes"]["name"] == name]
        if not matches:
            raise ReleaseError(f"no TestFlight group named {name!r}; create it in App Store Connect first")
        if not matches[0]["attributes"].get("isInternalGroup"):
            raise ReleaseError(f"{name!r} is an external group; external distribution needs Beta App Review")
        return matches[0]["id"]

    def add_to_group(self, group_id: str, build_id: str) -> None:
        self.request("POST", f"/v1/betaGroups/{group_id}/relationships/builds",
                     body={"data": [{"type": "builds", "id": build_id}]})

    def select_build(self, version_id: str, build_id: str) -> None:
        self.request("PATCH", f"/v1/appStoreVersions/{version_id}/relationships/build",
                     body={"data": {"type": "builds", "id": build_id}})


@contextlib.contextmanager
def asc_client(creds: Credentials) -> Generator[ASCClient, None, None]:
    with private_key_file(creds) as key_path:
        yield ASCClient(make_jwt(creds, key_path), creds.app_id)


# --- Source, versions, signing -------------------------------------------------


def source_state(allow_unpublished: bool) -> dict[str, str]:
    if run(["git", "status", "--porcelain", "--untracked-files=no"]).stdout.strip():
        raise ReleaseError("tracked files have uncommitted changes; release archives must come from a clean commit")
    slug = next(
        line.split("=", 1)[1] for line in run(["scripts/build-version-args.sh"]).stdout.splitlines()
        if line.startswith("LABSTREAM_BUILD_SLUG=")
    )
    if not slug.endswith("-clean"):
        raise ReleaseError(f"build slug {slug} is not clean (untracked app sources or assets?)")
    head = run(["git", "rev-parse", "HEAD"]).stdout.strip()
    published = run(["git", "merge-base", "--is-ancestor", "HEAD", "origin/main"], check=False).returncode == 0
    if not published and not allow_unpublished:
        raise ReleaseError("HEAD is not on origin/main; release from published source (or pass --allow-unpublished)")
    return {"head": head, "slug": slug}


def scheme_versions(platform: Platform) -> dict[str, str]:
    out = run(["xcodebuild", "-project", PROJECT, "-scheme", platform.scheme, "-configuration", "Release",
               "-showBuildSettings", "-json"]).stdout
    for entry in json.loads(out):
        if entry.get("target") == platform.scheme:
            s = entry["buildSettings"]
            return {"version": s["MARKETING_VERSION"], "build": s["CURRENT_PROJECT_VERSION"],
                    "bundle_id": s["PRODUCT_BUNDLE_IDENTIFIER"]}
    raise ReleaseError(f"no build settings for target {platform.scheme}")


def installed_identity_sha1s() -> set[str]:
    out = run(["security", "find-identity", "-p", "codesigning", "-v"]).stdout
    return {m.group(1).upper() for m in re.finditer(r"\b([0-9A-Fa-f]{40})\b", out)}


def installer_identity(team: str, listing: str | None = None) -> str:
    """SHA-1 of the Mac installer identity that signs the App Store .pkg for this team."""
    listing = listing if listing is not None else run(["security", "find-identity", "-v"]).stdout
    for line in listing.splitlines():
        match = re.search(r'\b([0-9A-Fa-f]{40})\s+"(3rd Party Mac Developer Installer|Mac Installer Distribution):.*\((\w+)\)"', line)
        if match and match.group(3) == team:
            return match.group(1).upper()
    raise ReleaseError("no Mac installer signing identity (3rd Party Mac Developer Installer) for the team is installed")


def _profile_helper():
    spec = importlib.util.spec_from_file_location("profile_info", REPO / "scripts" / "provisioning-profile-info.py")
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@dataclass
class Profile:
    name: str
    uuid: str
    team: str
    platforms: frozenset[str]
    expires: dt.datetime
    cert_sha1s: list[str]
    path: pathlib.Path
    xcode_managed: bool = False


def app_store_profiles(dirs: list[pathlib.Path] | None = None) -> list[Profile]:
    helper = _profile_helper()
    found: dict[str, Profile] = {}
    for root in dirs or PROFILE_DIRS:
        for path in sorted(root.glob("*.mobileprovision")) + sorted(root.glob("*.provisionprofile")) if root.is_dir() else []:
            try:
                data = helper.decode_profile(path)
            except Exception:
                continue
            ent = data.get("Entitlements") or {}
            team = (data.get("TeamIdentifier") or [""])[0]
            app_id = ent.get("application-identifier") or ent.get("com.apple.application-identifier") or ""
            expires = data.get("ExpirationDate")
            # macOS distribution profiles omit get-task-allow; development ones set a true flag.
            debuggable = ent.get("get-task-allow", ent.get("com.apple.security.get-task-allow"))
            if (app_id != f"{team}.{BUNDLE_ID}" or debuggable is True
                    or ("get-task-allow" not in ent and not path.suffix == ".provisionprofile")
                    or data.get("ProvisionedDevices") or data.get("ProvisionsAllDevices")
                    or not isinstance(expires, dt.datetime)):
                continue
            if expires.tzinfo is None:
                expires = expires.replace(tzinfo=dt.timezone.utc)
            found[data["UUID"]] = Profile(
                data.get("Name", ""), data["UUID"], team, frozenset(data.get("Platform") or []), expires,
                helper.cert_sha1s(data.get("DeveloperCertificates") or []), path,
                bool(data.get("IsXcodeManaged")),
            )
    return list(found.values())


def choose_profile(profiles: list[Profile], platform: Platform, identities: set[str],
                   now: dt.datetime | None = None) -> tuple[Profile, str]:
    now = now or dt.datetime.now(dt.timezone.utc)
    usable = []
    managed_only = False
    for profile in profiles:
        if not (profile.platforms & platform.profile_platforms) or profile.expires <= now:
            continue
        if profile.xcode_managed:
            # Archives sign manually, and Xcode refuses an Xcode-managed profile under manual signing.
            managed_only = managed_only or any(sha.upper() in identities for sha in profile.cert_sha1s)
            continue
        certs = [sha for sha in profile.cert_sha1s if sha.upper() in identities]
        if certs:
            usable.append((profile, certs[0].upper()))
    if not usable and managed_only:
        raise ReleaseError(
            f"only Xcode-managed App Store profiles for {BUNDLE_ID} on {platform.key} match the installed "
            "certificate; archives sign manually, so create a manually managed App Store profile in the "
            "Apple Developer portal (or with the App Store Connect API) and install it"
        )
    if not usable:
        raise ReleaseError(
            f"no unexpired App Store distribution profile for {BUNDLE_ID} on {platform.key} whose "
            "certificate is installed; download it in Xcode or the Apple Developer portal"
        )
    return max(usable, key=lambda pair: pair[0].expires)


@dataclass
class Plan:
    platform: Platform
    version: str
    build: str
    profile: Profile
    identity: str
    installer: str = ""

    @property
    def team(self) -> str:
        return self.profile.team


def build_number(args: argparse.Namespace) -> str | None:
    """Resolve --build-number: None keeps the project's value; auto uses the commit count."""
    value = getattr(args, "build_number", None)
    if not value:
        return None
    if value == "auto":
        return run(["git", "rev-list", "--count", "HEAD"]).stdout.strip()
    if not value.isdigit():
        raise ReleaseError("--build-number must be a positive integer or `auto`")
    return value


def marketing_version(args: argparse.Namespace) -> str | None:
    """Resolve --version: None keeps the project's MARKETING_VERSION."""
    value = getattr(args, "version", None)
    if value is None:
        return None
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value):
        raise ReleaseError("--version must have one to three numeric components, such as 1.8.2")
    return value


def build_plans(platforms: list[Platform], build_override: str | None = None,
                version_override: str | None = None) -> list[Plan]:
    identities = installed_identity_sha1s()
    profiles = app_store_profiles()
    plans = []
    for platform in platforms:
        versions = scheme_versions(platform)
        if versions["bundle_id"] != BUNDLE_ID:
            raise ReleaseError(f"{platform.scheme} bundle id is {versions['bundle_id']}, expected {BUNDLE_ID}")
        profile, identity = choose_profile(profiles, platform, identities)
        REDACT.add(profile.team, profile.uuid, identity)
        installer = installer_identity(profile.team) if platform.macos else ""
        REDACT.add(installer)
        plans.append(Plan(platform, version_override or versions["version"], build_override or versions["build"],
                          profile, identity, installer))
    if len({(p.version, p.build) for p in plans}) > 1:
        warn("platforms have different version/build numbers: "
             + ", ".join(f"{p.platform.key} {p.version} ({p.build})" for p in plans))
    return plans


def archive_path(plan: Plan, head: str, day: str | None = None) -> pathlib.Path:
    day = day or dt.date.today().isoformat()
    return ARCHIVES_ROOT / day / f"{plan.platform.scheme}-{plan.version}-b{plan.build}-{head[:8]}.xcarchive"


def find_archive(plan: Plan) -> pathlib.Path:
    """Newest archive for this scheme/version/build, whatever commit it was built from."""
    pattern = f"{plan.platform.scheme}-{plan.version}-b{plan.build}-*.xcarchive"
    matches = sorted(ARCHIVES_ROOT.glob(f"*/{pattern}"), key=lambda p: p.stat().st_mtime)
    if not matches:
        raise ReleaseError(f"no archive matching {pattern} under {ARCHIVES_ROOT}; run `archive` first")
    return matches[-1]


def slug_problems(slug: Any, archive: pathlib.Path, allow_unpublished: bool) -> list[str]:
    """An archive must come from a clean, published commit that matches its file name."""
    match = re.fullmatch(r"\d+-([0-9a-f]{12})-(clean|dirty)", str(slug))
    if not match:
        return [f"LabstreamBuildSlug {slug!r} is not a source-derived build ID"]
    commit, state = match.groups()
    problems = []
    if state != "clean":
        problems.append(f"built from uncommitted source ({slug})")
    if not archive.name.removesuffix(".xcarchive").endswith(f"-{commit[:8]}"):
        problems.append(f"archive name does not match its source commit {commit[:8]}")
    published = run(["git", "merge-base", "--is-ancestor", commit, "origin/main"], check=False).returncode == 0
    if not published and not allow_unpublished:
        problems.append(f"source commit {commit[:8]} is not on origin/main")
    return problems


# --- Archive validation --------------------------------------------------------


def archive_app(archive: pathlib.Path) -> pathlib.Path:
    apps = list((archive / "Products" / "Applications").glob("*.app"))
    if len(apps) != 1:
        raise ReleaseError(f"{archive.name}: expected exactly one app in Products/Applications")
    return apps[0]


def validate_archive(plan: Plan, archive: pathlib.Path, allow_unpublished: bool) -> list[str]:
    problems: list[str] = []
    app = archive_app(archive)
    contents = app / "Contents" if plan.platform.macos else app
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    checks = {
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleShortVersionString": plan.version,
        "CFBundleVersion": plan.build,
    }
    for key, expected in checks.items():
        if info.get(key) != expected:
            problems.append(f"{key} is {info.get(key)!r}, expected {expected!r}")
    problems += slug_problems(info.get("LabstreamBuildSlug"), archive, allow_unpublished)
    min_os = info.get("LSMinimumSystemVersion" if plan.platform.macos else "MinimumOSVersion")

    verify = run(["codesign", "--verify", "--deep", "--strict", str(app)], check=False)
    if verify.returncode != 0:
        problems.append("codesign --verify --deep --strict failed")
    details = run(["codesign", "-dvv", str(app)], check=False).stderr
    if "Authority=Apple Distribution" not in details:
        problems.append("app is not signed with an Apple Distribution identity")
    if f"TeamIdentifier={plan.team}" not in details:
        problems.append("app is not signed by the profile's team")

    embedded = contents / ("embedded.provisionprofile" if plan.platform.macos else "embedded.mobileprovision")
    profile_name = ""
    if not embedded.is_file():
        problems.append("embedded provisioning profile is missing")
    else:
        data = _profile_helper().decode_profile(embedded)
        profile_name = data.get("Name", "")
        if (data.get("TeamIdentifier") or [""])[0] != plan.team:
            problems.append(f"embedded profile {profile_name!r} belongs to another team")
        if data.get("ProvisionedDevices") or data.get("ProvisionsAllDevices"):
            problems.append("embedded profile lists devices (not an App Store profile)")

    ents_raw = run(["codesign", "-d", "--entitlements", "-", "--xml", str(app)], check=False).stdout
    entitlements: dict[str, Any] = {}
    with contextlib.suppress(Exception):
        entitlements = plistlib.loads(ents_raw.encode()) if ents_raw.strip() else {}
    if plan.platform.macos:
        if entitlements.get("com.apple.security.get-task-allow") or entitlements.get("get-task-allow"):
            problems.append("macOS app is debuggable (get-task-allow is set)")
    elif entitlements.get("get-task-allow") is not False:
        problems.append(f"get-task-allow is {entitlements.get('get-task-allow')!r}, expected False")

    say(f"  {plan.platform.key:8} {plan.version} ({plan.build})  min OS {min_os}  profile {profile_name!r}")
    say(f"           entitlements: {', '.join(sorted(k for k in entitlements if 'get-task-allow' not in k)) or '(none)'}")
    return problems


def check_privacy(archives: dict[str, pathlib.Path]) -> list[str]:
    """The manifest checker compares all four packaged apps together."""
    if set(archives) != set(PLATFORMS):
        warn("privacy manifest check needs all four platforms; skipped")
        return []
    cmd = [sys.executable, "scripts/check-privacy-manifest.py"]
    for key, archive in archives.items():
        cmd += ["--app", f"{PLATFORMS[key].scheme}={archive_app(archive)}"]
    result = run(cmd, check=False)
    if result.returncode == 0:
        say("  privacy manifests match across all four apps")
        return []
    last = (result.stdout + result.stderr).strip().splitlines()[-1:]
    return ["privacy manifest check failed" + (f": {last[0]}" if last else "")]


def validate_all(plans: list[Plan], allow_unpublished: bool) -> dict[str, pathlib.Path]:
    archives = {plan.platform.key: find_archive(plan) for plan in plans}
    problems: list[str] = []
    for plan in plans:
        for problem in validate_archive(plan, archives[plan.platform.key], allow_unpublished):
            say(f"           FAIL {problem}")
            problems.append(f"{plan.platform.key}: {problem}")
    for problem in check_privacy(archives):
        say(f"  FAIL {problem}")
        problems.append(problem)
    if problems:
        raise ReleaseError("archive validation failed")
    return archives


# --- Commands ------------------------------------------------------------------


def selected_platforms(args: argparse.Namespace) -> list[Platform]:
    keys = args.platform or list(PLATFORMS)
    return [PLATFORMS[k] for k in keys]


def export_environment() -> dict[str, str]:
    """Environment for `xcodebuild -exportArchive` with the system tools first on PATH.

    Xcode's IPA step runs /usr/bin/rsync (openrsync), which starts its server half as the first
    `rsync` on PATH. A Homebrew rsync 3.x there rejects the flags and the export fails with
    "exportArchive Copy failed".
    """
    path = [p for p in os.environ.get("PATH", "").split(os.pathsep) if p]
    system = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    return {**os.environ, "PATH": os.pathsep.join(system + [p for p in path if p not in system])}


def check_not_uploaded(plans: list[Plan], creds: Credentials) -> None:
    with asc_client(creds) as client:
        for plan in plans:
            if client.builds(plan.version, plan.build, plan.platform):
                raise ReleaseError(
                    f"{plan.platform.key} {plan.version} ({plan.build}) is already on App Store Connect; "
                    "bump CURRENT_PROJECT_VERSION or use --build-number auto for a new binary"
                )
            delivery = client.upload_state(plan.version, plan.build, plan.platform)
            if delivery == "AWAITING_UPLOAD":
                warn(f"{plan.platform.key} {plan.version} ({plan.build}) has an unfinished upload on App Store "
                     "Connect; make sure no other upload of it is still running")
            elif delivery not in (None, "FAILED"):
                raise ReleaseError(
                    f"{plan.platform.key} {plan.version} ({plan.build}) was already delivered to App Store Connect "
                    f"(build upload {delivery}) but is not listed as a build yet; do not upload it again, "
                    "wait for it with `status --wait`"
                )
            # Mac build numbers must increase across every marketing version, not only within one.
            highest = client.highest_build(None if plan.platform.macos else plan.version, plan.platform)
            highest_components = build_components(highest)
            if build_components(plan.build) <= highest_components:
                raise ReleaseError(
                    f"{plan.platform.key} {plan.version} ({plan.build}) is not above the highest build already "
                    f"on App Store Connect for {'any Mac version' if plan.platform.macos else 'that version'} ({highest}); pass --build-number {highest_components[0] + 1} or higher"
                )


def check_sibling_audience(plans: list[Plan], creds: Credentials, internal_only: bool) -> None:
    """Refuse a retry whose audience differs from the platforms of this build set already uploaded."""
    expected = INTERNAL_ONLY if internal_only else APP_STORE_ELIGIBLE
    with asc_client(creds) as client:
        for version, build in sorted({(plan.version, plan.build) for plan in plans}):
            for platform in PLATFORMS.values():
                for item in client.builds(version, build, platform):
                    audience = item.get("buildAudienceType")
                    if audience and audience != expected:
                        raise ReleaseError(
                            f"{platform.key} {version} ({build}) is already uploaded as {audience}, but this upload "
                            f"would be {expected}; repeat the original --internal-only choice or use a new build number"
                        )


def cmd_preflight(args: argparse.Namespace) -> dict[str, Any]:
    source = source_state(args.allow_unpublished)
    plans = build_plans(selected_platforms(args), build_number(args), marketing_version(args))
    say(f"source: {source['head'][:12]} ({source['slug']})")
    now = dt.datetime.now(dt.timezone.utc)
    for plan in plans:
        days = (plan.profile.expires - now).days
        say(f"  {plan.platform.key:8} {plan.platform.scheme:16} {plan.version} ({plan.build})  "
            f"profile {plan.profile.name!r}, {days} days left")
        if days < PROFILE_EXPIRY_WARN_DAYS:
            warn(f"{plan.profile.name!r} expires in {days} days")
    creds = optional_credentials()
    if creds is None:
        warn("App Store Connect credentials not configured; skipped the already-uploaded check")
    else:
        check_not_uploaded(plans, creds)
        say("App Store Connect: these build numbers are new and above every uploaded build for the version "
            "(for every version on Mac)")
    return {"source": source, "plans": plans}


def cmd_archive(args: argparse.Namespace) -> int:
    state = cmd_preflight(args)
    head, plans = state["source"]["head"], state["plans"]
    try:
        for plan in plans:
            dest = archive_path(plan, head)
            if dest.exists():
                if not args.force:
                    raise ReleaseError(f"{dest} already exists; pass --force to replace it")
                shutil.rmtree(dest)
            dest.parent.mkdir(parents=True, exist_ok=True)
            say(f"archiving {plan.platform.scheme} -> {dest.name}")
            run([
                "scripts/xcodebuild-versioned.sh", "-project", PROJECT, "-scheme", plan.platform.scheme,
                "-configuration", "Release", "-destination", plan.platform.destination,
                "-derivedDataPath", str(DERIVED_DATA), "-archivePath", str(dest), "archive", "-quiet",
                "CODE_SIGN_STYLE=Manual", f"DEVELOPMENT_TEAM={plan.team}", f"CODE_SIGN_IDENTITY={plan.identity}",
                # Scope the profile to the app target; Swift package targets reject a global specifier.
                "PROVISIONING_PROFILE_SPECIFIER=$(LS_PP_$(TARGET_NAME))", f"LS_PP_{plan.platform.scheme}={plan.profile.uuid}",
                f"MARKETING_VERSION={plan.version}", f"CURRENT_PROJECT_VERSION={plan.build}",
            ], umask=XCODE_UMASK)
    finally:
        shutil.rmtree(DERIVED_DATA, ignore_errors=True)
    say("archives written; next: validate")
    return 0


def cmd_validate(args: argparse.Namespace) -> int:
    validate_all(build_plans(selected_platforms(args), build_number(args), marketing_version(args)), args.allow_unpublished)
    say("all archives valid; Organizer can also generate the aggregate privacy report from them")
    return 0


def export_options(plan: Plan, internal_only: bool = False) -> dict[str, Any]:
    options: dict[str, Any] = {
        "method": "app-store-connect",
        "destination": "upload",
        "signingStyle": "manual",
        "teamID": plan.team,
        "signingCertificate": plan.identity,
        "provisioningProfiles": {BUNDLE_ID: plan.profile.uuid},
        "manageAppVersionAndBuildNumber": False,
        "uploadSymbols": True,
    }
    if plan.installer:
        # The Mac App Store upload is a .pkg signed with the installer identity.
        options["installerSigningCertificate"] = plan.installer
    if internal_only:
        options[INTERNAL_ONLY_OPTION] = True
    return options


def write_export_options(plan: Plan, path: pathlib.Path, internal_only: bool) -> None:
    """Write the export plist, then read it back: the audience cannot be changed after upload."""
    path.write_bytes(plistlib.dumps(export_options(plan, internal_only)))
    written = plistlib.loads(path.read_bytes()).get(INTERNAL_ONLY_OPTION, False)
    if written is not internal_only:
        raise ReleaseError(f"{plan.platform.key} export plist has {INTERNAL_ONLY_OPTION}={written!r}, "
                           f"expected {internal_only}; nothing was uploaded")


def cmd_upload(args: argparse.Namespace) -> int:
    if not args.yes:
        raise ReleaseError("upload sends binaries to App Store Connect; rerun with --yes once it is authorized")
    plans = build_plans(selected_platforms(args), build_number(args), marketing_version(args))
    archives = validate_all(plans, args.allow_unpublished)
    creds = load_credentials()
    check_not_uploaded(plans, creds)
    check_sibling_audience(plans, creds, args.internal_only)
    audience = "TestFlight Internal Only" if args.internal_only else "App Store eligible"
    work = pathlib.Path(tempfile.mkdtemp(prefix="ls-export-"))
    try:
        # Check every export plist before the first archive leaves this machine.
        for plan in plans:
            write_export_options(plan, work / f"{plan.platform.key}.plist", args.internal_only)
        say(f"export options checked: {audience}")
        with private_key_file(creds) as key_path:
            for plan in plans:
                say(f"uploading {plan.platform.key} {plan.version} ({plan.build}), {audience}…")
                export = work / f"{plan.platform.key}-export"
                run([
                    "xcodebuild", "-exportArchive", "-archivePath", str(archives[plan.platform.key]),
                    "-exportPath", str(export), "-exportOptionsPlist", str(work / f"{plan.platform.key}.plist"),
                    "-allowProvisioningUpdates", "-authenticationKeyPath", str(key_path),
                    "-authenticationKeyID", creds.key_id, "-authenticationKeyIssuerID", creds.issuer_id,
                ], env=export_environment(), umask=XCODE_UMASK)
                say(f"  uploaded {plan.platform.key}")
                shutil.rmtree(export, ignore_errors=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
    say("uploads complete; next: status --wait, then "
        + ("distribute --internal-only" if args.internal_only else "select-build"))
    return 0


def platform_status(client: ASCClient, version: str, build: str, platform: Platform) -> dict[str, Any]:
    builds = client.builds(version, build, platform)
    target = builds[0] if builds else None
    asv = client.app_store_version(version, platform)
    state: dict[str, Any] = {"platform": platform, "build": target, "version": asv, "groups": []}
    if target:
        state["groups"] = client.beta_groups(target["id"])
    else:
        state["upload"] = client.upload_state(version, build, platform)
    if asv and asv.get("build_id") and (not target or asv["build_id"] != target["id"]):
        state["selected_label"] = client.build_label(asv["build_id"])
    return state


def describe(state: dict[str, Any], version: str, build: str) -> str:
    platform, target, asv = state["platform"], state["build"], state["version"]
    if not target:
        delivery = state.get("upload")
        processing = f"no build yet, upload {delivery}" if delivery else "not uploaded"
    else:
        processing = target["processingState"]
        beta = target["beta"].get("internalBuildState")
        if beta:
            processing += f", TestFlight {beta}"
        processing += f", audience {target.get('buildAudienceType') or 'not reported'}"
    groups = ", ".join(state["groups"]) or "no groups"
    if not asv:
        selection = f"no {version} App Store version"
    elif target and asv.get("build_id") == target["id"]:
        selection = f"{version} version uses this build"
    elif asv.get("build_id"):
        selection = f"{version} version uses {state.get('selected_label', 'another build')}"
    else:
        selection = f"{version} version has no build"
    return f"  {platform.key:8} {version} ({build}): {processing}; {groups}; {selection}"


def require_audience(state: dict[str, Any], expected: str) -> None:
    """Fail closed: a missing audience is as unusable as the wrong one."""
    audience = state["build"].get("buildAudienceType")
    if audience != expected:
        raise ReleaseError(f"{state['platform'].key} build audience is {audience or 'not reported'}, expected {expected}")


def resolve_version(args: argparse.Namespace, platforms: list[Platform]) -> dict[str, tuple[str, str]]:
    build, version = build_number(args), marketing_version(args)
    if version and build:
        return {p.key: (version, build) for p in platforms}
    out = {}
    for platform in platforms:
        v = scheme_versions(platform)
        out[platform.key] = (version or v["version"], build or v["build"])
    return out


def cmd_status(args: argparse.Namespace) -> int:
    platforms = selected_platforms(args)
    versions = resolve_version(args, platforms)
    creds = load_credentials()
    deadline = time.monotonic() + args.timeout
    while True:
        with asc_client(creds) as client:
            states = [platform_status(client, *versions[p.key], p) for p in platforms]
        for state in states:
            say(describe(state, *versions[state["platform"].key]))
        failed = [s["platform"].key for s in states if s.get("upload") == "FAILED"]
        if failed:
            raise ReleaseError("App Store Connect reports a failed upload for " + ", ".join(failed)
                               + "; check its errors there, then retry `upload` for only those platforms with the "
                               "same --version, --build-number and --internal-only options")
        pending = [s for s in states if not s["build"] or s["build"]["processingState"] == "PROCESSING"]
        if not args.wait or not pending:
            break
        if time.monotonic() > deadline:
            raise ReleaseError("timed out waiting for App Store Connect processing")
        say(f"waiting for {', '.join(s['platform'].key for s in pending)}…")
        time.sleep(60)
    bad = [s for s in states if s["build"] and s["build"]["processingState"] not in ("VALID", "PROCESSING")]
    if bad:
        raise ReleaseError("processing failed for " + ", ".join(s["platform"].key for s in bad))
    return 0


def cmd_select_build(args: argparse.Namespace) -> int:
    platforms = selected_platforms(args)
    versions = resolve_version(args, platforms)
    creds = load_credentials()
    with asc_client(creds) as client:
        changes = []
        for platform in platforms:
            state = platform_status(client, *versions[platform.key], platform)
            say(describe(state, *versions[platform.key]))
            target, asv = state["build"], state["version"]
            if not target or target["processingState"] != "VALID":
                raise ReleaseError(f"{platform.key} build is not processed (VALID) yet")
            require_audience(state, APP_STORE_ELIGIBLE)
            if not asv:
                raise ReleaseError(f"{platform.key} has no {versions[platform.key][0]} App Store version to attach to")
            if asv.get("build_id") != target["id"]:
                changes.append((platform, asv, target))
        if not changes:
            say("every platform version already uses its build")
            return 0
        if not args.yes:
            say("would attach the build for: " + ", ".join(p.key for p, _, _ in changes) + " (rerun with --yes)")
            return 0
        for platform, asv, target in changes:
            client.select_build(asv["id"], target["id"])
            say(f"  {platform.key}: attached {versions[platform.key][0]} ({versions[platform.key][1]})")
    say("build selection saved; nothing was submitted for review")
    return 0


@dataclass
class ArchiveSet:
    version: str
    build: str
    created: dt.datetime
    paths: list[pathlib.Path]

    @property
    def label(self) -> str:
        return f"{self.version} ({self.build})"


def archive_sets(root: pathlib.Path = ARCHIVES_ROOT) -> list[ArchiveSet]:
    """Group this app's archives by marketing version and build number."""
    schemes = {p.scheme for p in PLATFORMS.values()}
    sets: dict[tuple[str, str], ArchiveSet] = {}
    for archive in sorted(root.glob("*/*.xcarchive")):
        try:
            info = plistlib.loads((archive / "Info.plist").read_bytes())
        except Exception:
            continue
        props = info.get("ApplicationProperties") or {}
        created = info.get("CreationDate")
        if (info.get("SchemeName") not in schemes or props.get("CFBundleIdentifier") != BUNDLE_ID
                or not isinstance(created, dt.datetime)):
            continue
        if created.tzinfo is None:
            created = created.replace(tzinfo=dt.timezone.utc)
        key = (str(props.get("CFBundleShortVersionString")), str(props.get("CFBundleVersion")))
        entry = sets.setdefault(key, ArchiveSet(key[0], key[1], created, []))
        entry.paths.append(archive)
        entry.created = max(entry.created, created)
    return sorted(sets.values(), key=lambda s: s.created, reverse=True)


def plan_prune(sets: list[ArchiveSet], uploaded: set[tuple[str, str]], attached: set[tuple[str, str]],
               keep: int = ARCHIVE_SETS_TO_KEEP) -> tuple[list[ArchiveSet], list[ArchiveSet]]:
    """Return (kept, removed). Sets are newest first.

    Keeps the newest `keep` uploaded sets, every set attached to an App Store version, and any
    set newer than the newest uploaded one (an archive whose upload is pending or failed).
    """
    kept, removed = [], []
    uploaded_seen = 0
    newest_uploaded = next((s.created for s in sets if (s.version, s.build) in uploaded), None)
    for entry in sets:
        key = (entry.version, entry.build)
        is_uploaded = key in uploaded
        if key in attached or (newest_uploaded is None or entry.created > newest_uploaded) and not is_uploaded:
            kept.append(entry)
        elif is_uploaded and uploaded_seen < keep:
            uploaded_seen += 1
            kept.append(entry)
        else:
            removed.append(entry)
    return kept, removed


def size_mb(paths: list[pathlib.Path]) -> int:
    total = sum(f.stat().st_size for p in paths for f in p.rglob("*") if f.is_file() and not f.is_symlink())
    return total // (1024 * 1024)


def cmd_prune_archives(args: argparse.Namespace) -> int:
    sets = archive_sets()
    if not sets:
        say("no Labstream archives found")
        return 0
    creds = load_credentials()
    with asc_client(creds) as client:
        uploaded = {(s.version, s.build) for s in sets if client.build_exists(s.version, s.build)}
        attached = client.attached_builds()
    kept, removed = plan_prune(sets, uploaded, attached, args.keep)
    for entry in kept:
        reason = ("attached to an App Store version" if (entry.version, entry.build) in attached
                  else "uploaded" if (entry.version, entry.build) in uploaded else "not uploaded yet")
        say(f"  keep    {entry.label:16} {len(entry.paths)} archive(s), {reason}")
    for entry in removed:
        say(f"  remove  {entry.label:16} {len(entry.paths)} archive(s), {size_mb(entry.paths)} MB")
    if not removed:
        return 0
    if not args.yes:
        say("dry run; rerun with --yes to delete the archives marked remove")
        return 0
    for entry in removed:
        for path in entry.paths:
            shutil.rmtree(path)
            with contextlib.suppress(OSError):
                path.parent.rmdir()  # drop the date folder once it is empty
    say(f"removed {sum(len(e.paths) for e in removed)} archive(s)")
    return 0


def testflight_group(args: argparse.Namespace) -> str:
    group = args.group or setting("LABSTREAM_TESTFLIGHT_GROUP", read_local_env())
    if not group:
        raise ReleaseError("name the internal TestFlight group with --group (or LABSTREAM_TESTFLIGHT_GROUP)")
    return group


def cmd_distribute(args: argparse.Namespace) -> int:
    group = testflight_group(args)
    platforms = selected_platforms(args)
    versions = resolve_version(args, platforms)
    creds = load_credentials()
    with asc_client(creds) as client:
        group_id = client.group_id(group)
        pending = []
        for platform in platforms:
            state = platform_status(client, *versions[platform.key], platform)
            say(describe(state, *versions[platform.key]))
            target = state["build"]
            if not target or target["processingState"] != "VALID":
                raise ReleaseError(f"{platform.key} build is not processed (VALID) yet")
            if args.internal_only:
                require_audience(state, INTERNAL_ONLY)
            if group not in state["groups"]:
                pending.append((platform, target))
        if not pending:
            say(f"every build is already in {group!r}")
            return 0
        if not args.yes:
            say(f"would add to {group!r}: " + ", ".join(p.key for p, _ in pending) + " (rerun with --yes)")
            return 0
        for platform, target in pending:
            client.add_to_group(group_id, target["id"])
            say(f"  {platform.key}: added to {group!r}")
    return 0


def cmd_ship(args: argparse.Namespace) -> int:
    if not args.yes:
        raise ReleaseError("ship uploads and distributes to TestFlight; rerun with --yes once it is authorized")
    testflight_group(args)  # fail before a long archive if no group is configured
    if not args.build_number:
        args.build_number = "auto"
    cmd_archive(args)
    cmd_upload(args)
    cmd_status(args)
    cmd_distribute(args)
    say("shipped to TestFlight; nothing was submitted for review")
    try:
        cmd_prune_archives(argparse.Namespace(keep=ARCHIVE_SETS_TO_KEEP, yes=True))
    except ReleaseError as exc:
        warn(REDACT(f"archive pruning skipped: {exc}", force=True))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--platform", action="append", choices=list(PLATFORMS),
                        help="limit to a platform (repeatable; default: all four)")
    common.add_argument("--verbose", action="store_true", help="show account identifiers unmasked")
    common.add_argument("--allow-unpublished", action="store_true", help="allow HEAD that is not on origin/main")
    common.add_argument("--build-number", help="CFBundleVersion to use: an integer or `auto` (commit count)")
    versioned = argparse.ArgumentParser(add_help=False, parents=[common])
    versioned.add_argument("--version", help="marketing version to use (default: the project's)")
    audience = argparse.ArgumentParser(add_help=False)
    audience.add_argument("--internal-only", action="store_true",
                          help="TestFlight Internal Only: the build can never go to external testers or the App Store")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("preflight", parents=[versioned])
    archive = sub.add_parser("archive", parents=[versioned])
    archive.add_argument("--force", action="store_true", help="replace an existing archive with the same name")
    sub.add_parser("validate", parents=[versioned])
    upload = sub.add_parser("upload", parents=[versioned, audience])
    upload.add_argument("--yes", action="store_true", help="confirm the upload is authorized")
    for name in ("status", "select-build", "distribute"):
        sp = sub.add_parser(name, parents=[versioned])
        if name == "status":
            sp.add_argument("--wait", action="store_true", help="poll until processing finishes")
            sp.add_argument("--timeout", type=int, default=3600, help="seconds to wait with --wait")
        elif name == "select-build":
            sp.add_argument("--yes", action="store_true", help="confirm attaching builds to App Store versions")
        else:
            sp.add_argument("--group", help="internal TestFlight group name (default: LABSTREAM_TESTFLIGHT_GROUP)")
            sp.add_argument("--yes", action="store_true", help="confirm adding builds to the group")
            sp.add_argument("--internal-only", action="store_true",
                            help="refuse unless App Store Connect reports every build as INTERNAL_ONLY")
    ship = sub.add_parser("ship", parents=[versioned, audience])
    ship.add_argument("--group", help="internal TestFlight group name (default: LABSTREAM_TESTFLIGHT_GROUP)")
    ship.add_argument("--yes", action="store_true", help="confirm the upload and distribution are authorized")
    ship.set_defaults(force=False, wait=True, timeout=3600)
    prune = sub.add_parser("prune-archives", parents=[common])
    prune.add_argument("--keep", type=int, default=ARCHIVE_SETS_TO_KEEP, help="uploaded sets to keep")
    prune.add_argument("--yes", action="store_true", help="delete the archives marked remove")
    args = parser.parse_args(argv)
    REDACT.verbose = args.verbose
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    handlers: dict[str, Callable[[argparse.Namespace], Any]] = {
        "preflight": cmd_preflight, "archive": cmd_archive, "validate": cmd_validate,
        "upload": cmd_upload, "status": cmd_status, "select-build": cmd_select_build,
        "distribute": cmd_distribute, "ship": cmd_ship, "prune-archives": cmd_prune_archives,
    }
    try:
        handlers[args.command](args)
    except Exception as exc:
        print(REDACT(f"testflight-release: {exc}", force=True), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
