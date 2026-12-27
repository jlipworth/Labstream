#!/usr/bin/env bash
# Scan commits for secrets with Gitleaks (.gitleaks.toml, .gitleaksignore). Needs gitleaks on PATH.
#
#   pull request            commits not on the target branch
#   push to another branch  commits not on the default branch
#   anything else           all history of the commit: main, manual runs, and local runs of HEAD
#
# An empty or unknown range also scans all history. A fetch or Git error fails the check.
# CI_PREV_COMMIT_SHA is not used: Woodpecker takes it from the last pipeline for the branch, which
# can be a pull request's head or a failed run, so commits after it are not all the new ones.
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
event=${CI_PIPELINE_EVENT:-}
default=${CI_REPO_DEFAULT_BRANCH:-main}
base=
if [[ -n "$event" ]]; then
  source=$(git remote get-url origin)
  commit=${CI_COMMIT_SHA:?Woodpecker did not set the commit}
  if [[ "$event" == pull_request ]]; then
    base=${CI_COMMIT_TARGET_BRANCH:-}
  elif [[ "$event" == push && "${CI_COMMIT_BRANCH:-$default}" != "$default" ]]; then
    base=$default
  fi
else
  source=$PWD
  commit=$(git rev-parse HEAD)
fi

# Gitleaks prints a malformed ignore entry in full, and it could be a pasted secret.
if bad=$(grep -nvE '^(#.*|[0-9a-f]{40}:[^:]+:[a-z0-9-]+:[0-9]+)?$' .gitleaksignore | cut -d: -f1) && [[ -n "$bad" ]]; then
  echo "ERROR: .gitleaksignore has an entry that is not a full fingerprint, on line" $bad >&2
  exit 1
fi

# Fetch complete history into a scratch repository. Woodpecker's checkout has one commit and no
# file contents for the rest, and deepening it would change what later steps compare.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git init -q --bare "$work/repo"
refs=("+$commit:refs/heads/scan")
[[ -z "$base" ]] || refs+=("+refs/heads/$base:refs/heads/base")
git -C "$work/repo" fetch -q --no-tags "$source" "${refs[@]}"
# Fetching from a shallow clone can succeed without creating the ref.
if ! git -C "$work/repo" rev-parse -q --verify "refs/heads/scan^{commit}" >/dev/null ||
    [[ "$(git -C "$work/repo" rev-parse --is-shallow-repository)" != false ]]; then
  echo "ERROR: the history is incomplete, so the scan could miss commits" >&2
  exit 1
fi

range=refs/heads/scan
[[ -z "$base" ]] || range=refs/heads/base..refs/heads/scan
count=$(git -C "$work/repo" rev-list --count "$range")
if [[ "$count" == 0 ]]; then
  echo "No commits beyond $base; scanning all history instead."
  base=
  range=refs/heads/scan
  count=$(git -C "$work/repo" rev-list --count "$range")
fi
echo "Scanning $count commit(s) up to $commit${base:+ that are not on $base}"

# --text reads files that .gitattributes or a NUL byte marks as binary. --no-renames reads a renamed
# file in full, in case its old name was one Gitleaks skips. remerge shows what a merge commit adds by
# itself, which git log leaves out.
log_opts="--text --no-renames --diff-merges=remerge $range"

# Two things Gitleaks would skip without an error: remerge shows nothing for a merge of three or more
# branches, and the diff parser drops a file whose name ends in a backslash (quoted by Git as \\").
octopus=$(git -C "$work/repo" rev-list --min-parents=3 "$range")
if [[ -n "$octopus" ]]; then
  echo "ERROR: cannot scan a merge of more than two branches; merge them one at a time" >&2
  exit 1
fi
# shellcheck disable=SC2086 # log_opts is a list of options
git -C "$work/repo" log --format= --name-only $log_opts > "$work/names"
if grep -q '\\\\"$' "$work/names"; then
  echo "ERROR: cannot scan a file whose name ends in a backslash; rename it in the commit that adds it" >&2
  exit 1
fi

# Print only where a finding is. Even redacted, Gitleaks' own report repeats the rest of the line.
printf '%s' '{{range .}}FOUND {{.RuleID}} in {{.File}} line {{.StartLine}}
  fingerprint {{.Fingerprint}}
{{end}}' > "$work/report.tmpl"

# An inline gitleaks:allow comment has no effect,
# so every exception is in the two reviewed files. Personal Git settings must not change the diff.
status=0
GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
  gitleaks git --config .gitleaks.toml --gitleaks-ignore-path .gitleaksignore \
  --ignore-gitleaks-allow --redact --no-banner --no-color \
  --report-format template --report-template "$work/report.tmpl" --report-path - \
  --log-opts "$log_opts" "$work/repo" 2> "$work/log" || status=$?
cat "$work/log" >&2
# Gitleaks 8.30.1 exits 0 when its git log fails, after logging the error and "no leaks found".
if [[ "$status" == 0 ]] && { grep -q ' ERR ' "$work/log" || ! grep -q ' commits scanned' "$work/log"; }; then
  status=1
fi
if [[ "$status" != 0 ]]; then
  echo "ERROR: Gitleaks found a possible secret or could not finish. See SECURITY.md, 'Leaked secrets'." >&2
  exit "$status"
fi
