# Release and App Store status

This page is the public source of truth for Labstream's distribution status and the release
checks that can safely live in the repository. It does not contain signing identities, App Store
Connect contact details, review credentials, tokens, private server addresses, or other secrets.
Statements about processed builds and App Store Connect are repository records, not a live account
query; verify them in App Store Connect again before any upload or submission.

## Current status

The repository source is **1.8.0 (build 2)** across all four app targets. 1.8.0 is the downloads
overhaul (P1–P7: download admission, cleanup and lifecycle durability, storage accounting, bounded
background wakes, offline playback and shared download rows; see the
[bugs-versus-main audit](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/2026-10-17-downloads-overhaul-bugs-vs-main.md))
plus the work integrated on the same branch: iPhone Duo support and the Xcode 27.1 toolchain
([#419](https://github.com/jlipworth/Labstream/issues/419)), the iOS player and Stats rework,
Emby copy-lane fixes, bounded headless codec regression testing and Mac navigation fixes.

The newest build, **1.8.0 (build 1669)**, was archived on 2026-12-06 from clean `main` commit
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
**Labstream Internal** and selected for the Mac 1.8.0 version. All four platforms now use 1669.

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

**Submitted for App Review on 2026-12-12.** The maintainer submitted all four 1.8.0 versions with
build 1669, one review submission per platform (App Store Connect creates one per platform):
iOS at 19:16 UTC, macOS at 19:16, tvOS at 19:16 and visionOS at 19:17. All four are **Waiting for
Review**. Release is manual on every platform, so an approved version waits at **Pending Developer
Release** until the maintainer releases it. The submitted source is tagged `v1.8.0-build1669`
(`19abf9ea`); the existing `v1.8.0` tag marks the earlier version-bump commit and is unchanged. Keep
the review server and demo account unchanged until every platform has a decision. After release, add
the App Store listing URLs to the website (`TODO(app-store-launch)` in the site repository).

**macOS rejected, then all four resubmitted on 2026-12-14.** iOS was approved on 2026-12-13 and
waited at **Pending Developer Release**. On 2026-12-14 App Review rejected the macOS version on two
guidelines. Guideline 2.4.5(i) asked what `com.apple.security.network.server` is for; the reply
explains that it serves only the loopback media compatibility proxy (see `docs/MACOS.md`), and no
binary change was needed. Guideline 4.1(c) rejected the subtitle "Plex, Jellyfin & Emby client"
because it names other developers' products. The subtitle belongs to the app information that all
four platforms share, and App Store Connect locks it while any version is in review or pending
release. So the iOS release was cancelled (Developer Rejected), the tvOS and visionOS submissions
were withdrawn, the subtitle was changed to "Stream from your media servers", and all four versions
were resubmitted with the same build 1669 at 22:07–22:09 UTC. All four are **Waiting for Review**
again; iOS needs a new approval.

**macOS rejected again on 2026-12-15, resubmitted the same day.** An automated App Review check
rejected the macOS version again for `com.apple.security.network.server`: the reply in the message
thread was not enough, and the explanation also has to be in the App Review Information notes. The
macOS review notes now include it, a reply pointed to them, and macOS was resubmitted with build 1669
at 13:41 UTC. The subtitle issue did not recur. iOS, tvOS and visionOS stayed in the queue.

**iOS and visionOS released on 2026-12-18.** By 14:00 UTC App Review had approved iOS, tvOS and
visionOS, and all three waited at **Pending Developer Release** (manual release). The maintainer
released iOS and visionOS through the App Store Connect API; both reached **Ready for Sale** with
build 1669. tvOS is approved but held at **Pending Developer Release**, and macOS is still
**Waiting for Review** after the 2026-12-15 resubmission. If macOS is later rejected over code it
shares with the other platforms, the fix needs a new build and a follow-up release on the platforms
already released.

The previous build, **1.8.0 (build 1668)**, was archived on 2026-12-05 from branch
`fix/server-prep-queue` at `0b0b1dec` ([#566](https://github.com/jlipworth/Labstream/pull/566),
not yet merged when archived) for Apple Vision Pro, iPhone and iPad, and Apple TV (no Mac build).
Server preparation is capped per backend server (25) instead of globally (5), so Emby Convert work
no longer blocks Plex optimize work and a whole batch reaches the server; a finished render waiting
for a transfer slot frees its prep slot; the recovery scanner always reattaches an admitted prep
row (the field limbo); request order survives a relaunch; and the finalize playback probe no longer
fails every first pass with -11828 on the `.stage` working name. All three processed to **VALID**,
reached **IN_BETA_TESTING** and are in the **Labstream Internal** TestFlight group. None is
selected for the App Store versions (still 1659).

The previous build, **1.8.0 (build 1667)**, was archived on 2026-12-04 from branch
`fix/tvos-batch-dec` at `ed65a2be` (merged to `main` afterwards) for Apple Vision Pro, iPhone and
iPad, and Apple TV (no Mac build). It carries a batch of Apple TV fixes that also touch shared
playback: paused Plex sessions stay alive, Skip Intro and dialogs are reachable from any focus,
full-width browse grids with episode Previous/Next, exit during the end credits marks the item
watched, and chapter thumbnails are cached and prefetched. Build **1666** (same day) is the same
batch without the chapter thumbnail change. Both processed to **VALID**, reached
**IN_BETA_TESTING** and are in the **Labstream Internal** TestFlight group. Neither is selected for
the App Store versions. Build 1665 exists in App Store Connect but its source is not recorded here.

The previous build, **1.8.0 (build 1664)**, was archived on 2026-11-26 from clean `main` commit
`4ec0ae24` for Apple Vision Pro, iPhone and iPad, and Apple TV (no Mac build). It adds the four
playback error-recovery fixes found by the playback TLA+ model (#547) on top of the downloads TLA+
fixes (#505). It processed to **VALID**, reached **IN_BETA_TESTING** and is in the **Labstream
Internal** TestFlight group. It is not selected for the App Store versions. Builds **1662** and
**1663** were uploaded for all four platforms on 2026-11-25, before #505 merged; their source commit
is not recorded here.

An earlier Apple TV-only build, **1.8.0 (build 1661)**, was archived on 2026-11-16 from clean `main`
commit `58b17d87`. It adds **Send log to iPhone** under Settings ▸ Diagnostics and moves the Apple
TV event log to Caches (#466). It processed to **VALID**, reached **IN_BETA_TESTING** and is in the
**Labstream Internal** TestFlight group. It is not selected for the App Store version. The same
commit was first uploaded as **build 1549** because `--build-number auto` was used; that build is
identical in source, also in the internal group, and sorts below 1660, so 1661 was the recommended Apple TV build on 2026-11-16.

An earlier Apple TV-only build, **1.8.0 (build 1660)**, was archived on 2026-11-15 from clean `main` commit
`501e7024`. It moves Apple TV search to the system inline keyboard and makes Select on the current
tab return to that tab's root (#464). It processed to **VALID**, reached **IN_BETA_TESTING** and is
in the **Labstream Internal** TestFlight group. It is not selected for the App Store version, and
the other three platforms were still on build 1659 on 2026-11-15.

The latest recorded processed distribution for all four platforms is **1.8.0 (build 1659)**,
archived on 2026-11-14 from clean `main` commit `b32e0c77`. It adds hold-to-scrub on the Apple TV
timeline (#459) to build 1658, which added the Report a problem changes (#456) from `41276852`. It
processed to **VALID**, reached **IN_BETA_TESTING** and is in the **Labstream Internal** TestFlight
group. Build 1659 was selected for all four 1.8.0 App Store versions on 2026-11-15, replacing
build 1657 (archived on 2026-11-14 from `3647565a`: the paused-queue download fixes (#450)
and the Apple TV feedback, chapter-focus and Stats output changes (#451)), which had replaced build 1656
(archived on 2026-11-12 from `9f1285c9`: the labstream.app links (#440) and the label-colored
selected tab on iPhone and iPad (#443)), which had replaced build 1655 (archived on
2026-11-05 from `b9162746`: the rebrand (#432) on top of the in-app privacy and support links (#427)
and `downloads/overhaul` (#425)). Builds 1523–1653 were
archived from the `downloads/overhaul` integration branch before it landed (uploaded with
`--allow-unpublished`).

On 2026-11-05 the four App Store Connect version drafts were renamed from 1.7.2 to **1.8.0**, and
**1.8.0 (build 1654)** was selected for each platform; later that day **1.8.0 (build 1655)**, with the
new icons, replaced it on all four, and on 2026-11-12 **1.8.0 (build 1656)** replaced that, then on 2026-11-14 **1.8.0 (build 1657)**. 1.7.2 was never submitted or released.
Nothing has been submitted for review. The previous release was **1.6.1 (build 2)** at
`abd1ddcac351`.

`main` is squash-merged, so its commit count (the `--build-number auto` value) is about 140 below
the integration-branch builds. Until the commit count passes 1667, pass an explicit
`--build-number` above the last upload (check App Store Connect first: builds can be uploaded from
another machine before they are recorded here); App Store Connect rejects a lower build number for the same
version. Keep the source version and the processed
binary version separate when reporting release status. 1.8.0 device acceptance is tracked in
[#403](https://github.com/jlipworth/Labstream/issues/403). PMSKit has no app-version constant; the
runtime client identity reads the bundle version and falls back to `0.0.0`.

| Product | Current source | Latest processed (internal TestFlight) | Selected for the App Store version | Open acceptance |
| --- | --- | --- | --- | --- |
| Apple Vision Pro (`Labstream`) | 1.8.0 (build 2) | 1.8.0 (build 1669) | 1.8.0 (build 1669) | Physical TestFlight acceptance and review access. |
| iPhone and iPad (`LabstreamMobile`) | 1.8.0 (build 2) | 1.8.0 (build 1669) | 1.8.0 (build 1669) | Physical iPhone and iPad acceptance; Duo App Store screenshots. The App Review journey passed on a physical iPhone with the 1669 TestFlight build on 2026-12-12. The maintainer has tested on a physical iPhone Duo (the 1649–1653 player-menu changes came from that testing). |
| Apple TV (`LabstreamTV`) | 1.8.0 (build 2) | 1.8.0 (build 1669) | 1.8.0 (build 1669) | Physical Apple TV acceptance. |
| Mac (`LabstreamMac`) | 1.8.0 (build 2) | 1.8.0 (build 1669) | 1.8.0 (build 1669) | Sandbox and live-host acceptance. A 1.8.0 (build 1669) TestFlight install passed a launch, browse and playback smoke on 2026-12-12; the reviewer's Jellyfin sign-in was not repeated on the Mac. |

### 1.8.0 internal TestFlight builds

Newest first. Platform coverage varies by build and is recorded in the change description; "Checked" is the recorded pre-upload
verification, and none of it is physical-device or live-backend acceptance unless stated.

| Date | Build | Commit | What it adds | Checked | Still open |
| --- | --- | --- | --- | --- | --- |
| 2026-12-06 | 1669 | `19abf9ea` | Plex optimize adoption ([#568](https://github.com/jlipworth/Labstream/pull/568)): the poll decodes the type-42 queue item id and adopts a new, locally playable part in that job's `Plex Versions/<label> <id>/` folder before tier matching, so a render Plex encodes above the requested cap (a 1080p 10 Mbps job delivered at about 16 Mbps) is no longer rejected after the completion grace and re-queued. Apple Vision Pro, iPhone and iPad, and Apple TV on 2026-12-06; Mac on 2026-12-11 from the same commit, after a new installer identity was installed. **Selected** on 2026-12-11 for all four 1.8.0 versions, replacing 1659; **submitted for App Review** on 2026-12-12 on all four platforms (tag `v1.8.0-build1669`); resubmitted on all four on 2026-12-14 after the macOS rejection (subtitle change only). | Pre-upload validation (privacy manifest comparison skipped: the Mac archive was validated separately); new PMSKit tests from the field values (red first); full hermetic PMSKit (1976); drift check (`Spec-Unaffected`); visionOS clean build and launch smoke on an unsigned-in simulator. | A Plex optimize whose output overshoots the bitrate cap downloads on the headset without a duplicate render; whether the field duplicate came from an automatic path or a user Retry; an existing overshooting render is still not reused by a new attempt; everything open on 1668; physical acceptance (#403). |
| 2026-12-05 | 1668 | `0b0b1dec` | Server-prep queue ([#566](https://github.com/jlipworth/Labstream/pull/566)): per-server prep cap (25) instead of a global 5, paced submissions and polls, finished renders free their prep slot, the recovery scanner always reattaches an admitted prep row, admission order survives a relaunch, and the finalize playback probe forces the stable container type on the `.stage` working body. Apple Vision Pro, iPhone and iPad, and Apple TV; no Mac build. Not selected for the App Store versions. | Pre-upload validation (privacy manifest comparison skipped without a Mac build); hermetic PMSKit; full macOS hosted suite; all downloads TLA+ default configs plus new prep-lane faithful/mutant configs; drift check; docs hygiene; visionOS simulator build and launch smoke. | Overnight Plex batch and mixed Plex + Emby queueing on the headset; no transient -11828 on finished downloads; Finding P1 (a detached prep job briefly frees its bucket) open; physical acceptance (#403). |
| 2026-12-04 | 1667 (and 1666) | `ed65a2be` | Apple TV batch, shared playback included: paused Plex transcode sessions get a keepalive and one automatic reopen if the server expired the session (fixes LS-PB-002 HTTP 404 on resume); Skip Intro, Up Next and the status dialogs take focus and are reachable with Up from any button; tvOS browse pages drop the pinned navigation title and use full-width grids, episode pages get Season and Previous/Next; Home refreshes Continue Watching after playback; leaving during the end credits or past 90% marks the item watched (Plex scrobble, Jellyfin/Emby mark-played); chapter thumbnails use a per-playback cache with paced background prefetch (pacing unchanged). 1666 is the same branch before the chapter thumbnail change. Apple Vision Pro, iPhone and iPad, and Apple TV; no Mac build. Not selected for the App Store versions. | Pre-upload validation (signing, entitlements; privacy manifest comparison skipped without a Mac build); hermetic PMSKit; macOS hosted Home provider suite; tvOS simulator builds and player/Home fixture UI tests for the new focus behavior; docs hygiene. | Physical Apple TV checks of pause/resume, focus, browse layout and credits exit (maintainer tested 1667 on Apple TV before merge); the Jellyfin and Emby mark-played path against live servers; offline progress is still never synced back; everything open on 1664; physical acceptance (#403). |
| 2026-11-26 | 1664 | `4ec0ae24` | Playback error recovery, from the playback TLA+ model ([#547](https://github.com/jlipworth/Labstream/pull/547)): Retry keeps working after a quality change from the error overlay (#526); Close after a track or quality change from the overlay stops the Plex transcode (#527); a restart from the overlay waits for the failed attempt's stop (#530); the first failed-attempt stop uses a 30-second timeout on Plex and the request timeout on Jellyfin. If the stop remains unconfirmed, Retry can re-send it once per tap with a separate 10-second bound and surfaces LS-PB-008 if it still cannot confirm (#539). Includes the downloads TLA+ fixes ([#505](https://github.com/jlipworth/Labstream/pull/505)). Apple Vision Pro, iPhone and iPad, and Apple TV; no Mac build. Not selected for the App Store versions. Builds 1662 and 1663 (2026-11-25, all four platforms, source commit not recorded) precede it. | Pre-upload validation (signing, entitlements; the four-platform privacy manifest comparison is skipped without a Mac build); full TLC run of the playback and downloads specs; hermetic PMSKit; macOS hosted suite (1032/1037, 8 known issues); iPhone hosted suite (1013, 8 known issues) and iPhone launch smoke; four-platform builds; docs hygiene. | The error-recovery checks against live Plex, Jellyfin and Emby (`TESTING-CHECKLIST.md`, Error-overlay recovery); server behavior the model assumes (#536); visionOS simulator smoke; everything open on 1661 and 1659; physical acceptance (#403). |
| 2026-11-16 | 1661 (and 1549) | `58b17d87` | Apple TV only: Settings ▸ Diagnostics ▸ Send log to iPhone serves the redacted report and event log to a phone on the same network through a QR code while the screen is open; the Apple TV event log moves to Caches ([#466](https://github.com/jlipworth/Labstream/pull/466)). Internal TestFlight on Apple TV. Not selected for the App Store version. Build 1549 is the same commit uploaded with an automatic build number below 1660. | Pre-upload validation (signing, entitlements; the four-platform privacy manifest comparison is skipped for a single platform); Apple TV simulator UI tests for the log screen (download over loopback, wrong-token 404, link closed with the screen) and the feedback screen; hermetic PMSKit suite; iOS and visionOS builds; docs hygiene. | A phone reaching the Apple TV over the network; no local-network prompt on the Apple TV; the event log surviving relaunch in Caches; the macOS hosted lane has an intermittent downloads-test failure that also occurs on `main`; everything open on 1660 and 1659; physical acceptance (#403). |
| 2026-11-15 | 1660 | `501e7024` | Apple TV only: search uses the system inline keyboard with live results, so dictation needs no Done step; Select on the tab that is already showing returns to its root ([#464](https://github.com/jlipworth/Labstream/pull/464)). Internal TestFlight on Apple TV. Not selected for the App Store version. | Pre-upload validation (signing, entitlements; the four-platform privacy manifest comparison is skipped for a single platform); Apple TV simulator UI tests for the Search-tab press, keyboard letter entry, Home browse, feedback screen and launch; docs hygiene. | Dictation and the physical Siri Remote on the new keyboard; the tvOS hosted suite was not rerun; everything open on 1659; physical acceptance (#403). |
| 2026-11-14 | 1659 | `b32e0c77` | Apple TV: holding Left or Right on the player timeline keeps scrubbing and speeds up (10, 30, 60, then 120 seconds a step) instead of moving one step ([#459](https://github.com/jlipworth/Labstream/pull/459)). Internal TestFlight on all four platforms. Not selected for the App Store versions. | Pre-upload validation (signing, entitlements, matching privacy manifests); clean tvOS simulator build with the Apple TV player (7) and Stats (1) UI tests, including the new hold test, which failed before the fix; docs hygiene. | The hold on the physical Siri Remote and its pace; a hold that starts with the controls hidden; the tvOS hosted suite was not rerun; everything open on 1658; physical acceptance (#403). |
| 2026-11-14 | 1658 | `41276852` | Report a problem: a short prefilled "Report from the app" form, a report that always carries its summary and newest events, device model, install source and Jellyfin/Emby server version in the report, crash frames as binary offsets, the environment line in the Apple TV QR code, and new entry points on the playback failure card, the Mac Help menu and Settings ▸ About ([#456](https://github.com/jlipworth/Labstream/pull/456)). Internal TestFlight on all four platforms. Not selected for the App Store versions. | Pre-upload validation (signing, entitlements, matching privacy manifests); hermetic PMSKit (1801); iPhone hosted suite (974) and UI smoke incl. the report screen opening from Settings; Apple TV hosted suite (417), smoke and the QR screen test; Duo and visionOS UI smoke; all four targets build; docs hygiene. | The Mac hosted suite did not pass as a whole (`aRefreshOutageDefersAPlannedRowInsteadOfFailingIt` fails in full runs and passes alone); the prefilled link against the live form; the failure-card button and Mac Help item on screen; a real crash payload and symbolication; TestFlight and App Store install-source values; physical acceptance (#403). |
| 2026-11-14 | 1657 | `3647565a` | Downloads: a download added behind Pause All keeps Resume All in the toolbar, offers Resume on its row and starts on Resume All, and paused or waiting rows keep their posters ([#450](https://github.com/jlipworth/Labstream/pull/450)). Apple TV: Send feedback is a full-screen note field beside a QR code for the prefilled bug form, the Chapters menu opens on the current chapter, and Stats shows the system audio output such as "5.1 · HDMI" ([#451](https://github.com/jlipworth/Labstream/pull/451)). Internal TestFlight on all four platforms. Selected for all four 1.8.0 App Store versions on 2026-11-14, replacing 1656. | Pre-upload validation (signing, entitlements, matching privacy manifests); iPhone hosted suite (972), iPhone UI smoke and the live Downloads-queue test on a clean simulator build; Apple TV hosted suite (416), smoke and four TV UI tests incl. feedback and chapter focus; Mac hosted suite (991); visionOS build; hermetic PMSKit; docs hygiene. | The Apple TV changes on the physical Apple TV; the detailed Stats view overflows its Apple TV panel; #404 at a limit of 1 with original files; physical acceptance (#403). |
| 2026-11-12 | 1656 | `9f1285c9` | The app's and the store listing's privacy, support and marketing links point at labstream.app ([#440](https://github.com/jlipworth/Labstream/pull/440)); the selected tab on iPhone and iPad is label color, because amber was unreadable over warm artwork under the floating tab bar ([#443](https://github.com/jlipworth/Labstream/pull/443)). Selected for all four 1.8.0 App Store versions on 2026-11-12, replacing 1655. | Pre-upload validation (signing, entitlements, matching privacy manifests); for #443 a clean iPhone-simulator build with a live review-catalog capture and the `mobile-hosted`, `mobile-ui-smoke` and `duo-ui-smoke` lanes; hermetic PMSKit; docs hygiene. | The tab change on iPad and in dark appearance; tapping the links on device; physical acceptance (#403). |
| 2026-11-05 | 1655 | `b9162746` | Rebrand ([#432](https://github.com/jlipworth/Labstream/pull/432)): a white Inter Black L on a black tile for every app icon (Icon Composer for iPhone/iPad and Mac; regenerated visionOS and tvOS image stacks and Top Shelf art), the in-app glyph and the sign-in header; brand colors become black and white, with amber kept as a UI color only. Selected for all four 1.8.0 App Store versions, replacing 1654. | Pre-upload validation (signing, entitlements, matching privacy manifests); `generate-brand-assets.py --check`; quiet-machine Mac hosted suite 989/990 (one intermittent offline-subtitle test, [#436](https://github.com/jlipworth/Labstream/issues/436)). | Owner device check of the iPhone/iPad clear and tinted icons, visionOS icon parallax and Apple TV focus parallax; physical acceptance (#403). |
| 2026-11-05 | 1654 | `27b6bf5a` | First 1.8.0 build from `main`: everything above plus in-app Privacy Policy, Support and support-email links in Settings ▸ About and on the sign-in screen, a QR sheet on Apple TV and the Mac Help menu ([#427](https://github.com/jlipworth/Labstream/pull/427)). Selected for all four 1.8.0 App Store versions. | Four-platform builds, Mac hosted suite, hermetic PMSKit, iPhone/iPad/Apple TV simulator screenshots of the new links, docs hygiene, pre-upload validation. | Physical-device acceptance (#403); tapping the links and the Apple TV QR sheet. |
| 2026-11-02 | 1653 | `f1efcae5` | One Stats path palette on every platform (green for direct play, neutral gray for copy and encode); the Connection tile resolves the host on device and reports a VPN route for Tailscale and other tunnels instead of Unknown for custom domains. | 13 Stats summary tests, two mobile Stats UI tests, clean visionOS build and launch smoke, docs hygiene. | New colors on visionOS, tvOS and macOS; the VPN route on a real Tailscale connection. |
| 2026-10-31 | 1651 | `ff57f33d` | iOS player menus: Quality, Subtitles, Audio, Chapters, Speed and Stats become labeled glass capsules when they fit (beside the title, else under the scrubber, else icon-only); Quality is always present and first; the More overflow is gone; the −30/+30 skips return outside ±10. | Clean Duo-simulator build, folded-display capture, 12-test mobile fixture UI suite. | Unfolded inner-display layout on screen; physical Duo; other platforms. |
| 2026-10-31 | 1649 | `8de68dca` | Offline scrubber for Plex, Jellyfin and Emby server and transcoder logs; the iOS player tap scrim dims the whole picture and the bottom group no longer stacks its margin on the home-indicator inset. | Clean Duo-simulator `LabstreamMobile` build, three player-chrome fixture UI tests. | Physical Duo acceptance of the scrim fix; real folds. |
| 2026-10-30 | 1646 | `cbaaf6a5` | Bounded headless audio and video codec regression testing ([#422](https://github.com/jlipworth/Labstream/issues/422)); Emby copy-lane deep seeks no longer race two server transcodes ([#421](https://github.com/jlipworth/Labstream/issues/421), [#420](https://github.com/jlipworth/Labstream/issues/420)): no segment-0 prewarm of a verified copy playlist, the seek-target segment is warmed before attach, and one automatic reopen precedes the video-transcode prompt. | Hermetic PMSKit, Mac hosted suite, four-platform builds, docs hygiene, 20-run Emby deep-seek soak. | Intermittent Emby 4.10.2 server restart loop after mid-file starts; lip sync. |
| 2026-10-26 | 1639 | `484db0fb` | iPhone Duo support ([#419](https://github.com/jlipworth/Labstream/issues/419)): Xcode 27.1 / iOS 27.1 SDK, fold-aware mobile shell and player, two-column Settings in regular width (unfolded Duo, iPad), one Downloads list in every width with no detail page. | Hermetic PMSKit (including Linux CI), docs hygiene, four-platform builds, mobile hosted and UI smoke, Duo UI smoke lane, tvOS hosted and UI smoke. | Physical Duo; real Device Hub folds; cross-backend playback; Duo App Store screenshots. |
| 2026-10-26 | 1569 | `81ece411` | Emby 4K video-copy audio no longer cuts in and out ([#420](https://github.com/jlipworth/Labstream/issues/420)): the fragmented-MP4 copy lane requests 2-second segments, and playback details report converted audio. | Hermetic PMSKit, docs hygiene, macOS host Emby start/resume/deep-seek. | Listening check; deep-seek reopen race (#421, fixed in 1646). |
| 2026-10-24 | 1567 | `41f6f6dd` | Every Home video shelf uses 2:3 poster cards; episodes show season/show posters. | Hermetic PMSKit, Home shelf fixture unit and iPhone UI tests, iPhone runtime smoke. | Physical-device and live-backend acceptance. |
| 2026-10-23 | 1565 | `76dbbd14` | Staged player transport status: show delay, minimum hold, spinner-to-card escalation, size-class card sizing on iPhone/iPad, centering between player chrome. | App tests, iPhone/iPad buffering-fixture UI test, hermetic PMSKit, four-platform builds, visionOS runtime smoke. | Physical-device and live-backend acceptance. |
| 2026-10-22 | 1561 | `a9ab14f4` | Query-consistent Search presentation and bounded title ranking; owned download-test fixture cleanup. The keychain and download-backlog investigations do not change production behavior. | Two Mac hosted runs, iPhone/tvOS Search tests, four-platform runtime checks, repository hygiene. | Physical-device and live-backend acceptance. |
| 2026-10-22 | 1555 | `00614949` | Mac navigation and window-close fixes, Home shelf layout corrections, workflow tooling. | Signing, entitlement, version and privacy-manifest checks. | Physical-device and live-backend acceptance. |
| 2026-10-18 | 1545 | `6c14515d` | Aggregate download speed stays visible across static Range segment boundaries ([#416](https://github.com/jlipworth/Labstream/issues/416)). | — | Device acceptance (#403). |
| 2026-10-18 | 1543 | `4dc82ede` | Restricted Offline status moves into navigation chrome (a "Server unreachable" subtitle or visionOS toolbar label plus a Reconnect action) ([#415](https://github.com/jlipworth/Labstream/issues/415)). | — | Device acceptance (#403). |
| 2026-10-18 | 1541 | `25bc6917` | Every queued Plex optimize or Emby Convert job is submitted at once, so a batch renders while the app is suspended; finished renders wait for a transfer slot ([#414](https://github.com/jlipworth/Labstream/issues/414)). | — | Device acceptance (#403). |
| 2026-10-18 | 1537 | `12466ea1` | Foreground recovery for crawling background range tasks ([#409](https://github.com/jlipworth/Labstream/issues/409)); fixed Pause All / Resume All for mixed queues ([#410](https://github.com/jlipworth/Labstream/issues/410)); posters for queued rows ([#412](https://github.com/jlipworth/Labstream/issues/412)); configurable simultaneous downloads ([#404](https://github.com/jlipworth/Labstream/issues/404)); aggregate speed after sleep ([#379](https://github.com/jlipworth/Labstream/issues/379)); single-line finished-row summary. | — | Device acceptance (#403). |
| 2026-10-17 | 1523 | `49e186f0` | Downloads overhaul P1–P7. | — | Device acceptance (#403). |

### 1.7.2 build history

**1.7.2 (build 2)** supersedes the never-uploaded build 1 source; the `v1.7.2` tag remains the
build 1 source milestone. On 2026-10-14, clean Apple Distribution–signed build 2 Release archives
for all four targets were built from `ce97958f` with stable Xcode 27, validated as described in the
[publication sequence](#coordinated-publication-sequence), uploaded through Xcode Organizer,
processed to **Ready to Submit**, and selected for their 1.7.2 platform versions. Readable Xcode
aggregate privacy reports from those exact archives agree with the published label, and every
packaged app manifest declares SystemBootTime `35F9.1`. Earlier local correction archives
(including the pre-integration set from `07fba33d`) are not the tagged binaries and must not be
presented as such. Prior archive sets are not substitutes for these checks.

Later `scripts/testflight-release.py ship` runs used commit-count build numbers
(`--build-number auto`) without version-bump commits. All processed to **VALID** and are in the
internal TestFlight group:

| Date | Build | Commit | Notes |
| --- | --- | --- | --- |
| 2026-10-17 | 1513 | `43196be4` | First performance pass (#372, #373, #377, #378) and tvOS UI-test build fix (#370). Not selected. |
| 2026-10-16 | 1506 | `6faff16f` | Player Stats signal-chain redesign (#367). Not selected. |
| 2026-10-16 | 1503 | `b63d1757` | Emby/Plex season-download admission fix (#363). **Selected** for the 1.7.2 platform versions, replacing build 2; not submitted. |
| 2026-10-16 | 1501 | `4b65b353` | Offline launch gate (#355), iOS player chrome fix (#356), corrected App Review notes (#359). Not selected. |
| 2026-10-15 | 1490 | `4c8de88c` | First command-line `ship` run. The Mac upload was retried from the same archive after the `.pkg` export gained its installer signing identity. Not selected. |

The 1.7.1 source milestone includes bounded DV/HDR delivery investigation and probe
validation. The P7 HDR10-base candidate remains default-off and DEBUG-only on macOS;
full-suite and cross-backend/hardware acceptance gates remain open in the
[DV investigation](https://github.com/jlipworth/Labstream/blob/main/docs/research/dv-p7-decoder-boundary.md).

### Product record and version numbers

The four targets share the neutral `org.labstream.Labstream` bundle identifier and are intended
for one App Store Connect universal-purchase record. The earlier private visionOS 1.6.0 build used
a retired personal-namespace identifier; it is not the publication record for 1.6.1 and cannot be
migrated because Apple freezes a record's bundle identifier after its first build upload.

The publication topology is one product record with four platform versions and four binary
archives: the `LabstreamMobile` iOS archive covers both iPhone and iPad, while visionOS, tvOS, and
macOS each use their own archive. Metadata, screenshots, build selection, review notes, and
acceptance remain platform-specific even when the platforms share one purchase record. A platform
must not be marked ready merely because another platform passed review.

The earlier recorded App Store Connect state included the shared app information, free price
schedule, a **Data Not Collected** privacy answer (since superseded; see the current audit below),
platform descriptions, review contacts,
build selections, manual-release settings, and one privacy-safe synthetic placeholder screenshot for
each submitted device family. Those screenshots prove the capture and upload path, but they are not
the intended public product-page set. In that recorded state, app availability was not enabled.
Licensed demo media, final screenshot capture and review, demo review access, review notes,
physical-platform acceptance, storefront scope, Digital Services Act status where applicable, and
final submission remain open.

`1.8.0` is the current source marketing version (`CFBundleShortVersionString`). The number in
parentheses is the App Store build number (`CFBundleVersion`). A new marketing version begins at
build 1; each replacement upload for the same platform and marketing version must use a higher
build number. The repository's
[`bump-version` skill](https://github.com/jlipworth/Labstream/blob/main/.claude/skills/bump-version/SKILL.md)
owns the per-platform bump, tagging, and verification procedure.

## Current release audit and deferred scope

The [2026-09-15 disclosure audit](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/audits/2026-09-15-prerelease-disclosure-audit.md)
is a historical source audit, not current account certification. Its wording and required-reason
API fixes landed in PRs #329 and #328. The October 2026 continuation applied the
owner-approved collection mapping and generated readable Xcode aggregate reports from all
four fresh, distribution-signed local correction archives. The shared App Store Connect
privacy label was published and reloaded to verify the seven declared data types, linked to
users, with tracking off. Functionality is declared for all seven; user ID, device ID and
product interaction also declare personalization. The tvOS binary manifest omits crash
summaries because that MetricKit path is absent on tvOS.

This resolves the exercised blank-report generation problem, not every privacy or release
gate. Since 2026-11-05, support and privacy email (`support@` and `privacy@labstream.app`) is
stored outside GitHub in the maintainer's mailbox, kept until deletion is requested. The privacy
policy discloses this. End-to-end demo database/log/edge/backup retention remains unverified. Also on 2026-11-05, the App Review contact email on all four 1.7.2
drafts was changed to `appstore@labstream.app`. The Apple TV privacy-policy text in App Store
Connect replaced its "storage outside GitHub is not yet verified" sentence with the support/privacy
email disclosure; App Store Connect releases that change with the next app version. The updated Apple TV policy was saved for the next app version.
All four App Store Connect version drafts now show 1.7.2, with descriptions that identify
the separate optional demo service. On 2026-10-14 each draft was switched from the
inherited 1.6.1 (build 2) binary to 1.7.2 (build 2); the drafts are still not
submission-ready. Review access remains unverified.
The updated public policy is live on GitHub Pages, deployed from `main` at `52afc52` on
2026-10-15. A fresh issue-state check found
[#325](https://github.com/jlipworth/Labstream/issues/325) already closed externally; that status
is not evidence that the retention/storage uncertainties above were resolved.
[#326](https://github.com/jlipworth/Labstream/issues/326) stayed open until the exact signed
build 2 archive reports were checked on 2026-10-14.

[#259](https://github.com/jlipworth/Labstream/issues/259), disconnected cold-launch access to
completed downloads, was **deferred by user decision** for the 1.7.2 (build 2) candidate. The
typed session-restore offline launch gate (PR #355) is now on `main` for the next candidate, but
physical-device acceptance is open: keep the issue open and do not advertise reliable offline
cold launch as verified.

The [licensed-media capture plan](https://github.com/jlipworth/Labstream/blob/main/docs/plans/2026-09-15-store-demo-capture.md)
retains final screenshots, storefront attribution, age suitability and clean-install reviewer
journeys as open gates. Recorded provenance is not a fresh deployed-catalog hash check.

## 1.7.2 release-candidate scope

The coordinated **1.7.2 (build 2)** candidate includes the merged playback-error and
bounded-cleanup work, required-reason uptime declaration, and current disclosure and
screenshot guidance. Build 2 adds the Search-stack reset for ⌘F and new macOS toolbar
queries over a pushed result ([#334](https://github.com/jlipworth/Labstream/issues/334));
the iPad/visionOS ⌘F entry point ([#335](https://github.com/jlipworth/Labstream/issues/335))
remains open.

The release owner explicitly deferred these issues for this candidate on 2026-09-29:

- [#324](https://github.com/jlipworth/Labstream/issues/324): HEVC Rext 4:4:4 playback
  and the observed Jellyfin server-worker cleanup race;
- [#322](https://github.com/jlipworth/Labstream/issues/322): Emby P8 deep-seek
  investigation and remaining controlled validation;
- [#258](https://github.com/jlipworth/Labstream/issues/258): iOS player-chrome
  size/position changes and clipping. The stable safe-area envelope (PR #356) is now on `main`
  for the next candidate; physical iPhone confirmation remains open (see
  [MOBILE-IOS.md](MOBILE-IOS.md)).

These are accepted deferrals, not fixes or passing acceptance results. Keep the issues
open and preserve their evidence. The #259 offline-cold-launch deferral above applies to this
candidate too. [#331](https://github.com/jlipworth/Labstream/issues/331), Stats
readability redesign, is low-priority follow-up and not a release blocker.

Candidate preparation does not close the physical-device, privacy/disclosure,
signed-archive report, screenshot, reviewer-access, or Account Holder gates below.
TestFlight upload and App Review submission require separate authorization.

### Local correction validation

Hermetic PMSKit, repository hygiene, iPhone/tvOS hosted tests, the Mac suite under default
parallelism, iPhone/iPad/tvOS semantic fixtures and the passive visionOS fixture passed for the
candidate on installed beta simulator runtimes. The Emby stop-before-reopen ordering work does not
prove server worker exit; see the
[ordering investigation](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/audits/2026-10-04-emby-reopen-session-overlap.md).
Exact source-matched cross-backend parity, audible output, subtitles, next-episode behavior,
broader source coverage, physical iPad/Vision Pro/Apple TV and TestFlight acceptance remain open.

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
   uploaded. `archive` writes manual-distribution-signed archives to Xcode's Organizer folder,
   `validate` checks each archive plus the four-app privacy manifest comparison, and
   `upload --yes` uploads with an App Store Connect API key.
   `distribute --group <internal group> --yes` adds already-processed builds to an internal
   TestFlight group. Organizer remains the place to generate the aggregate privacy report. For an on-demand build to internal testers,
   choose an integer above every uploaded build for the version on the selected platforms.
   `ship --build-number <n> --group <internal group> --yes` runs the sequence and adds the
   processed builds to that group. One of those builds can then be selected for review. Successful
   ships prune local archives to the newest three uploaded sets plus any set attached to an App
   Store version (`prune-archives` dry-runs the same policy).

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
   TestFlight state, and beta groups. A new platform version can inherit the previous version's
   build; `select-build` shows which versions still point at an older build and `--yes`
   attaches the new one. It never submits for review.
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

The reviewer and screenshot lane is the Labstream-controlled Jellyfin review catalog chosen in the
[licensed-media capture plan](https://github.com/jlipworth/Labstream/blob/main/docs/plans/2026-09-15-store-demo-capture.md)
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
- [x] Clean Release archives for the current **1.7.2 (build 2)** source were produced from
      `ce97958f`, validated, and uploaded for all four platforms on 2026-10-14.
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
- [ ] Replace the staged single-image synthetic placeholders with final, reviewed
      screenshot sets for every required App Store device size;
      the Vision Pro set includes at least one 3840 × 2160 image. Apple permits up to ten
      screenshots and up to three optional app previews per supported size and localization. See
      Apple's current
      [screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications)
      before capture because requirements can change.
      On 2026-11-15 the placeholders were replaced through `scripts/asc-screenshots.py` with
      four live-catalog images each (Home, Movies, details, playback) for iPhone 6.3-inch and
      6.9-inch, iPad 13-inch (landscape), Apple TV, Apple Vision Pro and Mac, captured against
      review catalog `open-films-v6` and approved by the release owner. iPhone Duo sets are not
      uploaded (not required until April 2027; only the outer display is captured). The film
      credits are published at <https://labstream.app/credits/> and linked from each description;
      the descriptions in App Store Connect still need `asc-metadata.py push`.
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
      type. Contact Info ▸ Email Address is not declared. Today email is sent from the user's own
      mail account outside the app, but if the app gains an in-app Email action
      ([#426](https://github.com/jlipworth/Labstream/issues/426)), the owner must decide between
      declaring Email Address and documenting the optional-disclosure conditions. Still open: verify
      end-to-end demo database/log/edge/backup retention against the published answers
      ([#325](https://github.com/jlipworth/Labstream/issues/325) is closed, but its closure does
      not resolve these). See the [bounded privacy audit](https://github.com/jlipworth/Labstream/blob/main/docs/evidence/audits/2026-09-16-review-service-privacy-audit.md) for
      the data-type mapping and owner approval gates. No App Store Connect answer is changed
      by documentation edits. Required-reason API declarations are a separate packaging check
      ([#326](https://github.com/jlipworth/Labstream/issues/326)), not a collection exemption.
- [ ] Verify export-compliance answers against the exact candidate and linked dependencies.
      `ITSAppUsesNonExemptEncryption` remains false in source; this is not a new binary/account
      certification.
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
