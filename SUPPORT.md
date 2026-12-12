# Labstream — Support

Labstream is a native Apple-platform client for **your own Plex Media Server, Jellyfin server, or Emby server**.

Labstream runs on Apple Vision Pro, iPhone, iPad, Apple TV (streaming only, no downloads), and Mac.
Which builds are available on each platform, and through which channel, is recorded in the
[release guide](https://github.com/jlipworth/Labstream/blob/main/docs/RELEASES.md).

## Get help

| You want to… | Do this |
| --- | --- |
| Report a bug | In the app, choose **Report a problem** (see [Reporting a problem](#reporting-a-problem)). |
| Ask a question | Check [Common questions](#common-questions), then ask in [Discussions ▸ Q&A](https://github.com/jlipworth/Labstream/discussions/categories/q-a). |
| Suggest an idea | Post in [Discussions ▸ Ideas](https://github.com/jlipworth/Labstream/discussions/categories/ideas). |
| Check known problems | Browse [open bug reports](https://github.com/jlipworth/Labstream/issues?q=is%3Aissue%20is%3Aopen%20label%3Abug). |
| Contact us without a GitHub account, or privately | Email **[support@labstream.app](mailto:support@labstream.app)** (see [Contact](#contact)). |
| Report a security vulnerability | Privately, as described in the [security policy](https://github.com/jlipworth/Labstream/blob/main/SECURITY.md); never in a public issue. |

## Requirements

- Apple Vision Pro running **visionOS 26.0** or later; an iPhone/iPad running **iOS/iPadOS 26.1**
  or later; Apple TV running **tvOS 26.0** or later; or a Mac (Apple silicon or Intel) running **macOS 26.0** or later.
- A reachable **Plex Media Server**, **Jellyfin server**, or **Emby server** you administer or have access to.
  Plex mode uses a Plex account for PIN/OAuth sign-in; Jellyfin supports a server URL with a
  username (password optional) or Quick Connect; Emby supports an Emby Connect PIN or a manual
  server URL with username/password.
- The app does not bundle or sell media. A separate optional project-operated review/demo
  service hosts licensed sample content; normal use needs no Labstream-operated server. Playback and offline
  downloads are for media you are authorized to access on the server you choose.
- Local-network playback is free. Under Plex's current
  [remote playback requirements](https://support.plex.tv/articles/requirements-for-remote-playback-of-personal-media/),
  remote (off-LAN) **video** streaming can require
  Plex Pass or Remote Watch Pass on your account, or Plex Pass on the server owner's
  account. This is a Plex service policy, not a Labstream feature.

## Getting started

1. Launch Labstream and choose Plex, Jellyfin, or Emby.
2. Sign in to the selected backend and choose/enter the server.
3. Browse your libraries, then play. Titles resume where you left off.

Every option on the Settings screen, with its default and the platforms that show it, is described
in the [Settings reference](https://github.com/jlipworth/Labstream/blob/main/docs/SETTINGS.md).

## Common questions

- **A reinstall asks me to sign in again.** A normal upgrade install usually preserves app state.
  Deleting Labstream, erasing the simulator/device, or replacing a distribution build with a
  development build can reset the app container and selected-session state. Canonical credentials
  are Keychain-backed, but availability can still differ by identity, device, and Keychain state,
  so a fresh sign-in may be required.
- **Playback failed / spinner won't clear.** Labstream has a stall watchdog
  that can attempt a bounded recovery and otherwise surfaces a **Playback failed** / Retry overlay.
  Choosing Retry rebuilds the player. If the problem persists, confirm the server is reachable and
  try a lower streaming quality in Settings (see the
  [Settings reference](https://github.com/jlipworth/Labstream/blob/main/docs/SETTINGS.md)).
- **Can I watch away from home?** Remote Plex video can require Plex Pass / Remote Watch
  Pass on your account, or Plex Pass on the server owner's account (a Plex policy).
  Jellyfin and Emby remote access depend on your server/network setup.

## Reporting a problem

**We want to hear about problems.** Labstream has no analytics, so your report is the only way a
bug reaches us, and every report is read. A sentence or two is enough; you do not need to diagnose
anything.

1. Open **Report a problem** in the app. It is on the card shown when playback fails, in
   **Settings ▸ About** and **Settings ▸ Diagnostics**, and on Mac under
   **Help ▸ Report a Problem…**.
2. Say what happened.
3. Choose **Open a GitHub issue**. A short form opens with your note, your app, device and server
   details, and a redacted diagnostic report already filled in. Review it and press
   **Submit new issue**. This needs a free GitHub account, and issues are public.

**No GitHub account?** Choose **Share report…** on the same screen and send it to
[support@labstream.app](mailto:support@labstream.app), or simply email a description with your
device, OS version, backend (Plex, Jellyfin, or Emby) and the app version and build from
**Settings ▸ About**.

**On Apple TV**, Report a problem shows a QR code instead: scan it with your phone to open the same
form with your note and details filled in. To include the diagnostic report, use
**Settings ▸ Diagnostics ▸ Send log to iPhone** and attach the downloaded file to your issue or
email.

**Can't get past sign-in?** Report a problem needs a signed-in session, so email
[support@labstream.app](mailto:support@labstream.app) or use the
[bug report form](https://github.com/jlipworth/Labstream/issues/new?template=bug_report.yml).

For a problem you can repeat, first turn on **Settings ▸ Diagnostics ▸ Enable diagnostic logging**,
make the problem happen once, then report it. The report is redacted before you see it (no tokens,
hostnames, usernames, paths, or media titles); review it before sharing. The
[bug reporting guide](https://github.com/jlipworth/Labstream/blob/main/docs/REPORTING-BUGS.md)
has the full steps, the longer manual form, and what the report does and does not include. If an
[existing issue](https://github.com/jlipworth/Labstream/issues?q=is%3Aissue) already describes your
problem, add your details there.

## Contact

Public questions and bug reports belong on GitHub (see above), so other people can find the answers.
For anything private, such as an account-specific problem or details you would rather not post
publicly, email **[support@labstream.app](mailto:support@labstream.app)**. Send privacy questions
and data-deletion requests to **[privacy@labstream.app](mailto:privacy@labstream.app)**. Report
security vulnerabilities privately to **[security@labstream.app](mailto:security@labstream.app)** or
through GitHub private vulnerability reporting, as described in the
[security policy](https://github.com/jlipworth/Labstream/blob/main/SECURITY.md); never in a public
issue.

Never email passwords, access tokens, or your server's address. Replies currently come from the
maintainer's own email address. The
[Privacy Policy](https://github.com/jlipworth/Labstream/blob/main/PRIVACY.md#email-to-the-project)
explains what happens to an email you send.

## Privacy

See the [Privacy Policy](https://github.com/jlipworth/Labstream/blob/main/PRIVACY.md). Labstream does
not automatically upload app analytics or diagnostic reports. The optional project-operated
review/demo server receives and retains operational data when you select it; see the policy for
server records, resets and unresolved retention limits. Optional
diagnostic reports stay local unless you choose to copy, export, share, or open a GitHub issue;
ordinary playback progress and other backend operations may still be sent to the media server you
selected.
