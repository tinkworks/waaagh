# Forward fix: merging to main never stops

The owner's operating policy (2026-12-11), for every orchestrator: local sessions, cloud routines
and Hive workers. This file is its one statement; every other file links here instead of
restating it.

> PR CI must be green to merge. If main goes red, one worklane iterates on fixing it while the rest
> keep merging. Never stop or halt merging to main for any reason. Release cuts are made only on
> verified green main.

## The merge gate

A PR merges when its own required checks are green on its head and its review says ship
(`review-ledger.sh`; the App's `orchestrate/review` while traveling), and nothing else in
`pr-ready.sh`/`pr-merge.sh` blocks it (threads, conflicts, holds on that PR, a moved head). That
is the whole gate. The state of the default branch is not part of it:

- A red or unknown main holds no merge. `main-health.sh` still writes `MAIN_RED`, and every merge
  path still reports main's state (`main=<state>` in `travel-cycle.sh`, a `main ...` line from
  `merge-pass.sh`, `main: ...` from `merge-queue.sh`), as information for the fix lane and the
  report. `pr-merge.sh --main-fix` is accepted and does nothing; exit 4 is no longer used.
- A PR whose own checks are red never merges, main green or red. Fixing main does not lower that bar.
- Post-merge workflows (push to main) are never required checks on a PR.
- On a repository mek judges (`<state dir>/ci-judge`, `mek-check.sh`), a PR's own checks are `mek`, plus
  any other check GitHub requires. Main is red when mek's check on its newest commit is; mek posts none
  for a push to main, so without one main is judged by its workflow runs, as elsewhere.

## Exactly one worklane owns a red main

- The `main-red` issue is the claim. Whoever sees red first files it (`travel-cycle.sh` does this
  in traveling mode, with `cloud-triage`), or comments on the open one. A second red cause joins
  that same issue as a comment; it never gets a second issue or a second lane.
- One lane takes the issue (`lane-claim.sh add`, or the cloud worker its label starts), and
  iterates: diagnose, push a fix PR, verify, repeat until main is green. The dispatch queue already
  skips an issue that a lane or an open PR holds, so a tick never starts a second lane on it.
- Every other lane keeps working and every READY PR keeps merging. A red main is work, not an
  interrupt.
- The fix PR merges through the same gate as any PR: its own checks green and a ship review.
- A known flake re-runs once (`main-health.sh --auto-rerun`, `triage-tick.sh rerun`); a second
  failure is a real red and goes to the fix lane.

## The line that names what a fix is for

A pull request that fixes or reverts merged work names that work's pull request (#850), so that how
often a change needed a fix afterwards can be counted, not guessed from titles:

```text
Fixes-PR: OWNER/REPO#N
Reverts: OWNER/REPO#N
```

It is alone on its line, with the repository always written out; several pull requests are several
lines. The exact form is in `scripts/_fix_line.sh`, beside the `Decision:` line's (`owner-decisions.md`);
`fix-line.sh format` prints it and `fix-line.sh parse` reads it. A revert made with GitHub's button
says `Reverts OWNER/REPO#N` in its body, which counts as it is. Who writes it:

- **A review's follow-up issue** names the reviewed pull request: `review-followup.sh file` writes the
  line, and the shepherd does for a pull request that merged with findings open.
- **The red-main report**, the comment that says which change broke main, names that change's pull
  request. No line when the cause is not one pull request, or is not known.
- **The lane that fixes it** copies the line from the issue into its pull request's body, or writes it
  when the issue has none. Only a line by a trusted author counts there, as for a decision.
- **A repair** adds it to a pull request that lacks it. Fixing a pull request that is still open needs no line.

Never name a private repository's pull request in a public one.

## Verify the fix on its branch, one job at a time

Every post-merge job also has its own `workflow_dispatch` workflow that runs only that job, so the
fix lane can run exactly the job that is red on its branch without the rest of the suite:

    gh workflow run <workflow file> --ref <fix branch>
    gh run list --workflow <workflow file> --branch <fix branch> --limit 1

Local lanes and Hive workers use the same command. A cloud routine has no Actions write (GitHub
answers 403), so it asks the App broker instead: `app-broker.sh dispatch --repo <repo> --workflow
<workflow file> --ref <fix branch>`, then `app-broker.sh result` with the same workflow and ref.
The broker starts only the workflows its installed `app-broker.yml` lists, and only when the
workflow (and any workflow or action it calls) is unchanged on the fix branch and uses no secret (traveling-mode.md,
"Dispatch allowlist"). A fix that edits the workflow itself cannot be run this way: it is
verified after it merges, on main. A fix is done when that job is
green on the branch and, after the merge, on main.

## CI tiering

Measure over at least 30 days of PR runs before moving a job.

| Job | Where it runs |
|---|---|
| Fails on PRs at a useful rate, or is cheap | PR CI, a required check |
| Always green on PRs over the window | post-merge (push to main), plus its manual workflow |
| Takes more than 5 minutes and fails on fewer than 5 % of PR runs | shard it into more Linux jobs when it can be sharded; otherwise post-merge, plus its manual workflow |

PR CI stays required. Post-merge workflows are not required checks: they are what makes main
"verified green", and what the fix lane watches.

## Releases

A release never freezes merging. Cut it from a SHA whose full post-merge suite is verified green:

1. Find the newest such SHA. `main-health.sh --repo OWNER/REPO` printing `green <sha> ...` with no
   `mixed-heads` names one: every post-merge workflow's newest completed run is green at `<sha>`.
   With `mixed-heads`, or while main is red, take the newest main SHA at which every post-merge
   workflow has a completed green run (`gh run list --branch <default> --event push --commit <sha>`
   per candidate, newest first).
2. Tag and release from that SHA (`git tag <version> <sha>`, or the release workflow dispatched
   with that ref), never from whatever main is at the moment.
3. Merging goes on the whole time. `freeze.sh start` is refused (exit 4); `freeze.sh end` and
   `status` still lift and show a freeze an older copy started.

If no recent SHA is verified green, the release waits for the fix lane; merging still does not.
