---
name: testflight-deploy
description: Archive, validate, upload, distribute, and select coordinated Labstream builds for TestFlight with scripts/testflight-release.py. Use when the user asks to ship, push a build to their devices, upload, publish to TestFlight, archive a release, check App Store Connect processing, or attach a build to an App Store version. Never submits for App Review.
---

# TestFlight deploy

`scripts/testflight-release.py` owns the whole command-line path for the four App Store targets
(`Labstream`, `LabstreamMobile`, `LabstreamTV`, `LabstreamMac`). Do not drive Xcode Organizer or the
App Store Connect website for these steps; the canonical sequence and gates are in
`docs/RELEASES.md` ▸ Coordinated publication sequence.

## Authorization boundaries

- `preflight`, `archive`, `validate`, `status`, and a `select-build` dry run are read-only toward
  App Store Connect and may run without asking.
- `upload --yes`, `ship --yes`, and `distribute --yes` need explicit user authorization for
  that build set.
- `select-build --yes` changes App Store version drafts; confirm with the user first.
- App Review submission is not implemented and stays an Account Holder action. Never submit,
  release, or change storefront availability.

## Prerequisites (one-time, user-owned)

- Apple Distribution identity in the login keychain and unexpired App Store profiles for the
  bundle on iOS/visionOS, tvOS, and macOS (`preflight` reports days remaining).
- Gitignored `scripts/asc.local.env` with `LABSTREAM_ASC_OP_ITEM=op://<vault>/<item>` for a
  1Password item holding `key_id`, `issuer_id`, `app_id`, and the PEM key in its notes, plus
  `LABSTREAM_OP_SA_KEYCHAIN_SERVICE=<service>` naming a login-Keychain entry that holds a
  read-only 1Password service-account token for that vault. Without the service account every
  new shell triggers a 1Password approval prompt; do not loop on `op` calls.
- Never print, commit, or paste the key, key ID, issuer ID, app ID, team ID, vault/item IDs, or
  the service-account token. The script masks account identifiers; keep `--verbose` local.

## On-demand continuous build

Check the requested audience first. It is fixed at upload and cannot be changed afterwards.

- **App Store eligible (default).** The build goes to an internal group and can later be selected
  for an App Store version. The group only controls who receives it.
- **[TestFlight Internal Only](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/)
  (`--internal-only`).** The build can never go to external testers or the App Store. Skip
  `select-build`, which refuses it.

```sh
git switch main && git pull --ff-only
# Set NEXT_BUILD above all uploads for this version on the selected platforms, and for Mac above
# all uploads of any version. Preflight refuses a lower number and names the next one.

# App Store eligible:
scripts/testflight-release.py ship --build-number "${NEXT_BUILD:?set NEXT_BUILD first}" --group "<internal group>" --yes

# TestFlight Internal Only:
scripts/testflight-release.py ship --internal-only --build-number "${NEXT_BUILD:?set NEXT_BUILD first}" --group "<internal group>" --yes
```

With `--internal-only` the helper reads every export plist back before it sends the first archive,
and adds nothing to the group unless App Store Connect reports `INTERNAL_ONLY` for every selected
build. If the audience is missing or wrong, stop and report it. A group with automatic distribution
can receive the build before that check.

`ship` runs preflight, archive, validate, and upload with the explicit build number, waits for processing, and adds the builds to the
internal group. The group can default from `LABSTREAM_TESTFLIGHT_GROUP` in `scripts/asc.local.env`.
After a successful ship it prunes `~/Library/Developer/Xcode/Archives`: it keeps the newest three
uploaded archive sets, every set attached to an App Store version, and any set newer than the
newest upload (pending or failed), and deletes the rest. Run
`scripts/testflight-release.py prune-archives` for a dry run and `--yes` to prune by hand.
It uploads to the project's current marketing version, which must still be open in App Store
Connect (not yet approved or released). To ship a new version from an unchanged published commit,
add `--version <marketing version>`. Run it in the background: archiving four platforms and
processing take most of an hour.

## Step-by-step flow

```sh
# 1. Version/build bumped and merged first (bump-version skill); release from published main.
git switch main && git pull --ff-only

# 2. Checks: clean source, versions, manually managed profiles, identity, and that the build is
#    new and above every build already uploaded for the version.
scripts/testflight-release.py preflight

# 3. Archives go to ~/Library/Developer/Xcode/Archives/<date>/ (visible in Organizer);
#    build/DerivedData-archive is removed afterwards. Takes several minutes per platform.
scripts/testflight-release.py archive

# 4. Identity, version/build, clean slug, signature, App Store profile, entitlements, and the
#    four-app privacy manifest comparison.
scripts/testflight-release.py validate

# 5. Only after the user authorizes the upload (add --internal-only for TestFlight Internal Only):
scripts/testflight-release.py upload --yes

# 6. Processing, TestFlight state, audience, beta groups, and which build each platform version uses.
scripts/testflight-release.py status --wait

# 6b. Internal group membership (skip if the group distributes automatically). Add
#     --internal-only for an internal-only build set to check its audience first.
scripts/testflight-release.py distribute --group "<internal group>" --yes

# 7. App Store-eligible builds only. A new App Store version can inherit the previous version's build. Dry run, then confirm.
scripts/testflight-release.py select-build
scripts/testflight-release.py select-build --yes
```

Use `--platform visionos|ios|tvos|macos` (repeatable) for a single-platform replacement build;
the privacy comparison runs only when all four are selected. Every build step takes
`--version` and `--build-number` to use a set other than the project's current numbers.
Right after a successful export, `status` can say `no build yet, upload PROCESSING`: Apple has the
delivery but does not list the build yet. Wait with `status --wait`. `upload` refuses to send that
build again. `upload FAILED` can be retried.

`validate` and `upload` check the archive itself (clean source-derived build ID from a commit on
`origin/main`), not the current checkout, so a failed upload can be retried later with
`upload --platform <p> --build-number <n> --yes`. Repeat the original `--version` and
`--internal-only` options, and name only the platforms that failed. `upload` refuses an audience
that differs from a platform of the same version and build that App Store Connect already lists.
Platforms still processing may not be listed, so do not rely on that check alone. The Mac upload is a `.pkg` signed with the
team's installer identity (3rd Party Mac Developer Installer), which must be in the keychain. Every
build step accepts `--version <v>` and `--build-number auto|<n>`. Use the same values across the
steps of one build set. Preflight compares the build number within the marketing version, and for
Mac across [all versions](https://developer.apple.com/documentation/xcode/preparing-your-app-for-distribution).
The commit count used by `auto` can lag behind uploaded builds after squash merges.

The helper runs Xcode archives and exports with the normal `022` file creation mask, whatever the
shell uses. A restrictive `077` mask can make `Contents/_CodeSignature/CodeResources` readable only
by its owner, and Apple can reject that installer even when local signature verification passes.
Archives made outside the helper need the same mask. The private key directory and key file stay
at `0700` and `0600`.

## After upload

- Record the archive commit, upload date, processing result, and selection in `docs/RELEASES.md`
  through a docs PR.
- The aggregate privacy report is still generated from Organizer (archive context menu) when the
  data-collection label needs re-review.
- Physical TestFlight acceptance on each device family remains the user's gate.
- Once builds reach testers or the store, `scripts/asc-digest.py` (read-only) collects new reviews,
  diagnostic signatures, and TestFlight feedback into the private, gitignored
  `artifacts/asc-digest/`; relay only its stdout counts, never review or tester text.
