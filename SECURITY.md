# Security policy

## Supported versions

Security fixes are applied to the latest `main` branch and, when practical, the most recent
published App Store or TestFlight build (see [Release and App Store status](docs/RELEASES.md)).
Older commits, local development builds, and unofficial distributions are not supported release
channels.

## Report a vulnerability privately

Do **not** open a public issue or Discussion for a suspected vulnerability. Report it privately
through either channel:

1. **Email [security@labstream.app](mailto:security@labstream.app).** This works without a GitHub
   account and is checked first.
2. **[GitHub private vulnerability reporting](https://github.com/jlipworth/Labstream/security/advisories/new).**

The same contacts, in the same order, are published in
[`https://labstream.app/.well-known/security.txt`](https://labstream.app/.well-known/security.txt).
If neither channel works for you, wait rather than posting sensitive details in public; ordinary
support issues cannot provide a private security channel.

Include only the minimum information needed to reproduce the problem. Do not include real media
titles, library paths, server names or addresses, usernames, access tokens, client identifiers,
signing material, or unreviewed logs. Use synthetic placeholders and the app's redacted diagnostic
preview where possible.

The maintainer will acknowledge a usable report, assess impact, coordinate a fix and disclosure,
and credit the reporter if requested. Response times are best-effort because this is a
maintainer-run open-source project.

## Scope

Useful reports include credential disclosure, authorization bypass, unsafe URL or media parsing,
private-data leakage, insecure update or signing behavior, and CI/release workflow compromise.
Configuration help and ordinary playback failures belong in the public support channels after
private values have been removed.

## Leaked secrets

CI scans the commits in pushes and pull requests with Gitleaks
([what it covers](docs/DEVELOPMENT.md#secret-scan)). It prints the rule, file, line and commit of a
finding, never the matched value. If it finds a real secret, or you notice one yourself:

1. **Rotate it first.** Revoke the token or key where it was issued. Once pushed, assume it was
   copied; deleting the commit or closing the pull request does not make it safe again.
2. **Tell the maintainer privately** through the channels above if it was pushed. Do not quote the
   value in an issue, a pull request or a commit message.
3. **Remove it from the history.** If it was never pushed, amend or rebase the commit. If it was
   pushed, rewrite the history with `git filter-repo` and force-push. A new commit that deletes the
   value is not enough, and the scan keeps failing.

For a false positive, see [Secret scan](docs/DEVELOPMENT.md#secret-scan). Never add a real secret to
the ignore file or allowlist, even after rotating it.
