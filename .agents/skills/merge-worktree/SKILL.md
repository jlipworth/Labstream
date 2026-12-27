---
name: merge-worktree
description: Merge, document, publish-status, and clean up a completed Labstream linked worktree. Use when the user asks to merge, land, integrate, or close out a Labstream issue branch/worktree. Covers landing through a pull request (or a local fast-forward), validation, documentation and plan lifecycle alignment, GitHub issue comments and conditional closure, simulator teardown, worktree-specific macOS host-app removal, worktree removal, and branch deletion.
---

# Merge and close out a Labstream worktree

Treat closeout as one transaction: integrate the code, align the durable docs, report accurate GitHub status, and remove the lane's resources. Do not call it complete when only the Git merge succeeded.

The main worktree is `/path/to/labstream`. Linked lanes normally live under `/path/to/labstream-worktrees/<lane>` or `/path/to/codex-worktrees/<id>/labstream`, with branches normally named `codex/issue-<number>-<topic>`.

## Safety and authority

- Read `CLAUDE.md` first; it remains canonical if this skill drifts.
- Invocation authorizes updating the branch locally and the normal closeout writes described here. It does **not** authorize a push, force-push, PR merge, deletion of unrelated branches/worktrees, or cleanup of unrelated dirt.
- Never discard changes to make a worktree removable. Stop and report uncommitted or untracked files.
- Preserve unrelated dirt in main, especially `Labstream.xcodeproj/project.pbxproj`. If it prevents a safe integration, stop instead of stashing or committing it.
- Never infer completion from a green build alone. Physical Vision Pro, two-participant SharePlay, live-backend, App Store, or other external acceptance gates remain real gates.
- GitHub is public. Scrub private hostnames, IPs, usernames, media names, local paths, tokens, and device identifiers from comments and archived docs.

## 1. Establish the closeout contract

From main, capture current truth before changing anything:

```sh
git status --short --branch
git worktree list --porcelain
git -C "$WORKTREE" status --short --branch
git -C "$WORKTREE" log --oneline --decorate --max-count=20
git -C "$WORKTREE" diff --stat main...HEAD
```

Identify the exact source worktree, source branch/commit, issue number(s), and intended acceptance gates. Derive issue candidates from the branch, changed plans, and commit messages, but do not guess when they disagree. A detached lane needs an explicit source commit before integration.

Read the complete issue body **and comments** before deciding its state:

```sh
gh issue view "$ISSUE" --comments \
  --json number,title,state,body,comments,labels,url
```

Comments may establish `implemented / pending validation` even when the issue body is stale. Record whether the outcome is:

1. complete and eligible to close;
2. merged but still awaiting an acceptance gate;
3. partially implemented with a named successor; or
4. not merge-ready.

## Validation receipt and resume checkpoint

Keep the closeout evidence in `build/workflow/state.json` with `scripts/workflow-state.py`.
For each applicable validation gate, record its actual status and existing evidence path.
Use `blocked` or `not-run` for missing checks; do not write `passed` based on a build alone.
Record a docs receipt naming the canonical doc updated, or `not-needed` with the reason.
Inspect the artifact: the receipt is an index, not independent proof of execution.

```sh
python3 scripts/workflow-state.py receipt validation --name mac-smoke --status passed --evidence build/mac-smoke/run.json
python3 scripts/workflow-state.py receipt docs --name navigation-guide --status passed --evidence docs/MACOS.md
python3 scripts/workflow-state.py show
```

Before compaction, handoff, or a long external wait, record a compact checkpoint: goal,
source/base and current HEAD, PR/issues, completed checks, open review findings,
already-authorized actions, remaining human/live gates, and one concrete next action.
Use the [review ledger](../review-ledger/SKILL.md) when there are multiple review rounds.
Do not infer authorization from a checkpoint or close an issue from a receipt alone.
`show` flags source-state changes; rerun only the gates those changes invalidate.
Preserve needed receipts and artifacts in the destination worktree before deleting the source.
The final report should state docs and validation status even when a gate remains open.

## 2. Align documentation before the final merge

Inspect changed docs and any plans or research linked from the issue. Follow the
[documentation lifecycle](../../../docs/CONTRIBUTING.md#documentation-information-architecture).
A merge alone does not close an acceptance gate. Keep open work visible in the plan or an
explicitly linked successor and reflect its status in the issue.

Before retiring material to Git history, promote durable findings into current docs. Preserve
the historical record. Update the affected lane READMEs, live links and navigation. Search the
whole tracked tree for old paths, including unpublished plans, research, evidence and archive
links. For any docs edit run the [core checks](../../../docs/DEVELOPMENT.md#core-validation-commands)
in order, including strict MkDocs, rendered links, Mermaid and `scripts/ci-hygiene.sh`.

## 3. Update, revalidate, and integrate

Land through a pull request. Use the [local fast-forward](#local-fast-forward) only when the user
asks for it.

In the source worktree:

1. require a clean status;
2. `git fetch origin main`, then update the source branch from `origin/main`. Rebase an unpublished
   branch; merge into a published one, because a rebase would need a force-push;
3. resolve conflicts by preserving both current-main behavior and the lane's intended change;
4. rerun the issue-relevant tests and all gates affected by conflict resolution;
5. if main advances and the PR conflicts or a check depends on the new code, update and validate again.

For app-code changes, follow `CLAUDE.md`'s clean build and worktree-owned simulator smoke requirements. Use only the lane's `.simid*`, never `booted`, hold the single simulator lease, and shut the leased simulator down immediately after verification. Do not substitute simulator evidence for a physical-device acceptance gate.

### Pull request

Pushing, opening the PR and merging each need the user's authorization.

1. Push the validated commit and open the PR, listing unresolved gates.
2. Inspect CI to completion and fix failures the branch caused.
3. For a PR from anyone else, run `scripts/check-sensitive-paths.py --pr "$PR"` first, report every match and review those files line by line.
4. Merge only with the user's approval: `gh pr merge "$PR" --squash --match-head-commit "$SOURCE_TIP"`.

GitHub squash-merges, so `$SOURCE_TIP` is never an ancestor of `main` or `origin/main`. Prove integration with:

```sh
gh pr view "$PR" --json state,mergeCommit,headRefOid   # state must be MERGED and headRefOid must equal $SOURCE_TIP
git fetch origin main
git -C "$WORKTREE" diff --quiet origin/main HEAD   # lane tree matches origin/main
```

The tree check is exact only while `origin/main` has not advanced past the squash commit; otherwise rely on the PR's `MERGED` state and `mergeCommit`. Then bring local `main` up with `git merge --ff-only origin/main`; if that fails because local main has diverged, stop and report rather than resetting it.

### Local fast-forward

Rebase the source branch onto current **local** `main`, do not reset it to `origin/main`, and validate as above. Integrate without manufacturing an unnecessary merge commit:

```sh
cd /path/to/labstream
git merge --ff-only "$SOURCE_BRANCH"
git merge-base --is-ancestor "$SOURCE_TIP" main
```

If fast-forward fails, return to the lane, rebase onto the now-current local main, rerun affected gates, and retry. Do not silently switch to `git merge --no-ff` or squash away intentional commits. Pushing remains a separate user-authorized action.

After either route, inspect `git status`, the first-parent log, and the full integrated diff. Run any cheap final gates from main that can detect worktree-specific assumptions.

## 4. Comment on the GitHub issue and close only when true

Every targeted issue receives a concise factual comment after integration. Include:

- what landed: the PR and its merge commit, or the local main commit range/tip;
- validation actually run and its result;
- documentation promoted, retained active, or archived;
- every remaining acceptance gate or follow-up;
- publication truth: `pushed/reachable on origin/main` or `merged locally, not yet pushed`.

Compose the comment in a temporary Markdown file and use `gh issue comment "$ISSUE" --body-file <file>` to avoid shell-quoting damage.

Close with reason `completed` only when all acceptance criteria are satisfied, no required physical/live validation remains, and the implementing commit is reachable from `origin/main` (unless the user explicitly directs a different publication boundary):

```sh
git fetch origin main
git merge-base --is-ancestor "$MERGE_COMMIT" origin/main   # the PR's mergeCommit, or $SOURCE_TIP after a local fast-forward
gh issue close "$ISSUE" --reason completed
```

Otherwise leave it open and say exactly why. A successful local merge is not by itself a reason to close a public issue. If several issues are referenced, assess and comment on each independently.

## 5. Tear down simulators, worktree, and branch

Only after the merge is verified and the GitHub comment succeeds:

```sh
cd /path/to/labstream

# Remove every native Mac app implementation staged from the closing worktree.
"$WORKTREE/scripts/deploy-macos-to-host.sh" --delete-all-staged

# Remove its simulator implementations.
scripts/worktree-sim.sh closeout "$WORKTREE"
git worktree remove "$WORKTREE"
git branch -D "$SOURCE_BRANCH"   # after a squash merge; use -d after a local fast-forward
scripts/worktree-sim.sh prune
xcrun simctl list devices | rg 'vpwt|iphonewt|iphone69wt|duowt|ipadwt|tvwt|<branch-fragment>' || true
```

Before removal, recheck the lane is clean. The Mac cleanup command is mandatory even when the lane was not primarily a macOS lane: app-code validation may have staged one or more `Labstream Dev — <identity>` builds under that worktree's `build/macos-host/`. It terminates and deletes every Mac app staged by the closing worktree, including any worktree-local production-identity staging, plus its worktree-local Mac build product. Verify that no `Labstream.app` remains below `$WORKTREE/build/macos-host/` and no process is executing from that path.

This cleanup must not delete the canonical `/Applications/Labstream.app`, a Mac app staged from another active worktree, sandbox containers, or Keychain credentials. If `~/Library/Containers/org.labstream.Labstream.dev.*` contains an identity associated with the closing lane, classify it against all active worktrees before removal; delete only a confirmed stale development container, and never reset the production container during ordinary closeout.

`closeout` must remove all of that linked worktree's visionOS/iPhone/iPhone 6.9-inch/iPhone Duo/iPad/tvOS simulators and `.simid*` ownership files without deleting main's golden visionOS simulator. For a squash-merged PR, `git branch -d` always refuses; use `-D` once the PR's `MERGED` state (or the tree match above) is confirmed. After a local fast-forward prefer `-d`; use `-D` only after proving the exact source tip is an ancestor of main and only when Git's worktree/rebase bookkeeping makes `-d` reject an already-integrated branch.

If the worktree was already removed, run `scripts/worktree-sim.sh prune` and verify no owned simulator remains. Also inspect the removed path's former `build/macos-host` identities and the live process list; if the path is gone, its staged apps are gone, but any matching stale development container still needs the active-worktree classification above.

## 6. Final report

Report each closeout dimension separately:

- **Merged:** source branch/tip, PR and merge commit, and resulting local main tip.
- **Validated:** exact automated, simulator, physical-device, and live-backend gates; never blur them together.
- **Docs:** canonical docs updated and plans/research archived or deliberately retained active.
- **GitHub:** issue comment URL/status, closed or left open with the remaining gate.
- **Cleanup:** worktree-specific Mac apps/processes removed, simulator UDIDs/names removed, worktree removed, branch deleted, and the canonical Mac app plus golden simulator preserved.
- **Publication:** whether main was pushed; if not, say `local main only`.

If any dimension is incomplete, call the closeout partial and give the exact next action.
