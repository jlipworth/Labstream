import base64
import contextlib
import datetime as dt
import io
import json
import os
import pathlib
import plistlib
import shutil
import stat
import subprocess
import tempfile
import unittest
from unittest import mock
from _script_loader import load_script

ROOT = pathlib.Path(__file__).resolve().parents[2]
tf = load_script("testflight_release", ROOT / "scripts/testflight-release.py")

FAKE_KEY_ID = "KEYID12345"
FAKE_ISSUER = "00000000-1111-2222-3333-444444444444"
FAKE_APP = "1234567890"
# Structurally valid PEM framing for tests that never sign with it.
DUMMY_PEM = "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg\n-----END PRIVATE KEY-----\n"


def generate_pem() -> str:
    return subprocess.run(
        ["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256"],
        check=True, capture_output=True, text=True,
    ).stdout


def b64url_decode(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def raw_to_der(raw: bytes) -> bytes:
    def integer(part: bytes) -> bytes:
        part = part.lstrip(b"\x00") or b"\x00"
        if part[0] & 0x80:
            part = b"\x00" + part
        return b"\x02" + bytes([len(part)]) + part

    body = integer(raw[:32]) + integer(raw[32:])
    return b"\x30" + bytes([len(body)]) + body


class CredentialTests(unittest.TestCase):
    def setUp(self):
        self.pem = DUMMY_PEM
        self.creds = tf.Credentials(FAKE_KEY_ID, FAKE_ISSUER, FAKE_APP, self.pem)

    @unittest.skipUnless(shutil.which("openssl"), "openssl is not installed (Linux hygiene image)")
    def test_jwt_is_es256_and_verifies_with_openssl(self):
        self.pem = generate_pem()
        self.creds = tf.Credentials(FAKE_KEY_ID, FAKE_ISSUER, FAKE_APP, self.pem)
        with tf.private_key_file(self.creds) as key_path:
            token = tf.make_jwt(self.creds, key_path, now=1_700_000_000)
            header_b64, payload_b64, signature_b64 = token.split(".")
            header = json.loads(b64url_decode(header_b64))
            payload = json.loads(b64url_decode(payload_b64))
            self.assertEqual(header, {"alg": "ES256", "kid": FAKE_KEY_ID, "typ": "JWT"})
            self.assertEqual(payload["iss"], FAKE_ISSUER)
            self.assertEqual(payload["aud"], "appstoreconnect-v1")
            self.assertEqual(payload["exp"] - payload["iat"], 900)
            raw = b64url_decode(signature_b64)
            self.assertEqual(len(raw), 64)
            with tempfile.TemporaryDirectory() as tmp:
                pub = pathlib.Path(tmp) / "pub.pem"
                sig = pathlib.Path(tmp) / "sig.der"
                subprocess.run(["openssl", "pkey", "-in", str(key_path), "-pubout", "-out", str(pub)], check=True)
                sig.write_bytes(raw_to_der(raw))
                verified = subprocess.run(
                    ["openssl", "dgst", "-sha256", "-verify", str(pub), "-signature", str(sig)],
                    input=f"{header_b64}.{payload_b64}".encode(), capture_output=True,
                )
                self.assertEqual(verified.returncode, 0, verified.stdout + verified.stderr)

    def test_private_key_file_is_owner_only_and_removed(self):
        with tf.private_key_file(self.creds) as key_path:
            self.assertNotIn(self.creds.key_id, key_path.name)
            self.assertEqual(stat.S_IMODE(key_path.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(key_path.parent.stat().st_mode), 0o700)
            self.assertEqual(key_path.read_text(), self.pem.strip() + "\n")
            saved = key_path
        self.assertFalse(saved.exists())
        self.assertFalse(saved.parent.exists())

    def test_private_key_file_removed_on_error(self):
        with self.assertRaises(RuntimeError):
            with tf.private_key_file(self.creds) as key_path:
                saved = key_path
                raise RuntimeError("boom")
        self.assertFalse(saved.parent.exists())

    def test_parse_op_item_reads_fields_and_escaped_notes(self):
        escaped = self.pem.replace("\n", "\\n")
        item = {"fields": [
            {"label": "key_id", "value": FAKE_KEY_ID},
            {"label": "issuer_id", "value": FAKE_ISSUER},
            {"label": "app_id", "value": FAKE_APP},
            {"label": "notesPlain", "value": f"App Store Connect key\n{escaped}\nrotate yearly"},
        ]}
        creds = tf.parse_op_item(item)
        self.assertEqual((creds.key_id, creds.issuer_id, creds.app_id), (FAKE_KEY_ID, FAKE_ISSUER, FAKE_APP))
        self.assertEqual(creds.private_key_pem, self.pem.strip() + "\n")
        self.assertNotIn(self.pem.strip(), repr(creds))

    def test_parse_op_item_requires_ids(self):
        with self.assertRaisesRegex(tf.ReleaseError, "issuer_id, app_id"):
            tf.parse_op_item({"fields": [{"label": "key_id", "value": FAKE_KEY_ID},
                                         {"label": "notesPlain", "value": self.pem}]})

    def test_op_environment_reads_keychain_token_only_when_configured(self):
        with mock.patch.dict(os.environ, {"USER": "tester"}, clear=True):
            with mock.patch.object(tf.subprocess, "run") as run:
                self.assertNotIn("OP_SERVICE_ACCOUNT_TOKEN", tf.op_environment({}))
                run.assert_not_called()
                run.return_value = subprocess.CompletedProcess([], 0, stdout="ops_token\n", stderr="")
                env = tf.op_environment({"LABSTREAM_OP_SA_KEYCHAIN_SERVICE": "svc"})
                self.assertEqual(env["OP_SERVICE_ACCOUNT_TOKEN"], "ops_token")
                self.assertNotIn("OP_SERVICE_ACCOUNT_TOKEN", os.environ)
                run.return_value = subprocess.CompletedProcess([], 44, stdout="", stderr="")
                with self.assertRaisesRegex(tf.ReleaseError, "Keychain"):
                    tf.op_environment({"LABSTREAM_OP_SA_KEYCHAIN_SERVICE": "svc"})


class RedactionTests(unittest.TestCase):
    def test_redactor_masks_registered_identifiers(self):
        redactor = tf.Redactor()
        redactor.add(FAKE_KEY_ID, FAKE_ISSUER, "ab")
        text = redactor(f"key {FAKE_KEY_ID} issuer {FAKE_ISSUER} ab")
        self.assertNotIn(FAKE_KEY_ID, text)
        self.assertNotIn(FAKE_ISSUER, text)
        self.assertIn("KE…45", text)
        redactor.verbose = True
        self.assertIn(FAKE_KEY_ID, redactor(FAKE_KEY_ID))

    def test_export_options_upload_without_credentials(self):
        profile = tf.Profile("P", "UUID-1", "TEAM123456", frozenset({"tvOS"}),
                             dt.datetime(2030, 1, 1, tzinfo=dt.timezone.utc), ["AB" * 20], pathlib.Path("p"))
        plan = tf.Plan(tf.PLATFORMS["tvos"], "1.0", "3", profile, "AB" * 20)
        options = tf.export_options(plan)
        self.assertEqual(options["method"], "app-store-connect")
        self.assertEqual(options["destination"], "upload")
        self.assertEqual(options["provisioningProfiles"], {tf.BUNDLE_ID: "UUID-1"})
        self.assertFalse(options["manageAppVersionAndBuildNumber"])
        self.assertFalse(any("key" in name.lower() or "issuer" in name.lower() for name in options))


class MacAndSourceTests(unittest.TestCase):
    def test_mac_export_names_installer_identity(self):
        profile = tf.Profile("P", "UUID-1", "TEAM123456", frozenset({"OSX"}),
                             dt.datetime(2030, 1, 1, tzinfo=dt.timezone.utc), ["AB" * 20], pathlib.Path("p"))
        plan = tf.Plan(tf.PLATFORMS["macos"], "1.0", "3", profile, "AB" * 20, "CD" * 20)
        self.assertEqual(tf.export_options(plan)["installerSigningCertificate"], "CD" * 20)
        ios = tf.Plan(tf.PLATFORMS["ios"], "1.0", "3", profile, "AB" * 20)
        self.assertNotIn("installerSigningCertificate", tf.export_options(ios))

    def test_installer_identity_matches_team(self):
        listing = (
            '  1) ' + 'A1' * 20 + ' "Apple Distribution: Someone (TEAM123456)"\n'
            '  2) ' + 'b2' * 20 + ' "3rd Party Mac Developer Installer: Someone (OTHERTEAM1)"\n'
            '  3) ' + 'c3' * 20 + ' "3rd Party Mac Developer Installer: Someone (TEAM123456)"\n'
        )
        self.assertEqual(tf.installer_identity("TEAM123456", listing), "C3" * 20)
        with self.assertRaisesRegex(tf.ReleaseError, "installer"):
            tf.installer_identity("MISSING000", listing)

    def test_slug_problems(self):
        archive = pathlib.Path("LabstreamTV-1.0-b5-abcdef12.xcarchive")
        published = subprocess.CompletedProcess([], 0)
        unpublished = subprocess.CompletedProcess([], 1)
        with mock.patch.object(tf, "run", return_value=published):
            self.assertEqual(tf.slug_problems("1490-abcdef123456-clean", archive, False), [])
            self.assertIn("uncommitted", " ".join(tf.slug_problems("1490-abcdef123456-dirty", archive, False)))
            self.assertIn("does not match", " ".join(tf.slug_problems("1490-123456abcdef-clean", archive, False)))
            self.assertTrue(tf.slug_problems("dev", archive, False))
        with mock.patch.object(tf, "run", return_value=unpublished):
            self.assertIn("origin/main", " ".join(tf.slug_problems("1490-abcdef123456-clean", archive, False)))
            self.assertEqual(tf.slug_problems("1490-abcdef123456-clean", archive, True), [])


class ProfileSelectionTests(unittest.TestCase):
    NOW = dt.datetime(2026, 10, 15, tzinfo=dt.timezone.utc)

    def profile(self, name, platforms, days, cert="AA", managed=False):
        return tf.Profile(name, name, "TEAM", frozenset(platforms), self.NOW + dt.timedelta(days=days),
                          [cert * 20], pathlib.Path(name), managed)

    def test_skips_xcode_managed_and_unusable_profiles(self):
        profiles = [
            self.profile("managed", {"iOS", "xrOS"}, 400, managed=True),
            self.profile("named", {"iOS", "xrOS", "visionOS"}, 300),
            self.profile("expired", {"iOS"}, -1),
            self.profile("other-cert", {"iOS"}, 500, cert="BB"),
            self.profile("tv", {"tvOS"}, 300),
        ]
        identities = {"AA" * 20}
        chosen, identity = tf.choose_profile(profiles, tf.PLATFORMS["visionos"], identities, self.NOW)
        self.assertEqual((chosen.name, identity), ("named", "AA" * 20))
        self.assertEqual(tf.choose_profile(profiles, tf.PLATFORMS["tvos"], identities, self.NOW)[0].name, "tv")
        with self.assertRaisesRegex(tf.ReleaseError, "macos"):
            tf.choose_profile(profiles, tf.PLATFORMS["macos"], identities, self.NOW)


    def test_only_xcode_managed_profiles_is_a_clear_error(self):
        profiles = [self.profile("managed", {"iOS", "xrOS"}, 400, managed=True)]
        with self.assertRaisesRegex(tf.ReleaseError, "manually managed"):
            tf.choose_profile(profiles, tf.PLATFORMS["ios"], {"AA" * 20}, self.NOW)


class UploadGuardTests(unittest.TestCase):
    class Client:
        def __init__(self, existing, highest, delivery=None):
            self.existing, self.highest, self.delivery = existing, highest, delivery
            self.highest_versions = []

        def builds(self, version, build, platform):
            return [{"id": "b"}] if build in self.existing else []

        def upload_state(self, version, build, platform):
            return self.delivery

        def highest_build(self, version, platform):
            self.highest_versions.append(version)
            return str(self.highest)

    def plan(self, build, platform="ios"):
        profile = tf.Profile("p", "u", "TEAM", frozenset({"iOS"}), dt.datetime.now(dt.timezone.utc), [], pathlib.Path("p"))
        return tf.Plan(tf.PLATFORMS[platform], "1.0", build, profile, "ID")

    def check(self, client, build, platform="ios"):
        @contextlib.contextmanager
        def fake_client(_creds):
            yield client
        with mock.patch.object(tf, "asc_client", fake_client):
            tf.check_not_uploaded([self.plan(build, platform)], tf.Credentials(FAKE_KEY_ID, FAKE_ISSUER, FAKE_APP, "pem"))

    def test_rejects_an_existing_or_lower_build_number(self):
        with self.assertRaisesRegex(tf.ReleaseError, "already on App Store Connect"):
            self.check(self.Client({"1662"}, 1663), "1662")
        with self.assertRaisesRegex(tf.ReleaseError, "--build-number 1664"):
            self.check(self.Client(set(), 1663), "1596")
        self.check(self.Client(set(), 1663), "1664")

    def test_mac_compares_against_every_marketing_version(self):
        client = self.Client(set(), 1670)
        with self.assertRaisesRegex(tf.ReleaseError, "any Mac version.*--build-number 1671"):
            self.check(client, "1670", "macos")
        self.check(client, "1671", "macos")
        self.check(client, "1671", "tvos")
        self.assertEqual(client.highest_versions, [None, None, "1.0"])

    def test_a_delivered_build_that_is_not_listed_yet_is_not_uploaded_again(self):
        for delivery in ("PROCESSING", "COMPLETE", "SOMETHING_NEW"):
            with self.subTest(delivery=delivery), self.assertRaisesRegex(tf.ReleaseError, "do not upload it again"):
                self.check(self.Client(set(), 1, delivery), "2")
        self.check(self.Client(set(), 1, "FAILED"), "2")
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.check(self.Client(set(), 1, "AWAITING_UPLOAD"), "2")
        self.assertIn("unfinished upload", err.getvalue())

    def test_dotted_builds_compare_numerically_with_missing_components_zero(self):
        for candidate, highest in [("2.1", "300"), ("300", "300.0"), ("300.2", "300.10")]:
            with self.subTest(candidate=candidate), self.assertRaisesRegex(tf.ReleaseError, "not above"):
                self.check(self.Client(set(), highest), candidate)
        self.check(self.Client(set(), "300.9"), "300.10")

    def test_highest_build_reads_later_pages_and_dotted_versions(self):
        client = tf.ASCClient("unused", "app")
        path = "/v1/builds?cursor=next"
        responses = [
            {"data": [{"attributes": {"version": "12"}}], "links": {"next": tf.API_ROOT + path}},
            {"data": [{"attributes": {"version": "300.1"}}]},
        ]
        with mock.patch.object(client, "request", side_effect=responses) as request:
            self.assertEqual(client.highest_build("1.0", tf.PLATFORMS["ios"]), "300.1")
            self.assertEqual(request.call_args_list[-1], mock.call("GET", path))
            self.assertEqual(request.call_args_list[0].args[2]["filter[preReleaseVersion.version]"], "1.0")
        with mock.patch.object(client, "request", return_value={"data": []}) as request:
            self.assertEqual(client.highest_build(None, tf.PLATFORMS["macos"]), "0")
            params = request.call_args.args[2]
            self.assertNotIn("filter[preReleaseVersion.version]", params)
            self.assertEqual(params["filter[preReleaseVersion.platform]"], "MAC_OS")

    def test_upload_state_prefers_a_delivery_then_the_newest_attempt(self):
        client = tf.ASCClient("unused", "app")
        # States are listed oldest first.
        for states, expected in [([], None), (["FAILED"], "FAILED"), (["FAILED", "PROCESSING"], "PROCESSING"),
                                 (["PROCESSING", "COMPLETE"], "COMPLETE"), (["NEW", "FAILED"], "NEW"),
                                 (["PROCESSING", "FAILED"], "PROCESSING"),
                                 (["AWAITING_UPLOAD", "FAILED"], "FAILED"), (["FAILED", "AWAITING_UPLOAD"], "AWAITING_UPLOAD"),
                                 ([None], "UNKNOWN")]:
            data = [{"attributes": {"createdDate": f"2026-12-0{day}T00:00:00Z", "state": {"state": state} if state else None}}
                    for day, state in enumerate(states, 1)]
            with self.subTest(states=states), mock.patch.object(client, "request", return_value={"data": data}) as request:
                self.assertEqual(client.upload_state("1.0", "2", tf.PLATFORMS["tvos"]), expected)
                self.assertEqual(request.call_args.args[1], "/v1/apps/app/buildUploads")
                params = request.call_args.args[2]
                self.assertEqual({k: v for k, v in params.items() if k.startswith("filter")}, {
                    "filter[platform]": "TV_OS", "filter[cfBundleShortVersionString]": "1.0", "filter[cfBundleVersion]": "2"})

    def test_export_puts_system_rsync_first(self):
        with mock.patch.dict(os.environ, {"PATH": "/opt/homebrew/bin:/usr/bin:/bin"}):
            path = tf.export_environment()["PATH"].split(os.pathsep)
        self.assertLess(path.index("/usr/bin"), path.index("/opt/homebrew/bin"))
        self.assertEqual(path.count("/usr/bin"), 1)


class FakeClient:
    def __init__(self, attached):
        self.attached = attached
        self.patched = []

    def builds(self, version, build, platform):
        return [{"id": f"build-{platform.key}", "processingState": "VALID", "beta": {},
                 "buildAudienceType": "APP_STORE_ELIGIBLE"}]

    def beta_groups(self, build_id):
        return ["Internal"]

    def app_store_version(self, version, platform):
        return {"id": f"asv-{platform.key}", "build_id": self.attached.get(platform.key)}

    def build_label(self, build_id):
        return "1.0 (1)"

    def select_build(self, version_id, build_id):
        self.patched.append((version_id, build_id))

    def group_id(self, name):
        return f"group-{name}"

    def add_to_group(self, group_id, build_id):
        self.patched.append((group_id, build_id))


class CommandGuardTests(unittest.TestCase):
    def run_main(self, argv):
        err, out = io.StringIO(), io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
            code = tf.main(argv)
        return code, out.getvalue(), err.getvalue()

    def test_openssl_exception_masks_key_id_even_in_verbose_mode(self):
        tf.REDACT.add(FAKE_KEY_ID)
        error = subprocess.CalledProcessError(1, ["openssl", "-sign", FAKE_KEY_ID])
        with mock.patch.object(tf, "cmd_validate", side_effect=error):
            code, _, err = self.run_main(["validate", "--verbose"])
        self.assertEqual(code, 1)
        self.assertIn("openssl", err)
        self.assertNotIn(FAKE_KEY_ID, err)

    def test_upload_requires_explicit_yes_before_any_work(self):
        with mock.patch.object(tf, "source_state", side_effect=AssertionError("must not run")):
            code, _, err = self.run_main(["upload"])
        self.assertEqual(code, 1)
        self.assertIn("--yes", err)

    def test_select_build_dry_run_does_not_patch(self):
        client = FakeClient({"ios": "build-ios", "tvos": "old-build"})

        @contextlib.contextmanager
        def fake_client(_creds):
            yield client

        creds = tf.Credentials(FAKE_KEY_ID, FAKE_ISSUER, FAKE_APP, "pem")
        with mock.patch.object(tf, "load_credentials", return_value=creds), \
                mock.patch.object(tf, "asc_client", fake_client):
            code, out, _ = self.run_main(["select-build", "--version", "1.0", "--build-number", "2"])
            self.assertEqual(code, 0)
            self.assertEqual(client.patched, [])
            self.assertIn("would attach the build for: visionos, tvos, macos", out)
            code, out, _ = self.run_main(["select-build", "--version", "1.0", "--build-number", "2", "--yes"])
            self.assertEqual(code, 0)
            self.assertEqual([v for v, _ in client.patched], ["asv-visionos", "asv-tvos", "asv-macos"])
            self.assertIn("nothing was submitted for review", out)

    def fake_asc(self, client):
        @contextlib.contextmanager
        def fake_client(_creds):
            yield client

        creds = tf.Credentials(FAKE_KEY_ID, FAKE_ISSUER, FAKE_APP, "pem")
        return mock.patch.object(tf, "load_credentials", return_value=creds), mock.patch.object(tf, "asc_client", fake_client)

    def test_distribute_dry_run_then_adds_only_missing_builds(self):
        client = FakeClient({})
        creds_patch, client_patch = self.fake_asc(client)
        with creds_patch, client_patch:
            argv = ["distribute", "--version", "1.0", "--build-number", "5", "--group", "Other"]
            code, out, _ = self.run_main(argv)
            self.assertEqual((code, client.patched), (0, []))
            self.assertIn("would add to 'Other': visionos, ios, tvos, macos", out)
            code, out, _ = self.run_main(argv + ["--yes"])
            self.assertEqual(code, 0)
            self.assertEqual({g for g, _ in client.patched}, {"group-Other"})
            self.assertEqual(len(client.patched), 4)
            client.patched.clear()
            code, out, _ = self.run_main(["distribute", "--version", "1.0", "--build-number", "5", "--group", "Internal", "--yes"])
            self.assertEqual((code, client.patched), (0, []))
            self.assertIn("already in 'Internal'", out)

    def test_ship_requires_yes_and_group_before_archiving(self):
        with mock.patch.object(tf, "cmd_archive", side_effect=AssertionError("must not archive")), \
                mock.patch.dict(os.environ, {}, clear=False), \
                mock.patch.object(tf, "read_local_env", return_value={}):
            os.environ.pop("LABSTREAM_TESTFLIGHT_GROUP", None)
            code, _, err = self.run_main(["ship", "--group", "Internal"])
            self.assertEqual(code, 1)
            self.assertIn("--yes", err)
            code, _, err = self.run_main(["ship", "--yes"])
            self.assertEqual(code, 1)
            self.assertIn("--group", err)

    def test_ship_runs_steps_in_order_with_auto_build_number(self):
        calls = []
        def step(name):
            def record(args):
                calls.append((name, args.build_number))
                return 0
            return record
        def prune(args):
            calls.append(("prune", args.keep, args.yes))
            return 0
        with mock.patch.multiple(tf, cmd_archive=step("archive"), cmd_upload=step("upload"),
                                 cmd_status=step("status"), cmd_distribute=step("distribute"),
                                 cmd_prune_archives=prune):
            code, out, _ = self.run_main(["ship", "--group", "Internal", "--yes"])
        self.assertEqual(code, 0)
        self.assertEqual(calls, [("archive", "auto"), ("upload", "auto"), ("status", "auto"),
                                 ("distribute", "auto"), ("prune", 3, True)])
        self.assertIn("nothing was submitted for review", out)

    def test_build_number_resolution(self):
        args = mock.Mock(build_number="auto")
        with mock.patch.object(tf, "run", return_value=subprocess.CompletedProcess([], 0, stdout="1500\n", stderr="")):
            self.assertEqual(tf.build_number(args), "1500")
        self.assertIsNone(tf.build_number(mock.Mock(build_number=None)))
        self.assertEqual(tf.build_number(mock.Mock(build_number="42")), "42")
        with self.assertRaises(tf.ReleaseError):
            tf.build_number(mock.Mock(build_number="1.2"))

    def test_no_review_submission_surface(self):
        source = (ROOT / "scripts/testflight-release.py").read_text()
        self.assertNotIn("reviewSubmissions", source)
        self.assertNotIn("appStoreVersionSubmissions", source)


class FakeStore:
    """App Store Connect behind the real ASCClient: canned GETs, recorded writes, no network."""

    def __init__(self, audience="INTERNAL_ONLY"):
        self.audience = audience  # None leaves buildAudienceType out of the response
        self.builds = {}          # asc platform -> (version, build)
        self.deliveries = {}      # asc platform -> buildUploads state
        self.writes = []

    def deliver(self, platform, version="1.8.3", build="1672"):
        self.builds[platform.asc_platform] = (version, build)

    def request(self, method, path, params=None, body=None):
        params = params or {}
        if method != "GET":
            self.writes.append((method, path, body))
            return None
        if path.endswith("/buildUploads"):
            state = self.deliveries.get(params["filter[platform]"])
            return {"data": [{"attributes": {"state": {"state": state}}}] if state else []}
        if path == "/v1/builds":
            platform = params["filter[preReleaseVersion.platform]"]
            stored = self.builds.get(platform)
            wanted = (params.get("filter[preReleaseVersion.version]"), params.get("filter[version]"))
            if not stored or any(want and want != have for want, have in zip(wanted, stored)):
                return {"data": []}
            attributes = {"version": stored[1]}
            fields = params["fields[builds]"].split(",")
            if "processingState" in fields:
                attributes["processingState"] = "VALID"
            if "buildAudienceType" in fields and self.audience:
                attributes["buildAudienceType"] = self.audience
            return {"data": [{"id": f"new-{platform}", "attributes": attributes}]}
        if path == "/v1/betaGroups":
            return {"data": []}
        if path.endswith("/betaGroups"):
            return {"data": [{"id": "group", "attributes": {"name": "Internal", "isInternalGroup": True}}]}
        if path.endswith("/appStoreVersions"):
            return {"data": [{"id": "asv", "attributes": {"versionString": "1.8.3"},
                              "relationships": {"build": {"data": {"id": "old"}}}}]}
        if path == "/v1/builds/old":
            return {"data": {"attributes": {"version": "1669"}},
                    "included": [{"attributes": {"version": "1.8.0"}}]}
        raise AssertionError(f"unexpected request {method} {path}")


class AudienceWorkflowTests(unittest.TestCase):
    BUILD = ["--version", "1.8.3", "--build-number", "1672"]

    def setUp(self):
        self.tmp = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.commands = []   # (argv, umask) of every xcodebuild call
        self.plists = {}     # platform -> export plist as xcodebuild would read it
        self.fail_upload = None
        self.use_store(FakeStore())
        profile = tf.Profile("P", "UUID-1", "TEAM123456", frozenset({"iOS", "tvOS", "xrOS", "OSX"}),
                             dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=300), ["AB" * 20], pathlib.Path("p"))
        creds = tf.Credentials(FAKE_KEY_ID, FAKE_ISSUER, FAKE_APP, DUMMY_PEM)

        @contextlib.contextmanager
        def fake_client(_creds):
            yield self.client

        for name, value in {
            "run": self.fake_run, "asc_client": fake_client, "ARCHIVES_ROOT": self.tmp / "Archives",
            "DERIVED_DATA": self.tmp / "DerivedData", "installed_identity_sha1s": lambda: {"AB" * 20},
            "app_store_profiles": lambda: [profile], "installer_identity": lambda team: "CD" * 20,
            "scheme_versions": lambda platform: {"version": "1.8.2", "build": "1671", "bundle_id": tf.BUNDLE_ID},
            "source_state": lambda allow: {"head": "abcdef1234567890", "slug": "1-abcdef123456-clean"},
            "validate_archive": lambda plan, archive, allow: [], "check_privacy": lambda archives: [],
            "load_credentials": lambda: creds, "optional_credentials": lambda: creds,
            "read_local_env": lambda *a: {}, "cmd_prune_archives": lambda args: 0,
        }.items():
            self.enterContext(mock.patch.object(tf, name, value))
        self.enterContext(mock.patch.object(tf.time, "sleep", side_effect=AssertionError("must not wait")))

    def use_store(self, store):
        self.store = store
        self.client = tf.ASCClient("unused", FAKE_APP)
        self.client.request = store.request

    def fake_run(self, cmd, **kwargs):
        self.commands.append((cmd, kwargs.get("umask")))
        if "archive" in cmd:
            pathlib.Path(cmd[cmd.index("-archivePath") + 1]).mkdir(parents=True)
        elif "-exportArchive" in cmd:
            archive = pathlib.Path(cmd[cmd.index("-archivePath") + 1])
            platform = next(p for p in tf.PLATFORMS.values() if archive.name.startswith(p.scheme + "-"))
            if platform.key == self.fail_upload:
                raise tf.ReleaseError("xcodebuild failed")
            options = pathlib.Path(cmd[cmd.index("-exportOptionsPlist") + 1])
            self.plists[platform.key] = plistlib.loads(options.read_bytes())
            self.store.deliver(platform)
        else:
            raise AssertionError(f"unexpected command {cmd}")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    def main(self, *argv):
        err, out = io.StringIO(), io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
            code = tf.main(list(argv))
        return code, out.getvalue(), err.getvalue()

    def exports(self):
        return [cmd for cmd, _ in self.commands if "-exportArchive" in cmd]

    def assert_only_group_writes(self, count):
        self.assertEqual({(method, path) for method, path, _ in self.store.writes},
                         {("POST", "/v1/betaGroups/group/relationships/builds")} if count else set())
        self.assertEqual(len(self.store.writes), count)

    def test_internal_only_ship_marks_every_export_and_leaves_store_selections(self):
        code, out, err = self.main("ship", *self.BUILD, "--group", "Internal", "--internal-only", "--yes")
        self.assertEqual(code, 0, err)
        self.assertEqual(set(self.plists), set(tf.PLATFORMS))
        for key, plist in self.plists.items():
            self.assertIs(plist["testFlightInternalTestingOnly"], True, key)
        self.assertEqual(self.plists["macos"]["installerSigningCertificate"], "CD" * 20)
        self.assertIn("audience INTERNAL_ONLY", out)
        self.assertIn("uses 1.8.0 (1669)", out)
        self.assert_only_group_writes(4)

    def test_default_ship_stays_app_store_eligible(self):
        self.use_store(FakeStore("APP_STORE_ELIGIBLE"))
        code, out, err = self.main("ship", *self.BUILD, "--group", "Internal", "--yes")
        self.assertEqual(code, 0, err)
        for plist in self.plists.values():
            self.assertNotIn("testFlightInternalTestingOnly", plist)
        self.assertIn("audience APP_STORE_ELIGIBLE", out)
        self.assert_only_group_writes(4)

    def test_internal_only_ship_stops_before_groups_on_a_wrong_or_missing_audience(self):
        for audience, reported in [("APP_STORE_ELIGIBLE", "APP_STORE_ELIGIBLE"), (None, "not reported")]:
            with self.subTest(audience=audience):
                self.use_store(FakeStore(audience))
                shutil.rmtree(self.tmp / "Archives", ignore_errors=True)
                code, out, err = self.main("ship", *self.BUILD, "--group", "Internal", "--internal-only", "--yes")
                self.assertEqual(code, 1)
                self.assertIn(f"audience is {reported}, expected INTERNAL_ONLY", err)
                self.assertIn(f"audience {reported}", out)
                self.assertEqual(self.store.writes, [])

    def test_one_platform_with_the_wrong_audience_blocks_the_whole_group_assignment(self):
        for platform in tf.PLATFORMS.values():
            self.store.deliver(platform)
        original = self.store.request

        def mixed(method, path, params=None, body=None):
            self.store.audience = ("APP_STORE_ELIGIBLE" if (params or {}).get("filter[preReleaseVersion.platform]") == "MAC_OS"
                                   else "INTERNAL_ONLY")
            return original(method, path, params, body)

        self.client.request = mixed
        code, _, err = self.main("distribute", *self.BUILD, "--group", "Internal", "--internal-only", "--yes")
        self.assertEqual(code, 1)
        self.assertIn("macos build audience", err)
        self.assertEqual(self.store.writes, [])

    def test_a_wrong_export_plist_stops_every_upload(self):
        self.assertEqual(self.main("archive", *self.BUILD)[0], 0)
        real = tf.export_options
        for argv, value in [(["--internal-only"], None), (["--internal-only"], False), (["--internal-only"], "YES"), ([], True)]:
            def broken(plan, internal_only=False):
                options = real(plan, internal_only)
                if plan.platform.macos:  # last in the upload order
                    options.pop("testFlightInternalTestingOnly", None)
                    if value is not None:
                        options["testFlightInternalTestingOnly"] = value
                return options
            with self.subTest(argv=argv, value=value), mock.patch.object(tf, "export_options", broken):
                code, _, err = self.main("upload", *self.BUILD, *argv, "--yes")
                self.assertEqual(code, 1)
                self.assertIn("nothing was uploaded", err)
                self.assertEqual(self.exports(), [])

    def test_version_and_umask_reach_xcode_and_a_failed_platform_can_be_retried(self):
        self.assertEqual(self.main("archive", *self.BUILD)[0], 0)
        for cmd, _ in self.commands:
            self.assertIn("MARKETING_VERSION=1.8.3", cmd)
            self.assertIn("CURRENT_PROJECT_VERSION=1672", cmd)
        self.assertEqual(self.main("validate", *self.BUILD)[0], 0)
        self.fail_upload = "macos"
        self.assertEqual(self.main("upload", *self.BUILD, "--internal-only", "--yes")[0], 1)
        self.assertEqual(set(self.plists), {"visionos", "ios", "tvos"})
        self.fail_upload = None
        self.store.deliveries["MAC_OS"] = "FAILED"
        # Forgetting --internal-only on the retry would send an App Store-eligible Mac build.
        code, _, err = self.main("upload", "--platform", "macos", *self.BUILD, "--yes")
        self.assertEqual(code, 1)
        self.assertIn("already uploaded as INTERNAL_ONLY", err)
        self.assertNotIn("macos", self.plists)
        code, _, err = self.main("upload", "--platform", "macos", *self.BUILD, "--internal-only", "--yes")
        self.assertEqual(code, 0, err)
        self.assertIs(self.plists["macos"]["testFlightInternalTestingOnly"], True)
        self.assertIn("LabstreamMac-1.8.3-b1672-abcdef12.xcarchive", " ".join(self.exports()[-1]))
        self.assertEqual({umask for _, umask in self.commands}, {0o022})

    def test_project_version_is_the_default(self):
        self.assertEqual(self.main("archive", "--platform", "tvos")[0], 0)
        self.assertIn("MARKETING_VERSION=1.8.2", self.commands[0][0])
        for version in ("1.8-beta", ""):
            code, _, err = self.main("archive", "--platform", "tvos", "--version", version)
            self.assertEqual(code, 1)
            self.assertIn("--version", err)

    def test_status_combines_an_explicit_version_with_the_project_build(self):
        self.assertIn("1.8.3 (1671)", self.main("status", "--platform", "tvos", "--version", "1.8.3")[1])

    def test_delivered_but_unlisted_build_is_reported_and_not_uploaded_twice(self):
        self.assertEqual(self.main("archive", "--platform", "visionos", *self.BUILD)[0], 0)
        self.store.deliveries["VISION_OS"] = "PROCESSING"
        code, out, _ = self.main("status", "--platform", "visionos", *self.BUILD)
        self.assertEqual(code, 0)
        self.assertIn("no build yet, upload PROCESSING", out)
        self.assertNotIn("not uploaded", out)
        code, _, err = self.main("upload", "--platform", "visionos", *self.BUILD, "--internal-only", "--yes")
        self.assertEqual(code, 1)
        self.assertIn("do not upload it again", err)
        self.assertEqual(self.exports(), [])
        # The build then appears without a second upload, and --wait returns.
        with mock.patch.object(tf.time, "sleep", side_effect=lambda _: self.store.deliver(tf.PLATFORMS["visionos"])):
            code, out, _ = self.main("status", "--wait", "--platform", "visionos", *self.BUILD)
        self.assertEqual(code, 0)
        self.assertIn("VALID, audience INTERNAL_ONLY", out)

    def test_status_wait_stops_on_a_failed_delivery(self):
        self.assertIn("not uploaded", self.main("status", "--platform", "ios", *self.BUILD)[1])
        self.store.deliveries["IOS"] = "FAILED"
        code, _, err = self.main("status", "--wait", "--platform", "ios", *self.BUILD)
        self.assertEqual(code, 1)
        self.assertIn("failed upload for ios", err)

    def test_select_build_refuses_anything_not_app_store_eligible(self):
        argv = ["select-build", "--platform", "ios", *self.BUILD]
        for audience in ("INTERNAL_ONLY", None):
            for extra in ([], ["--yes"]):
                with self.subTest(audience=audience, extra=extra):
                    self.use_store(FakeStore(audience))
                    self.store.deliver(tf.PLATFORMS["ios"])
                    code, _, err = self.main(*argv, *extra)
                    self.assertEqual(code, 1)
                    self.assertIn("expected APP_STORE_ELIGIBLE", err)
                    self.assertEqual(self.store.writes, [])
        self.use_store(FakeStore("APP_STORE_ELIGIBLE"))
        self.store.deliver(tf.PLATFORMS["ios"])
        self.assertEqual(self.main(*argv, "--yes")[0], 0)
        self.assertEqual([(m, p) for m, p, _ in self.store.writes], [("PATCH", "/v1/appStoreVersions/asv/relationships/build")])


class ArchivePruneTests(unittest.TestCase):
    T0 = dt.datetime(2026, 10, 1, tzinfo=dt.timezone.utc)

    def entry(self, build, day, version="1.7.2"):
        return tf.ArchiveSet(version, str(build), self.T0 + dt.timedelta(days=day), [pathlib.Path(f"b{build}")])

    def test_keeps_newest_uploaded_attached_and_pending_sets(self):
        sets = [self.entry(b, d) for b, d in [(1500, 9), (1499, 8), (1498, 7), (1497, 6), (1496, 5), (2, 4), (1, 3)]]
        sets.sort(key=lambda s: s.created, reverse=True)
        uploaded = {("1.7.2", b) for b in ("1499", "1498", "1497", "1496", "2")}
        attached = {("1.7.2", "2")}
        kept, removed = tf.plan_prune(sets, uploaded, attached, keep=3)
        self.assertEqual([k.build for k in kept], ["1500", "1499", "1498", "1497", "2"])
        self.assertEqual([r.build for r in removed], ["1496", "1"])

    def test_nothing_uploaded_keeps_everything(self):
        sets = [self.entry(2, 2), self.entry(1, 1)]
        kept, removed = tf.plan_prune(sets, set(), set())
        self.assertEqual((len(kept), removed), (2, []))

    def test_archive_sets_group_by_version_and_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            def make(day, name, scheme, build, bundle=tf.BUNDLE_ID, hour=0):
                path = root / day / f"{name}.xcarchive"
                path.mkdir(parents=True)
                (path / "Info.plist").write_bytes(plistlib.dumps({
                    "SchemeName": scheme,
                    "CreationDate": dt.datetime(2026, 10, int(day[-2:]), hour),
                    "ApplicationProperties": {"CFBundleShortVersionString": "1.7.2", "CFBundleVersion": build,
                                              "CFBundleIdentifier": bundle},
                }))
            make("2026-10-04", "a", "Labstream", "1")
            make("2026-10-04", "b", "LabstreamTV", "1", hour=3)
            make("2026-10-13", "c", "LabstreamMac", "2")
            make("2026-10-13", "d", "OtherApp", "2")
            make("2026-10-13", "e", "Labstream", "2", bundle="org.example.other")
            sets = tf.archive_sets(root)
            self.assertEqual([(s.build, len(s.paths)) for s in sets], [("2", 1), ("1", 2)])
            self.assertEqual(sets[1].created.hour, 3)


if __name__ == "__main__":
    unittest.main()
