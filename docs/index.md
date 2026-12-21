# Labstream

Labstream is a native Apple-platform media client for a Plex Media Server, Jellyfin server, or
Emby server that you administer or are authorized to access. It connects to the server you choose;
the app does not bundle or sell media. A separate optional project-operated review/demo service
hosts licensed sample content; see the [Privacy Policy](privacy.md).

The repository contains four coordinated native targets: Apple Vision Pro, one universal
iPhone/iPad target (including the iPhone Duo foldable), a streaming-only Apple TV target, and a
native Mac target. Vision Pro, iPhone/iPad and Mac also download media for offline playback.
**1.8.0 (build 1669)** is live on the App Store for Apple Vision Pro and iPhone/iPad, Apple TV is
approved (Pending Developer Release), Mac is in App Review, and the repository also supports local
source builds. The [release and App Store status](RELEASES.md) page is the single source of truth
for the current source version, processed binaries, platform gates, and submission readiness.

Labstream does not automatically upload app analytics or diagnostic reports. If you select the
project-operated review/demo server, it receives normal server requests and retains operational
records separately from app diagnostics. A diagnostic report leaves the device only after you explicitly copy,
export, share, or open a bug report.

```mermaid
flowchart TD
  accTitle: Labstream service topology
  accDescr: Labstream targets Apple Vision Pro, iPhone, iPad, Apple TV, and Mac; it connects directly to a user-selected Plex, Jellyfin, or Emby server, including the optional project-operated Jellyfin demo with retained operational records, and makes a diagnostic report available only after the user chooses to copy, export, or share it.
  Spatial[Apple Vision Pro] --> App[Labstream]
  Mobile[iPhone / iPad] --> App
  TV[Apple TV] --> App
  Mac[Mac] --> App
  App --> Plex[Plex Media Server]
  App --> Jellyfin[Jellyfin server]
  App --> Emby[Emby server]
  App --> Demo[Optional project-operated Jellyfin demo]
  Demo --> Records[Server records, logs and backups]
  App --> Report[User-initiated diagnostic report]
  Report --> Destination[Destination chosen by user]
  Destination --> Issue[Optional GitHub bug report]
```

## Choose a path

### Users

- [Support and troubleshooting](support.md) — requirements, sign-in, playback, and diagnostics.
- [Settings reference](SETTINGS.md) — every Settings option, its default, and where it appears.
- [Report a bug](REPORTING-BUGS.md) — reports are wanted and every one is read; the app's
  **Report a problem** fills in a short form with a redacted report.
- [Privacy policy](privacy.md) — local storage, server communication, and user-initiated reports.
- [Release and App Store status](RELEASES.md) — current source version, processed builds, and open
  acceptance gates.

### Contributors

- [Contributing](CONTRIBUTING.md) — workflow, architecture boundaries, documentation lanes, and
  privacy rules.
- [Development setup](DEVELOPMENT.md) — platform builds, exact-product smoke checks, and cleanup.
- [Testing strategy](TESTING-STRATEGY.md) — native matrix, hosted tests, evidence tiers, and
  physical-device gates.
- [Agent playback troubleshooting](AGENT-PLAYBACK-TROUBLESHOOTING.md) — bounded playback fixtures,
  admitted live scenarios, and evidence interpretation.
- [Headless playback testing](HEADLESS-PLAYBACK-TESTING.md) and the
  [private media corpus](MEDIA-CORPUS-TESTING.md) — server-free codec regression and bounded
  release coverage.
- [Scripts catalog](SCRIPTS.md) — validation, simulator, deploy and probe helpers.
- [Manual validation checklist](https://github.com/jlipworth/Labstream/blob/main/TESTING-CHECKLIST.md)
  — the repository's current cross-platform acceptance matrix.

### Platform and architecture readers

- [iOS and iPadOS target](MOBILE-IOS.md), [tvOS target](TVOS.md), and [macOS target](MACOS.md).
- [Architecture overview](ARCHITECTURE.md), [code map](CODE-MAP.md), and [backend model](BACKENDS.md).
- [Playback](PLAYBACK-ARCHITECTURE.md), [downloads and offline](DOWNLOADS-OFFLINE.md),
  [music](MUSIC-DESIGN.md), [persistence](PERSISTENCE.md), and [system integration](SYSTEM-INTEGRATION.md).
- [Diagnostics and privacy](DIAGNOSTICS-PRIVACY.md) and [App Store screenshot automation](APP-STORE-SCREENSHOTS.md).

### Project policies

- [Security policy](https://github.com/jlipworth/Labstream/blob/main/SECURITY.md) — private
  vulnerability reporting.
- [Code of conduct](https://github.com/jlipworth/Labstream/blob/main/CODE_OF_CONDUCT.md).
- [GPLv3 App Store additional permission](app-store-exception.md).

## What this site contains

These pages describe the current source tree: how to build it, how to report problems safely, and
how the major subsystems fit together. Repository-internal material stays outside the published
navigation; see [Documentation information architecture](CONTRIBUTING.md#documentation-information-architecture).

## Repository

Source lives at [github.com/jlipworth/Labstream](https://github.com/jlipworth/Labstream).
