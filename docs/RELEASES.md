# Release and App Store status

This page is the public source of truth for Labstream's distribution status and the release
checks that can safely live in the repository. It does not contain signing identities, App Store
Connect contact details, review credentials, tokens, private server addresses, or other secrets.
Statements about processed builds and App Store Connect are repository records, not a live account
query; verify them in App Store Connect again before any upload or submission.

## Current status

**TestFlight Internal Only, 2027-01-01.** All four **1.8.4 (build 1696)** Release archives came
from clean [`cc42364d`](https://github.com/jlipworth/Labstream/commit/cc42364d36a8)
on `main`. The version and build number were set at archive time. The project itself was set to the
same values afterwards. Changes since 1.8.3 (build 1676) include:

- Jellyfin and Emby films start again on a slow connection instead of failing after 32 seconds.
- Adaptive Bitrate no longer goes back to a quality that just failed.
- Emby keeps the resume position when a reopened stream is closed, and resumes films on slow connections.
- Emby library reads are tried once more after a server error.
- A Plex download stays on its own server when another one is selected, and is tried again after an empty answer.
- Music stays marked as playing when a new song starts, and resumes after a call at that moment.

Apple processed all four uploads on 2027-01-01. Each reported `VALID`, `INTERNAL_ONLY` and `IN_BETA_TESTING`
in App Store Connect and is in the **Labstream Internal** group. Build 1696 cannot be selected for the
App Store, and no 1.8.4 App Store version was created. The previous internal-only build was
**1.8.3 (build 1675)** on 2026-12-29 from `04f4a218`.

**App Store.** **1.8.3 (build 1676)**, from clean
[`ca6c20b0`](https://github.com/jlipworth/Labstream/commit/ca6c20b027ff), was submitted on all four
platforms on 2026-12-29. Apple approved it for iPhone, iPad and Apple TV, and it was released there
through the App Store Connect API on 2027-01-01. Apple Vision Pro and Mac were still
**Waiting for Review** that day, with manual release selected, so **1.8.0 (build 1669)** stays live
on those two. [#403](https://github.com/jlipworth/Labstream/issues/403) tracks the device checks.

| Product | Internal TestFlight | App Store selection | App Store state | Open checks |
| --- | --- | --- | --- | --- |
| Apple Vision Pro (`Labstream`) | 1.8.4 (1696) | 1.8.3 (1676) | Waiting for Review | Physical headset and TestFlight sweep (#403). |
| iPhone and iPad (`LabstreamMobile`) | 1.8.4 (1696) | 1.8.3 (1676) | Ready for Sale | Physical iPhone and iPad sweep (#403), Duo screenshots (#419). |
| Apple TV (`LabstreamTV`) | 1.8.4 (1696) | 1.8.3 (1676) | Ready for Sale | [Physical Siri Remote checks](TVOS.md#what-simulator-evidence-cannot-prove) (#246, #403). |
| Mac (`LabstreamMac`) | 1.8.4 (1696) | 1.8.3 (1676) | Waiting for Review | Sandbox and live-host acceptance. |

Local fixture checks for 1.8.1 covered Home on all four platforms, including iPhone and iPad layouts.
On the Apple TV simulator, Back returned focus to the card that opened the detail page. Moving
to the next card, up to the Home tab and back down restored the second card. Physical TestFlight
installs and live-server playback still need device checks.

### 1.8.0 App Store history

1.8.0 includes the [downloads overhaul](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/2026-10-17-downloads-overhaul-bugs-vs-main.md)
covering download admission, cleanup, lifecycle durability, storage accounting, bounded
background wakes, offline playback and shared download rows. It also includes iPhone Duo support
and the Xcode 27.1 toolchain ([#419](https://github.com/jlipworth/Labstream/issues/419)), the iOS
player and Stats rework, Emby copy-lane fixes, codec regression tests and Mac navigation fixes.

The selected build, **1.8.0 (build 1669)**, was archived on 2026-12-06 from clean `main` commit
`19abf9ea` ([#568](https://github.com/jlipworth/Labstream/pull/568)) for Apple Vision Pro, iPhone
and iPad, and Apple TV; the Mac build followed from the same commit on 2026-12-11. A finished Plex optimize is now adopted by its own queue-item
folder (`Plex Versions/<label> <id>/`) before any resolution/bitrate matching, so a render that
Plex encodes above the requested bitrate cap no longer fails with "could not locate the resulting
version" and triggers a duplicate render. All three processed to **VALID**, reached
**IN_BETA_TESTING** and are in the **Labstream Internal** TestFlight group. On 2026-12-11 all three
were selected for their 1.8.0 App Store versions, replacing 1659 (submitted on 2026-12-12; see below). The same
day a new Mac Installer Distribution certificate was created through the App Store Connect API, its
identity installed on the release Mac and backed up in the release 1Password vault, and a Mac 1669
build was archived from the same commit, validated, uploaded, processed to **VALID**, added to
**Labstream Internal** and selected for the Mac 1.8.0 version. All four 1.8.0 versions use 1669.

On 2026-12-12 the maintainer ran the App Review journey from the review notes on a physical iPhone
with the 1669 TestFlight build, signing in to the dedicated Jellyfin review account. It passed with no
issues. The reviewer journey is the same on every platform, so this one run is the release's
reviewer-path check; it does not replace physical acceptance on the other devices (#403). The same
day a Mac TestFlight smoke of 1669 passed on the release Mac: the TestFlight app updated the install
from 1663 to 1669 (TestFlight Beta Distribution signature), the app launched signed in to Plex and
loaded Home, a title's details opened, and a trailer played after the "Allow video transcoding?"
prompt (original playback is the known copy-lane limit on that Mac's SDR display), then the app quit
cleanly with no crash report. The reviewer's Jellyfin sign-in was not repeated on the Mac. Also on
2026-12-12, all four 1669 builds were confirmed in App Store Connect as using no non-exempt
encryption (matching `ITSAppUsesNonExemptEncryption = false` in each archive), the published App
Privacy label was confirmed to match the 1669 privacy manifests (seven data types linked to the user,
none used for tracking), and the 24 screenshots (four per display class) were confirmed complete at
full resolution.

**Submitted for App Review on 2026-12-12.** The maintainer submitted 1.8.0 (1669) for iOS,
macOS and tvOS at 19:16 UTC and for visionOS at 19:17. All four entered **Waiting for Review**
with manual release selected. The submitted source is tagged `v1.8.0-build1669` (`19abf9ea`).
The existing `v1.8.0` tag marks the earlier version-bump commit. Track the App Store listing
URLs in the site repository (`TODO(app-store-launch)`).

**macOS rejected, then all four resubmitted on 2026-12-14.** iOS was approved on 2026-12-13 and
waited at **Pending Developer Release**. On 2026-12-14 App Review rejected the macOS version on two
guidelines. Guideline 2.4.5(i) asked what `com.apple.security.network.server` is for; the reply
explains that it serves only the loopback media compatibility proxy (see `docs/MACOS.md`), and no
binary change was needed. Guideline 4.1(c) rejected the subtitle "Plex, Jellyfin & Emby client"
because it names other developers' products. The subtitle belongs to the app information that all
four platforms share, and App Store Connect locks it while any version is in review or pending
release. So the iOS release was cancelled (Developer Rejected), the tvOS and visionOS submissions
were withdrawn, the subtitle was changed to "Stream from your media servers", and all four versions
were resubmitted with the same build 1669 at 22:07–22:09 UTC. All four returned to **Waiting for
Review**, including iOS, which needed a new approval.

**macOS rejected again on 2026-12-15, resubmitted the same day.** An automated App Review check
rejected the macOS version again for `com.apple.security.network.server`: the reply in the message
thread was not enough, and the explanation also has to be in the App Review Information notes. The
macOS review notes now include it, a reply pointed to them, and macOS was resubmitted with build 1669
at 13:41 UTC. The subtitle issue did not recur. iOS, tvOS and visionOS stayed in the queue.

**iOS and visionOS released on 2026-12-18.** By 14:00 UTC App Review had approved iOS, tvOS and
visionOS, and all three waited at **Pending Developer Release** (manual release). The maintainer
released iOS and visionOS through the App Store Connect API; both reached **Ready for Sale** with
build 1669. tvOS remained at **Pending Developer Release** and macOS was still **Waiting for
Review** after the 2026-12-15 resubmission.

**macOS approved on 2026-12-21 and released on 2026-12-22 (UTC).** After about six days at
**Waiting for Review**, the maintainer requested an expedited review on 2026-12-21
(Apple's expedite form now takes only the app
and platform, with no free-text reason). App Review approved macOS at 23:42 UTC the same day, so the
entitlement explanation in the review notes was enough. macOS was released through the App Store
Connect API on 2026-12-22 (UTC) and reached **Ready for Sale** with build 1669. tvOS remained on hold.

**tvOS released on 2026-12-29.** App Store Connect blocked the 1.8.3 draft until the approved
1.8.0 (1669) reached **Ready for Sale**.

### 1.8.0 release build & TestFlight milestones

Full build-by-build TestFlight history (builds 1523–1668) lives in Git history and tags. Key 1.8.0 milestones:

| Date | Build | Commit | Milestone |
| --- | --- | --- | --- |
| 2026-12-06 / 12-11 | **1669** | `19abf9ea` (`v1.8.0-build1669`) | **Shipped App Store build (all four platforms Ready for Sale).** Adds Plex optimize queue-item folder adoption ([#568](https://github.com/jlipworth/Labstream/pull/568)) on top of all 1.8.0 milestones below. |
| 2026-12-05 | 1668 | `0b0b1dec` | Per-server prep cap (25), paced submissions/polls, finished-render slot release, `.stage` playback-probe type fix ([#566](https://github.com/jlipworth/Labstream/pull/566)). |
| 2026-12-04 | 1666–1667 | `ed65a2be` | Paused Plex keepalive & one-shot session-expiry reopen, tvOS focus/browse/credits-watched fixes, chapter thumbnail cache & prefetch. |
| 2026-11-26 | 1664 | `4ec0ae24` | Playback TLA+ error-recovery fixes ([#547](https://github.com/jlipworth/Labstream/pull/547)) + Downloads TLA+ fixes ([#505](https://github.com/jlipworth/Labstream/pull/505)). |
| 2026-11-14–16 | 1657–1661 | `3647565a`..`58b17d87` | Report-a-problem form & diagnostics ([#456](https://github.com/jlipworth/Labstream/pull/456)), Apple TV hold-to-scrub ([#459](https://github.com/jlipworth/Labstream/pull/459)), inline Search keyboard ([#464](https://github.com/jlipworth/Labstream/pull/464)), QR Send log to iPhone ([#466](https://github.com/jlipworth/Labstream/pull/466)), Pause/Resume All queue fixes ([#450](https://github.com/jlipworth/Labstream/pull/450)). |
| 2026-11-05–12 | 1654–1656 | `27b6bf5a`..`9f1285c9` | Downloads overhaul + iPhone Duo merged to `main` ([#425](https://github.com/jlipworth/Labstream/pull/425)), Labstream rebrand & icons ([#432](https://github.com/jlipworth/Labstream/pull/432)), `labstream.app` privacy/support links ([#427](https://github.com/jlipworth/Labstream/pull/427), [#440](https://github.com/jlipworth/Labstream/pull/440)). |
| 2026-10-17–11-02 | 1523–1653 | `49e186f0`..`f1efcae5` | `downloads/overhaul` integration builds (P1–P7 downloads, iPhone Duo, iOS player chrome/Stats rework, Emby copy-lane fixes, headless codec regression testing). |

### Product record and version numbers

The four targets share the neutral `org.labstream.Labstream` bundle identifier under one App Store
Connect universal-purchase record (`LabstreamMobile` covers iPhone and iPad; visionOS, tvOS, and
macOS each use their own archive). Metadata, screenshots, build selection, review notes, and
acceptance remain platform-specific.

`1.8.4` is the current source marketing version (`CFBundleShortVersionString`). Every replacement
upload for a platform and marketing version must use a higher build number. New versions on
iOS, visionOS and tvOS can start at build 1. On Mac, [build numbers must increase across all
versions](https://developer.apple.com/documentation/xcode/preparing-your-app-for-distribution).
Include internal-only uploads when choosing the next number. Squash merges can leave the
`main` commit count used by `--build-number auto` behind App Store Connect. `preflight` and
`upload` refuse a number that is not above every listed build: within the marketing version on
iOS, visionOS and tvOS, and across all versions on Mac. Pass the higher `--build-number` they name.

PMSKit has no app-version constant. The runtime client identity reads the bundle version and
falls back to `0.0.0`. The repository's
[`bump-version` skill](https://github.com/jlipworth/Labstream/blob/main/.agents/skills/bump-version/SKILL.md)
owns the per-platform bump, tagging, and verification procedure.

## Privacy label and open deferrals

- **App Privacy label:** Published and verified against all four 1.8.0 (build 1669) privacy
  manifests (seven data types linked to the user for functionality, with tracking off; tvOS omits
  MetricKit crash summaries; `SystemBootTime` `35F9.1` declared). Support and privacy email
  (`support@` / `privacy@labstream.app`) is stored outside GitHub in the maintainer's mailbox until
  deletion is requested, as disclosed in `PRIVACY.md`.
- **Accepted open follow-ups:** [#259](https://github.com/jlipworth/Labstream/issues/259) (offline
  cold-launch device acceptance), [#258](https://github.com/jlipworth/Labstream/issues/258) (iOS
  player-chrome physical check), [#322](https://github.com/jlipworth/Labstream/issues/322) (Emby
  DV P8 deep-seek), [#324](https://github.com/jlipworth/Labstream/issues/324) (HEVC Rext 4:4:4),
  [#335](https://github.com/jlipworth/Labstream/issues/335) (iPad/visionOS ⌘F over pushed Search),
  and [#419](https://github.com/jlipworth/Labstream/issues/419) (physical Duo & Duo App Store
  screenshots ahead of Apple's April 2027 iOS 27.1 SDK requirement). The P7 HDR10-base fallback
  candidate remains DEBUG-only and default-off on macOS ([#316](https://github.com/jlipworth/Labstream/issues/316);
  see [dv-p7-decoder-boundary.md](https://github.com/jlipworth/Labstream/blob/main/docs/research/dv-p7-decoder-boundary.md)).

## Coordinated publication sequence

For a new coordinated archive set or the first public release, use this order. If the neutral
App Store Connect record already exists, verify it and add the required platform version instead of
creating a duplicate record:

1. In the Apple Developer account, confirm the neutral App ID and required capabilities, then make
   an Apple Distribution signing identity and platform-appropriate App Store provisioning available
   to Xcode. Do not commit certificates, private keys, profiles, account identifiers, or exports.
2. Create the new App Store Connect app for `org.labstream.Labstream`, then add the visionOS,
   iOS/iPadOS, tvOS, and macOS platform versions to that one universal-purchase record. Do not reuse
   the retired personal-identity visionOS record.
3. From the exact public release commit, produce and locally validate one archive each for
   `Labstream`, `LabstreamMobile`, `LabstreamTV`, and `LabstreamMac`. Confirm identity, version,
   build, entitlements, minimum OS, architecture, and device family before upload.

   Use `scripts/testflight-release.py` for steps 3 and 4 (the `testflight-deploy` skill
   documents the flow). `preflight` checks clean published source, per-scheme version/build,
   App Store profiles, the Apple Distribution identity, and that the build number is not already
   uploaded. To prepare a new version from an unchanged published commit, pass
   `--version <marketing version>` and `--build-number <n>` to every step, including retries.
   `archive` writes manual-distribution-signed archives to Xcode's Organizer folder,
   `validate` checks each archive plus the four-app privacy manifest comparison, and
   `upload --yes` uploads with an App Store Connect API key.
   `distribute --group <internal group> --yes` adds already-processed builds to an internal
   TestFlight group. Organizer can generate the aggregate privacy report.

   Choose the [next build number](#product-record-and-version-numbers) from App Store Connect.
   The standard `ship --build-number <n> --group <internal group> --yes` uploads App Store-eligible
   builds and adds them to the named group after processing. Successful runs keep the newest
   three uploaded archive sets, sets attached to an App Store version and newer pending sets
   (`prune-archives` previews the cleanup).

   For [TestFlight Internal Only](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/),
   add `--internal-only` to `ship` or `upload`. A tester group only controls who receives a build.
   This option restricts the build itself, and Apple does not let you change it after upload. The
   helper sets `testFlightInternalTestingOnly` and reads every export plist back before it sends
   the first archive. `ship --internal-only` and `distribute --internal-only` add nothing to a
   group unless App Store Connect reports `INTERNAL_ONLY` for every selected build. A group with
   automatic distribution can receive a build before that check. Skip App Store selection and
   submission. `select-build` refuses any build not reported as `APP_STORE_ELIGIBLE`.

   The script exists because Xcode 27 `xcodebuild` cannot use an account signed in through Xcode
   Settings ▸ Apple Accounts (`No Accounts`), and tvOS automatic signing fails while the team has
   no registered Apple TV. It therefore signs manually and scopes the profile to the app target,
   because Swift package targets reject a global `PROVISIONING_PROFILE_SPECIFIER`.

   The API key lives in 1Password and is read through a read-only service account whose token is
   kept in the login Keychain; local references stay in the gitignored `scripts/asc.local.env`.
   The key is written only to a private temporary file for the duration of a command. Never
   commit or publish the key, its identifiers, the team ID, or the service-account token.
4. Upload each archive and wait for App Store Connect processing. Treat warnings or missing
   platform associations as blockers; do not advance a different binary merely because it shares
   the version number. `scripts/testflight-release.py status --wait` reports processing,
   TestFlight state, audience, and beta groups. `no build yet, upload PROCESSING` means Apple has
   the delivery but does not list the build yet. Wait for it. `upload` refuses to send it again.
   A new platform version can inherit the previous version's build; `select-build` shows which
   versions still point at an older build and `--yes` attaches the new one. It never submits for
   review.
5. Establish the reviewer environment and its licensed sample-media inventory, then capture and
   privacy-review the final platform-specific screenshot sets. Complete shared app information plus
   platform metadata, build selection, privacy/export answers, review notes, and review access.
   Product-page text and review notes live in `appstore/metadata/` and are edited by pull request;
   `scripts/asc-metadata.py diff` compares them with App Store Connect and `push --yes` writes the
   reviewed text. Review contact details, demo credentials, and the review server address stay only in
   App Store Connect.
6. Install processed builds through TestFlight on every submitted device family, starting from a
   fresh install for the identity boundary and sign-in checks. Record the platform-specific gates
   below.
7. Add only accepted platform versions for review. The final submit action and storefront scope
   remain Account Holder decisions.

## Reviewer environment

App Review needs a reproducible path that does not depend on a private home network, short-lived
token, personal media library, VPN, or reviewer-created server. Prefer a dedicated review account
and a small non-personal library whose media and artwork are licensed for this use. The environment
must support the same backend choice and core browse/play journey documented in the review notes
and remain available throughout review.

A public Jellyfin demonstration service may be evaluated as a candidate, but it is not automatically
an acceptable dependency: confirm the operator permits App Review use, credentials are stable,
Apple networks can reach it, and the sample library exercises the submitted clients. If any of
those conditions is uncertain, run a dedicated review-only Jellyfin instance instead. Keep its
credentials only in App Store Connect. Test the final instructions from clean installs on Vision
Pro, iPhone, iPad, Apple TV, and Mac before submission.

The reviewer and screenshot lane is the Labstream-controlled Jellyfin review catalog documented in
[App Store screenshot automation](APP-STORE-SCREENSHOTS.md)
([#280](https://github.com/jlipworth/Labstream/issues/280)). The 2026-08-22 evaluation of the
official stable public demo established compatibility only; Labstream supports its passwordless
Jellyfin login as of [issue #283](https://github.com/jlipworth/Labstream/issues/283). It was not
adopted because its shared account is mutable, downloads are disabled, service resets can
interrupt sessions, and permission for third-party App Store marketing screenshots is unverified.

Prefer a Labstream-controlled review instance with a deterministic catalog of original,
public-domain, or appropriately Creative Commons media. Record every title, artwork source,
license, attribution requirement, and permitted screenshot/review use in a repository manifest;
do not use commercial movie or television artwork merely because a metadata provider can return
it. The same catalog should drive automated screenshots and the reviewer journey so the captured
UI matches the environment Apple can actually test.

## Apple-platform release checklist

### Repository and binary

Checked boxes below reflect the latest recorded evidence; re-verify external account, TestFlight,
and App Store Connect state before relying on them for a new submission.

- [ ] The release commit contains no credentials, private endpoints, signing files, diagnostic
      bundles, or personal media data, including in newly added files.
- [ ] `PMSKit` hermetic tests, repository hygiene, strict MkDocs, and the affected native test
      matrix pass.
- [x] The previous processed **1.6.1 (build 2)** Release archives were produced for iOS/iPadOS,
      visionOS, tvOS, and macOS with the intended Xcode release and Apple Distribution signing;
      every archive reports the neutral bundle identifier and expected marketing version/build.
- [x] The previous processed **1.6.1 (build 2)** archives are reproducible from their exact public
      release commit. If that commit changes after a preflight archive, rebuild rather than treating
      the older archive as the submission binary.
- [x] The previous processed **1.6.1 (build 2)** platform archives pass Xcode validation and App Store
      Connect processing without compliance or binary warnings.
- [x] Each selected **1.6.1 (build 2)** App Store Connect build reports the intended minimum OS,
      device family, entitlements, and supported architecture.
- [x] Clean Release archives for the previous **1.7.2 (build 2)** source were produced from
      `ce97958f`, validated, and uploaded for all four platforms on 2026-10-14.
- [x] Clean Release archives for **1.8.0 (build 1669)** were produced from `19abf9ea`, validated,
      uploaded, processed to **VALID**, added to **Labstream Internal**, and selected for all four
      platform versions (iOS/iPadOS, visionOS, and tvOS on 2026-12-06; macOS on 2026-12-11).
- [x] All four **1.8.1 (build 1670)** internal-only archives from `93b30086` passed signature,
      provisioning, entitlement, device family, architecture, debug symbol and privacy manifest
      checks. App Store Connect confirmed [internal testing on 2026-12-22](#current-status).
- [x] All four **1.8.2 (build 1671)** internal-only archives from `3eaddd0b` passed signature,
      provisioning, entitlement and privacy manifest checks. App Store Connect confirmed
      internal testing on 2026-12-26.
- [x] All four **1.8.2 (build 1672)** internal-only archives from `691678e5` passed signature,
      provisioning, entitlement and privacy manifest checks. App Store Connect confirmed
      internal testing on 2026-12-27.
- [x] All four **1.8.3 (build 1675)** internal-only archives from `04f4a218` passed signature,
      provisioning, entitlement and privacy manifest checks. App Store Connect confirmed
      internal testing on 2026-12-29.
- [x] All four **1.8.4 (build 1696)** internal-only archives from `cc42364d` passed signature,
      provisioning, entitlement and privacy manifest checks. App Store Connect confirmed
      [internal testing on 2027-01-01](#current-status).
- [x] App Store Connect processing completes without compliance or binary warnings for every
      **1.7.2 (build 2)** upload, and each build is selected for its platform version.
- [x] Clean **1.7.2 (build 1490)** archives from `4c8de88c` were built, validated, uploaded, and
      processed for all four platforms on 2026-10-15 through `scripts/testflight-release.py`, and
      added to the internal TestFlight group. They are not selected for the platform versions.
- [x] Clean **1.7.2 (build 1501)** archives from `4b65b353` were built, validated, uploaded, and
      processed for all four platforms on 2026-10-16 through `scripts/testflight-release.py ship`,
      and added to the internal TestFlight group. They are not selected for the platform versions.
- [x] Clean **1.7.2 (build 1503)** archives from `b63d1757` were built, validated, uploaded, and
      processed for all four platforms on 2026-10-16, added to the internal TestFlight group, and
      selected for each 1.7.2 platform version (superseded on 2026-11-05: the versions became 1.8.0
      with build 1654 selected, then 1655).
- [x] Clean **1.7.2 (build 1506)** archives from `6faff16f` were built, validated, uploaded, and
      processed for all four platforms on 2026-10-16 and added to the internal TestFlight group.
      They are not selected for the platform versions.
- [x] Clean **1.7.2 (build 1513)** archives from `43196be4` were built, validated, uploaded, and
      processed for all four platforms on 2026-10-17 and added to the internal TestFlight group.
      They are not selected for the platform versions.
- [ ] A physical Vision Pro TestFlight smoke covers first launch, sign-in, browse, playback,
      seeking, subtitles, audio, Cinema, background/foreground, and diagnostics. Simulator smoke
      is useful but does not replace this gate.
- [ ] Physical iPhone and iPad TestFlight smokes cover compact and regular-width navigation,
      sign-in, playback, downloads, lifecycle, diagnostics, and accessibility.
- [ ] A physical Apple TV TestFlight smoke covers Siri Remote focus/input, sign-in, browse,
      playback, long-play behavior, audio/HDR routing, lifecycle, and accessibility. Downloads are
      intentionally absent from this platform.
- [ ] A TestFlight Mac smoke covers sandboxed sign-in, browse, playback, keyboard/media keys,
      window lifecycle, downloads, diagnostics, and accessibility on the supported architectures.
- [ ] The release commit is publicly available as corresponding GPLv3 source. Create the annotated
      coordinated tag `vX.Y.Z` only after the version commit exists and tagging is authorized.

### Product-page metadata

- [ ] App name, subtitle, category, age rating, description, keywords, copyright, and availability
      are complete and match the product that was tested.
- [x] The description states that Labstream connects to a server selected by the user, provides no
      media, and is unofficial and unaffiliated with Plex, Jellyfin, and Emby.
- [x] The public support URL and privacy-policy URL resolve over HTTPS:
      [Support](https://labstream.app/support/) and
      [Privacy](https://labstream.app/privacy/). The app links, `appstore/metadata` URLs and the
      App Store Connect fields all use these; the github.io copies remain, with canonical tags
      pointing here.
- [x] App Store Connect matches: `scripts/asc-metadata.py diff` was clean on 2026-11-12 after the
      review notes were pushed with the review catalog's new sample titles (`open-films-v4`), and
      the Apple TV privacy-policy text (web-only) ends with `labstream.app/privacy`.
- [x] Replace the staged single-image synthetic placeholders with final, reviewed
      screenshot sets for every required 1.8.0 App Store device size;
      the Vision Pro set includes at least one 3840 × 2160 image. Apple permits up to ten
      screenshots and up to three optional app previews per supported size and localization. See
      Apple's current
      [screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications)
      before capture because requirements can change.
      On 2026-11-15 the placeholders were replaced through `scripts/asc-screenshots.py` with
      four live-catalog images each (Home, Movies, details, playback) for iPhone 6.3-inch and
      6.9-inch, iPad 13-inch (landscape), Apple TV, Apple Vision Pro and Mac, captured against
      review catalog `open-films-v6` and approved by the release owner (confirmed complete at full
      resolution for 1.8.0 build 1669 on 2026-12-12). Still open for future releases: iPhone Duo
      screenshot sets (deferred until required ahead of April 2027; only the outer display is
      captured today), and adding the published film-credits link
      (<https://labstream.app/credits/>; source in `CREDITS.md`) to
      `appstore/metadata/*/en-US/description.txt` and pushing via `asc-metadata.py push`.
- [ ] Final screenshots show only licensed demo media and contain no account, server, network, or
      personal information. At minimum, cover Home, library browsing, a title detail surface, and
      playback; add Downloads only on platforms that ship it and platform-specific features only
      where they are actually available.
- [ ] Screenshot automation can reproduce the accepted set from clean fixture/review state for
      iPhone, iPad, Mac, Apple TV, and Apple Vision Pro, and the exported files pass the repository
      size/privacy manifest validator before upload.
- [ ] App Privacy: the shared label is published with seven data types linked to the user and
      tracking off; the earlier **Data Not Collected** answer is superseded. Support email
      (`support@`/`privacy@labstream.app`, kept in the maintainer's mailbox until deletion is
      requested) is disclosed in the privacy policy and falls under the declared Customer Support
      type. Contact Info ▸ Email Address is not declared. The app now ships `mailto:support@labstream.app`
      handoff links ([#426](https://github.com/jlipworth/Labstream/issues/426)), while composition and
      sending still happen in the user's own external mail app; the owner should confirm whether to
      keep Contact Info ▸ Email Address undeclared under optional-disclosure conditions or declare it. Still open: verify
      end-to-end demo database/log/edge/backup retention against the published answers
      ([#325](https://github.com/jlipworth/Labstream/issues/325) is closed, but its closure does
      not resolve these). See the [bounded privacy audit](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/audits/2026-09-16-review-service-privacy-audit.md) for
      the data-type mapping and owner approval gates. No App Store Connect answer is changed
      by documentation edits. Required-reason API declarations are a separate packaging check
      ([#326](https://github.com/jlipworth/Labstream/issues/326)), not a collection exemption.
- [x] Verify export-compliance answers against the exact 1.8.0 (build 1669) candidate and linked
      dependencies: confirmed in App Store Connect on 2026-12-12 that all four 1669 builds use no
      non-exempt encryption, matching `ITSAppUsesNonExemptEncryption = false` in source (re-verify
      for future releases if dependencies or encryption usage change).
- [ ] Evaluate any storefront accessibility feature claims on each submitted platform against
      Apple's criteria; source labels and passing tests alone do not establish support.

- [x] Inspect app/dependency privacy manifests and the Xcode aggregate privacy report from
      each exact signed Release archive (visionOS, iOS/iPadOS, tvOS, macOS). Confirm the
      SystemBootTime `35F9.1` declaration and its actual-use restrictions; unsigned/source
      checks do not close this gate. See [packaging verification](DEVELOPMENT.md#required-reason-privacy-manifest-packaging)
      and [issue #326](https://github.com/jlipworth/Labstream/issues/326).

### TestFlight and App Review

- [x] The recorded TestFlight beta description, feedback contact, and **What to Test** text are
      current. Internal builds remain available for 90 days; Apple currently permits up to 100 internal App Store
      Connect users. See the current [TestFlight overview](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview).
- [x] Review contact information is complete in App Store Connect. Do not commit it here.
- [ ] Because the app requires sign-in, App Review has a stable, non-expiring demo path and clear
      steps for choosing a backend, signing in, browsing a library, and playing authorized sample
      media. Store credentials only in App Store Connect, never in Git or issue comments.
- [ ] The review environment is reachable from Apple networks without a VPN or private DNS, uses
      non-personal sample media that may be shown to reviewers, and is tested from a fresh install
      on every submitted platform. If a community demo service is used, verify its current terms,
      stability, credentials, and permission for App Review before depending on it.
- [ ] Do not enable public availability, add a platform version for review, or submit the app until
      the licensed-media manifest, final screenshot sets, and clean-install reviewer journey above
      have been accepted.
- [ ] Review notes explain local-network access, direct connections to user-selected servers,
      optional offline downloads, the absence of bundled media, and where Cinema mode is found.
- [ ] Review notes call out platform differences: one iOS binary serves iPhone and iPad; tvOS has
      no downloads/offline surface; Cinema is visionOS-only; and macOS uses a sandboxed native app.
- [x] The correct build is attached to each platform version before **Add for Review** and the final
      **Submit for Review** action. See Apple's current
      [submission procedure](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-app).

### Account-holder and legal gates

These gates cannot be completed by source changes or automation:

- [x] The Account Holder reviews and accepts any current Apple Developer Program agreement.
- [ ] Trader status is declared. Apple requires a declaration even when an app is not offered in
      the EU; EU distribution by a trader requires verified public contact information. See
      Apple's [EU Digital Services Act guidance](https://developer.apple.com/help/app-store-connect/manage-compliance-information/manage-european-union-digital-services-act-trader-requirements/).
- [ ] Agreements, tax, banking, pricing, territories, and release method are configured as required
      for the selected business model and storefronts.
- [ ] The Account Holder explicitly approves the final storefront scope and submission.

## Public-release closeout

After approval, verify the live product page and its support/privacy links, publish the exact
corresponding source and release notes, create the authorized annotated tag, and record the
released platform/version in this page. Do not describe an internal TestFlight build as a public
App Store release.

## After launch: monitoring

`scripts/asc-digest.py` is a read-only daily digest for the maintainer: new customer reviews (with
platform where App Store Connect attributes it), Xcode Organizer diagnostic signatures (hangs, disk
writes, launches) for the newest builds of the current marketing version on each platform, and
TestFlight crash and screenshot feedback. It reuses the `testflight-release.py` credentials, issues
only `GET` requests, and writes `digest.md`/`digest.json` to the gitignored
`artifacts/asc-digest/<date>/`; stdout carries counts only. A state file there limits each run to
items not seen before (`--all` ignores it; `--since 7d` widens the window). `--logs` and
`--attachments` save diagnostic/crash logs and feedback screenshots to the same private directory.
Review text, nicknames, tester emails, and logs are personal data: never paste them into issues,
commits, or public docs. Endpoints that return 403/404 (common before the app is public) are listed
as unavailable rather than failing the run. See [Scripts](SCRIPTS.md).

`scripts/feedback-triage.py draft` turns that digest into private issue drafts, one per TestFlight
feedback item and review, with suggested labels. Write a title and a summary in your own words,
then `scripts/feedback-triage.py file <draft> --yes` creates the issue from the public part only.
`scripts/feedback-triage.py label --yes` adds platform and backend labels to issues that arrived
through the app's **Report a problem** form. For a crash in such a report, run
`scripts/symbolicate-report.py --archive <the build's .xcarchive>` on the pasted report to turn
the app's `Labstream +0x…` frames into function names.
