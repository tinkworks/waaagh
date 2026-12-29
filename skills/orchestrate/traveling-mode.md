# Traveling mode — the campaign runs in the cloud while the owner's host is off

The owner travels with the host closed or offline. The triage tick, review, dispatch and merge
loop keep running, driven by one cloud orchestrator routine that runs on GitHub events and hourly. Device lanes and everything
else that needs the host pause until it returns. This file is the contract. The routine prompts
are in `templates/routines/`, and `routines.md` covers how to create, refine and tear down the
routines.

## A cloud session cannot start cloud sessions; labels can

A cloud session has no way to create or fire a routine. `/schedule` is documented as unavailable
inside one, and `RemoteTrigger` is a main-session tool: local subagents lack it too
(`roles/cloud-dispatch.md`). So the orchestrator never dispatches. It labels, and each label
starts a worker through that worker routine's own **GitHub event trigger** (#264). No secret is
involved.

- Each worker routine has an `issues` or `pull_request` event trigger on label events.
- Pull-request triggers can be filtered on labels. Issue triggers have no documented filter.
- So every worker's first step is a self-check:
  `Exit at once unless this event added the label <label>`. A run started by any other event
  ends there with no changes.

Caps to plan around:

- The minimum cron interval is 1 hour.
- At most 100 scheduled runs per hour per account.
- At most 30 fires per hour per routine. The owner accepted this cap (#264). An event beyond it is
  dropped, not kept: the label stays on, and the stale rule (step 3) frees it 3 hours later.
- Runs stop when the account's usage is spent.

## Sessions

| Routine | Trigger | Model | Does |
|---|---|---|---|
| orchestrator | GitHub events (below), and hourly cron | Haiku | the cycle below; never writes code and makes no judgment calls: it runs `travel-cycle.sh` and stops |
| worker-implement | issue labelled `cloud-dispatch` | Opus | claims the issue (`travel-claim.sh`, "One start per label"), then follows the repository's `.claude/briefs/implement.md`; has the App broker run a post-merge workflow it touches on its branch (`app-broker.sh dispatch`, #659) |
| worker-repair | PR labelled `cloud-repair` | Opus | claims the PR, then `.claude/briefs/repair.md`; takes its mark off when it ends |
| worker-review | PR labelled `cloud-review` | Sonnet, and never the model that wrote the PR | claims the PR; reviews its head; records the verdict (below); takes its mark off |
| refill | a closed PR, and an hourly schedule that backs off | Haiku | keeps enough PRs in the works ([Refill](#refill)): one `travel-cycle.sh refill` and stops |
| worker-triage | issue labelled `cloud-triage` | Sonnet | on the `main-red` issue: reads the red default-branch runs it names; has the App broker re-run a flake once (`app-broker.sh rerun`), marks a clear small fix `cloud-ready`, or leaves it for the owner; comments the diagnosis. On the `route-request` issue: routes the listed batch (below, "Routing while traveling"). Claims the issue first and takes its mark off last |

### Events, not a short schedule

A routine's schedule cannot be shorter than an hour (the API answers `cron interval too short`),
so the orchestrator also has three GitHub event triggers (`routines.sh hook --role orchestrator`):

- `pull_request.labeled` with `cloud-tick`, which two things add:
  - **A review or a repair that ends** (`travel-claim.sh done`). A verdict is a commit status and a comment,
    and no routine trigger covers either. Until 2026-12-28 what follows a verdict waited for another event
    or the hourly run: by the journals and label events of 27 repositories, 2026-12-25 16:00 to 2026-12-28 09:00 UTC, the median was 18
    minutes from the end of a review to the merge request, and 39 from a fix-first to its repair, while
    98% of the CI ticks had their pass within a minute.
  - **CI that finishes.** A routine has no trigger for that, so each
    repository carries `.github/workflows/ci-tick.yml` (`routines.sh ci-tick`): when a run of one of
    its pull-request workflows completes and none of the others is still running on that head, it removes and re-adds `cloud-tick` on that PR (never on a fork's, nor for a run that waits for
    approval: anyone can open one, and each label starts a paid run). It leaves out a workflow that
    `labeled` or `unlabeled` starts, which would tick without end. A pass
    starts minutes after CI turns a PR READY or red.
- `pull_request.closed` when merged: main moved.
- `pull_request_review.submitted`: new threads.

No issue event starts it (#904): one on `cloud-ready` started a pass for every label the routing added.
`travel-sweep.yml` ticks one open pull request instead.

### The sweep

An event can be lost: by the label events of 27 repositories from 2026-12-25 16:00 to 2026-12-28 09:00 UTC about
one worker label in a hundred was not claimed within a minute, and one waited over 10 minutes until it was added
again by hand. Each repository carries `.github/workflows/travel-sweep.yml` (`routines.sh travel-sweep`):

- **A label nobody took.** A worker's label older than seven minutes, or a `cloud-tick` older than five, comes off
  and goes on again, a new event. If it is gone when the sweep takes it off, a worker has claimed it, and
  nothing is added. At most three times in a row, after at least 7, 10 and 30 minutes (a tick 5, 25 and 75); then the stale rule has it.
  The first wait is seven minutes because in some repositories a session often starts five or six minutes late (reseetz: 8 of 33
  worker labels came off after 300 to 400 seconds, by its label events read on 2026-12-28, tinkworks/reseetz#163), and a label added again then pays for a second session.
  Another 14 of those 33 came off later than 400 seconds, cause not known, so seven minutes may not cover every late start there.
  In a quiet repository the later waits take longer: nothing but the schedule starts a sweep there.
  A CI tick on top of one that no pass took counts as one of the three. The
  waits grow because sessions queue when many start at once: on 2026-12-28 pull requests in 26 repositories, opened within four minutes,
  brought about 20 starts in two minutes, and a label then waited up to 6.4 minutes for its claim. So don't open pull requests in every repository at once.
  An item with a second worker's label or mark is left alone.
- **A new `cloud-ready` issue** ticks one open pull request that carries no worker's label, once the triage of
  every `cloud-ready` issue has ended (10 minutes at most). Issues routed within about 20 seconds share a tick. With no pull request open, the hourly pass finds the issue.

A pass that adds a worker's label asks for a sweep at its end, also when it stops early (`repository_dispatch`); so does every finished CI
or App broker run, and a schedule of ten minutes. The schedule alone would not do: on 2026-12-25 to 2026-12-27 GitHub
started this repository's nightly workflow 6 to 9 hours late. It has no `pull_request` or push trigger: such a run is
a check on the pull request, which readiness would wait for, and the CI runs that a push starts already sweep.

Any pass may start at any time. One that finds another pass at work waits up to 90 seconds for it, since the
event that started it may be newer than what that pass read; then, or when the host holds the lease, it ends
`skipped=lease-held`, and the hourly run catches what it missed.

### One start per label

Every start is a paid session. A trigger's label filter matches all the labels the issue or PR carries
when any label is added, not only the one just added, and taking a label off starts nothing. So on
2026-12-24 one pass on one repository started some 14 orchestrator runs, two triage runs for one
request and ten workers in three minutes (#904). The order of the labels now keeps it to one start:

| Label that starts a worker | Added | The worker's mark, in no filter |
|---|---|---|
| `cloud-dispatch` | after `cloud-dispatched`, in its own call | `cloud-dispatched`, on from before the dispatch until the PR merges |
| `cloud-triage` | after the issue exists, in its own call | `cloud-triaging` |
| `cloud-repair` | after `cloud-tick` is taken off | `cloud-repairing` |
| `cloud-review` | after `cloud-tick` is taken off | `cloud-reviewing` |

- **Claim.** A worker's first act is `travel-claim.sh take`: it takes its label off, then puts its mark
  on. GitHub takes a label off once, and answers 404 to the second worker, which stops. From then on
  no label starts another worker there. `travel-claim.sh done` takes the mark off as its last act, and after a
  review or a repair then adds `cloud-tick`.
- **One writer per PR.** The session that opened a PR stays awake for its events and can push beside the
  repair. So a repair's claim also posts a `REPAIR-START` comment, a new one for each repair, and the
  briefs stop at it before a push: from the first repair on, only the latest repair writes to that branch.
- **A PR has one worker at a time.** No review starts while a repair's label or mark is on, and no
  repair during a review: with both labels on, each would start the other's worker again.
- **A tick is used up.** A pass takes `cloud-tick` off every PR it sees it on.
- **A worker that dies.** With its mark on, or with its label never taken: the stale rule frees the item
  after 3 hours without activity. Between the two steps of its claim: an issue still has
  `cloud-dispatched`, so the same rule finds it and nobody is dispatched meanwhile. For a PR the
  journal keeps a second worker away from that head for an hour; then it is looked at like any other.
- **Giving up.** Every start is paid for, so a worker that gets nowhere is not started for ever. After
  3 automatic starts a pass stops and lists the item under `for the owner:` ("gave up ..."): an issue
  with no merged PR since the first of them, a PR whose check still fails at the same head (its other
  repairs get 1), a PR whose review posted no status at that head. The issue's merged
  `work/<N>-auto` PR, a push or a posted status starts the count again. One count never restarts: a PR gets 6 automatic repairs in all
  (`--repair-total`), since a repair that pushes one failing head after another is always at a new head, and at most 3 of them for a
  review's fix-first alone (`--fix-first-total`). A label nobody took, which the
  stale rule removes, is no start: spent usage or a dropped event gives nothing up. The worker's label, added by hand, starts one more at any time.
- **A worker that answers.** One that finds nothing it can do opens no PR and says why in a comment on the
  issue. That issue is not dispatched again: the pass lists it under `for the owner:` ("answered dispatch
  ...", with the link) until a newer comment by an owner, a member or the App (a refill routine that is backing off sees
  one up to 4 hours later; `cloud-dispatch` by hand is immediate). A worker writes with the owner's login, so when a
  worker says nothing, an owner's one comment made before a pass finds the run ended (3 hours without activity, and
  the comment is activity) is taken for the answer; the line shows its link. A merged `work/<N>-auto` PR frees
  it too. "Blocked by #N" is no answer: the issue goes again once #N is closed. The `main-red` issue is never
  held up this way. By the journals and comments of `tinkworks` (2026-12-24 23:40 to 2026-12-25 15:30 UTC) this
  would have stopped 38 dispatches; of the 24 of them that had ended, 1 led to a merged PR.
- **Triage and the fix lane take turns.** No issue is dispatched while `cloud-triage` or
  `cloud-triaging` is on it. Left on a `main-red` or `schedule-red` issue by a dead run, they go after 3 hours.
- **What is left.** A label added by somebody else, or by a CI tick, in the minute between the start and
  the claim still starts a second session. It finds the label gone and stops.

What starts no run any more, and how long the work waits:

| Event | Before | Now |
|---|---|---|
| An issue gets `cloud-ready`: routed by triage, by hand, or the fix of a red main | a pass at once | a pass within a minute or so, by way of the sweep, if a pull request is open; else the next pass, at most an hour. With a [refill](#refill) routine: a closed PR or its hourly start, also at most an hour |
| Any label on a PR that still had `cloud-tick` | a pass, by accident | the next pass, at most an hour |
| A PR that becomes ready while its repair's mark is on | a review at once | the pass that the repair's end starts |
| A PR that turns red or gets threads while its review runs | a repair at once | the pass that the review's end starts |
| New red runs on main while triage works on the `main-red` issue | a second triage run beside the first | the first pass after it ends, at most an hour later |
| A ready issue beyond the workers in flight | dispatched at once, up to 10 | when a PR merges (that starts a pass), or 3 hours after a dispatch whose PR is still open. With a refill routine: when a PR closes, or at its first hourly start after those 3 hours |
| A routing run that dies | 6 hours | 6 hours; its issues 72 hours if it died between the two steps of its claim |

### Red scheduled workflows

`main-health.sh` reads push runs, so until 2026-12-29 nothing in a pass saw a nightly fail: on that day seven were red in
27 repositories (the newest scheduled run of each workflow, by `gh run list --event schedule`), two of them for six days, and none had
an issue. Owner decision of that day: a red one gets an issue that a cloud worker takes.

- **What is red.** `schedule-health.sh`: the newest scheduled run on the default branch failed. A workflow that runs more than once
  in 6 hours needs 3 failures in a row; a run over 35 days old counts for nothing.
- **One issue per workflow**, "Scheduled workflow is red: <name> (<file>)", found again by a hidden marker in its body (the file, and the name for when that file was renamed) or by the file in its title, labelled `schedule-red` and `cloud-triage`, at most 3 a pass.
  worker-triage reads the run and decides as for a red main: a re-run, `cloud-ready`, or the owner (it adds `needs-human`, so
  the issue is not asked for again).
- **No second start for the same failure.** While the issue is open, a new red run is a comment with `cloud-triage` again only
  after 7 days, and only when nobody has the issue. A triage run that died is asked for again at the next look, with a comment if the red run is a newer one, 3 starts at most for
  one red run or in 7 days; then the pass says so under `for the owner:`. A closed issue is followed by a new one only for a run that
  started after it was closed.
- **No hurry.** Unlike `main-red`, the fix has no priority over other issues, waits for the refill's target, and an answer holds it up.
- It closes nothing: a workflow that turned green by itself leaves its issue open.

### Refill

Merges stop when no new PRs come, however fast CI is (#666). Owner decision, 2026-12-14: the refill is a
cloud task of its own, not on the laptop and not in the orchestrator, woken by events, with a schedule
that backs off as the fallback. It is the routine `travel: refill`, which runs `travel-cycle.sh refill`:

- **How much.** It dispatches ready issues until open non-draft PRs, plus workers with no PR yet, reach
  **6**: a number in the store's `<owner>__<repo>/refill-target` file changes that. The limits below hold too.
  The `main-red` issue doesn't wait for the target: the PRs that fill it may fail until main is fixed.
- **More issues.** When the dispatchable ones are fewer than twice the empty slots, it asks for routing
  ("Routing while traveling"). It plans no new issues.
- **When.** At once when a PR closes, merged or not. Otherwise the hourly schedule compares the open issues,
  PRs, labels and limits with the last pass. Changed, or a worker slot has freed since because its dispatch is
  now 3 hours old ("Workers in flight"): it runs. The same: it runs 1 hour after that pass, then
  2, then every 4, and a start in between ends with no lease and no write. That start is still a short Haiku
  session: a routine can't change its own schedule.
- **With the orchestrator.** While refill's last pass is under 6 hours old, the orchestrator leaves dispatch and
  routing to it. Without a refill routine, or 6 hours after it dies, the orchestrator does both. They share
  the lease, and as one merge starts both, each waits up to 5 minutes for the other.
- **Ship verdicts.** Merging what a review ships stays with the orchestrator (step 4).
- **Not yet.** It works only while `MODE=traveling`, like every routine here. mek's events don't start it: a
  routine's triggers are GitHub's, and calling one from mek needs a token stored there.

### Workers in flight

At most **3** implement workers are in flight in one repository. The one setting is a number in the
store's `<owner>__<repo>/workers` file (`#` starts a comment; `0` dispatches nothing; `--workers`
overrides it for one run). `travel.sh` carries the file between the host and the store. In flight means
dispatched, claimed or running. `cloud-dispatched` outlives its worker, so an issue whose PR is open
stops counting 3 hours after its dispatch: PRs that wait for the owner don't use up these 3 (they do count to the 10 below). The
caps on repairs (4 a pass) and reviews (6 a pass), and the 10 live worker labels in all, are unchanged.
The `main-red` issue is dispatched before any other.

`travel-cycle.sh run --dry-run` ends with a `workers:` line: how many this pass and the next could start,
with the issues that the routing it would ask for could add.

Every routine:

- is created with `clear_mcp_connections: true`;
- has the target repository as a source;
- has tinkworks/waaagh as a source, and the orchestrator also has the state store;
- runs `$SCRIPTS` from a detached worktree of waaagh's `main`, made at the start of the run, never
  from the checkout: a run that a PR event starts in waaagh can find that PR's branch checked out.

No routine holds a GitHub App credential. A routine acts as the App only by asking the App broker
(below) to act.

Cloud sessions refuse GraphQL, so every call goes over REST. The scripts fall back on their own
(`orch_gh_api`). Merging needs a REST path too (`PUT /repos/{r}/pulls/{n}/merge` with `sha`; `pr-merge.sh` has
none yet, #266). From the cloud, the App broker makes that call.
Threads cannot be resolved from the cloud (`thread-resolution.md`). A PR blocked only on
unresolved threads waits for the host.

## State store contract

The store is a **new private git repository** used only for orchestration state, for example
`kaeawc/orchestrate-state` (#263). It is private because a public target repository must not
carry the decision queue and owner quotes. It uses plain git, with no database and no service.
Its root is a state root:

- set `ORCHESTRATE_STATE_DIR` to the checkout;
- there is **one folder per target repository**, `<owner>__<repo>/`, which is that repository's
  state directory, so `reviews.tsv`, `cloud-sessions.tsv`, `holds` and `decisions.md` live there
  unchanged;
- files of a repository-specific loop that predates these scripts may sit in a subdirectory of
  that folder.

Each repository's folder adds these files, so each target repository has its own lease:

| File | Format | Rule |
|---|---|---|
| `MODE` | `local` or `traveling` | The orchestrator acts only on `traveling`. Only the host's toggle writes it. |
| `LEASE` | `holder=<host\|none\|cloud-run:<id>\|cloud-refill:<id>> expires=<epoch> since=<iso>` | One writer. Details below. |
| `journal.tsv` | `iso<TAB>actor<TAB>action<TAB>detail` | Append-only. Every merge, label, verdict and lease change gets a row. |
| `hive-demand` | `<owner>/<repo><TAB>demand=<n><TAB>beat=<iso>` | Only where an orchestrator launches Hive workers: its demand on the account's slots, replaced each tick by `hive-pool.sh beat --store` and needing no lease (`hive-pool.md`). |

How the lease works:

- A run takes it when the holder is `none` or the lease has expired. It commits that change and
  pushes it, and the push must fast-forward.
- Every repository's runs push to the same branch, so a rejected push is usually another
  repository's. `travel-store.sh` then takes the new history and redoes its command from the start,
  a few times with a random wait between. If another run took this repository's lease meanwhile,
  that is `skipped=lease-held`. If the retries run out, or the push fails for another reason, the
  pass stops without acting (`skipped=store-unwritable`).
- A pass commits its journal rows locally and pushes them with the release. If another repository
  pushed meanwhile, those unpushed commits are rebased first; pushed history never changes.
- What only the owner can look at (threads and PRs by people who don't count, unclear replies) comes
  just before the summary line, under `for the owner:`, one line each with its link, those that hold a
  merge first, at most 20 and then `and <n> more`. The routine ends its report with that part.
- The summary line ends in `store=…` when a write was lost, such as `store=lease-not-released`.
- The lease is for 10 minutes. Before each step, and each item in one, a run renews a lease it last
  renewed 2 minutes ago or more, so at least 8 minutes are left for what comes next. A renewal also
  pushes the journal rows so far. The run releases the lease (`holder=none`) as its last push.
- A run that finds another holder has the lease stops there (`store=lease-lost`), and so does one that
  could not renew it until its last minute (`store=lease-not-renewed`).
- A run that dies leaves its lease to expire, so its repository stands still for 10 minutes at most,
  and the next pass takes it.
- Never force-push the store, and never delete its history.

GitHub stays the source of truth for every fact it can hold. The store caches those facts and
keeps only what GitHub cannot:

- dispatched: the `cloud-dispatch` or `cloud-dispatched` label;
- repair in flight: the `cloud-repair` or `cloud-repairing` label;
- review verdict: a commit status;
- held: a label or the holds file;
- the ledgers' history, pacing and owner decisions: the store only.

No credential is ever written to the store or to a prompt. A prompt carries issue and PR numbers
and paths, nothing else. The host's toggle refuses to push anything that looks like a token.

## Review verdicts at the exact head

The rule from `roles/review.md` and `review-ledger.sh` still applies: the latest verdict must be
`ship`, recorded at the head being merged.

- **The verdict.** worker-review has the App broker post the commit status `orchestrate/review`
  on the head SHA it read:
  - `success` means ship;
  - `failure` means fix-first or rethink;
  - the description is `<verdict> <head9>: <one line>`;
  - the findings go in one PR comment, whose last line is
    `<!-- waaagh:review <head SHA> <ship|fix-first|rethink> -->`.
- **What may hold a PR (owner, 2026-12-28).** The first review holds for p1 and p2 findings; every later one
  reads only what changed and holds for p1 only. The rest become issues with a `priority:p2` or
  `priority:p3` label, which triage routes, and the PR ships (`roles/review.md`). `app-broker.sh status` asks
  `review-limits.sh check` first and sends no failure that the round doesn't allow. The limit: it goes by
  the counts the reviewer writes, so a fault called p1 that isn't one still holds the PR. That is why three
  fix-first repairs is the most a PR gets (`--fix-first-total`); then the owner sees it.
- **The proof (#675).** Every cloud routine calls the broker with the same login, so being an allowed
  caller does not show that anyone reviewed. The broker posts the status only when that line is
  on the PR, in a comment by an allowed caller, with the whole SHA it is asked to post on; the
  newest such line decides, and its verdict must match the state. It refuses when the comments
  cannot be read. The limit: worker-implement has the same login, so it could still write a false
  line. The check stops a status without a review, or for another commit or verdict, not a session
  that forges a review; a separate reviewer account would.
- **Who posts it.** The status is posted as the dedicated GitHub App (#265), through the App
  broker. worker-review never posts it with its own identity. A status on the head whose creator
  is not the App counts as no verdict.
- **Why a status.** A status belongs to its SHA, so a push leaves the new head without a verdict
  and the PR holds. A PR approval from the session cannot carry the verdict. The author and the
  session's reviewer are usually the same GitHub user, and GitHub refuses an author's own approval.
  The App is a distinct identity, so its status can satisfy branch protection.
- **The ledger.** The orchestrator mirrors each status into `reviews.tsv`
  (`review-ledger.sh record --head`), so the other merge paths see the same verdict.
- **Update-branch merges.** A status is never carried forward to a new head, not even one whose only
  later commits are GitHub update-branch merges: no review names that SHA, so the broker refuses
  (#675). The new head has no verdict, and step 5 asks for its review.
- **Required status, while traveling.** The "waaagh travel guard" ruleset makes `orchestrate/review`
  a required status on the default branch, with the App (by App ID) as its only accepted source, so
  GitHub enforces the rule even against a bug in the orchestrator (#268). It is on only for a trip
  (`travel-guard.sh on` in the toggle's enter, `off` in its exit): at home, local merges do not post
  the status.

A PR merges only when all of these hold:

- `pr-ready.sh` says READY, with the campaign's advisory-check list; the pass judges the owner's
  PRs, Dependabot's and the App's own, such as the version bump after a release (`--author <owner>
  --author app/dependabot --author app/<the App>`), by the same rule, with no shortcut for any;
- `orchestrate/review` is `success` at the head, and newer than any thread
  answer the PR's readiness counts (step 6);
- the latest ledger verdict is `ship`, and no repair is in flight;
- the PR is not held;
- the pass is still under the merge cap.

Main's state is not part of the rule: a red or unknown main never holds a merge
(`forward-fix.md`); the `main-red` issue is the one fix lane's claim.

The merge goes in by the head SHA, through REST.

**Who merges.** The dedicated GitHub App merges (#265), never the session's own identity.
Pushes made with Actions' `GITHUB_TOKEN` start no workflows, so a merge made with that token would
skip the default branch's post-merge CI. A merge made with an App installation token does start them.
Check this on one PR before the first trip.

## The App identity and its key

The owner creates the GitHub App, installs it on the target repositories, and holds its private
key. Automation never creates the App, never creates, reads, rotates or stores the
key, and never asks for it. A cloud session never sees the key or an installation token.

**How a cloud session acts as the App: the App broker** (owner decision, 2026-11-20, #268). The App
is `tinkworks-bot` (App ID 6221913, owned by the tinkworks organization and installed on all its
repositories, since 2026-12-14) on a tinkworks repository, and `waaagh-bot` (the owner's private
App) on any other target repository; the store does not need it. The scripts know it by its login
(`tinkworks-bot[bot]` or `waaagh-bot[bot]`, chosen by the repository's owner in `_lib.sh`'s
`orch_app_login_into`; `ORCHESTRATE_APP_LOGIN` overrides it).

- **Where.** One `app-broker.yml` workflow in each target repository, printed by
  `app-broker.sh workflow` from `skills/orchestrate/templates/app-broker.yml`. Its one step is the
  `tinkworks/waaagh/actions/app-broker` composite action, pinned to a waaagh commit, which holds all
  the checks below. waaagh's own copy runs the action from its checkout. There is no central
  broker. The pin reads `@<sha> # vX.Y.Z`, the newest waaagh release tag. The Release tag
  workflow cuts the next tag when the action changes on main (`dev/release-tag.sh`, #359), and each
  repository's Dependabot (github-actions) opens the PR that bumps its pin. It starts on a
  `repository_dispatch` event of type `app-broker`, which needs only Contents write: a cloud
  session's Claude GitHub App has that, but only Actions read, so GitHub refuses its
  `workflow_dispatch` (#268). `workflow_dispatch` stays for a manual run.
- **The key.** The `GH_APP_ID` and `GH_APP_PRIVATE_KEY` Actions secrets: on tinkworks, organization
  secrets visible to all its repositories (no repository keeps its own copy); elsewhere, the
  owner's repository secrets. No other copy exists, until the move below.
- **The key's environment (#673).** The key belongs only in each repository's `app-broker`
  environment, whose deployment branch policy allows only the default branch, so a workflow on
  another branch cannot read it. The broker job runs in that environment:
  - GitHub compares the policy with the run's ref. A `repository_dispatch` run has the default
    branch, so it passes. A manual `workflow_dispatch` passes on the default branch, and on any
    other ref the job is refused before it starts.
  - An environment secret wins over a repository secret of the same name, and that over an
    organization secret. Until the environment holds the two names, the job reads the others as
    before, so the workflow can be installed first and the key moved later.
  - GitHub creates an environment that a job names and that does not exist, with no protection and
    no secret. The broker still works then, but the environment protects nothing: the owner creates it
    with its policy first (`app-broker.sh doctor` prints the commands).
  - A job in an environment leaves a deployment record per run by default. The job sets
    `deployment: false`, which leaves the record out and keeps the environment's secrets and
    its branch policy. It does not work with a custom deployment protection rule (a GitHub App's):
    the job fails, so give this environment none. A required reviewer would hold every request.
    `doctor` reports both.
  - The move, in order: the environment with its policy in each repository; the new `app-broker.yml`
    there (a Dependabot bump moves only the pin, so regenerate the file by PR and keep its
    `dispatch-workflows` list); the owner's `app-broker-key.sh --pem FILE --apply R...`; every other
    workflow that reads the two names moved to a protected environment; then the owner deletes the
    organization's or repository's copies. Only that last step takes the key from other branches.
  - `app-broker.sh doctor --repo R` says how far a repository is, read-only (`move:` lines).
    What its login may not read is `unknown`.
  - `app-broker-key.sh` is the owner's, in a terminal. An agent never runs it, and never handles
    the key. The `.pem` must be a plain file that only the owner can open (`chmod 600`: a browser saves
    it readable; a symbolic link is refused) and hold one valid RSA key and nothing else. `set` means
    that `gh` exited 0 for both names; anything else is `failed`, with what was written and how to
    finish. It cannot tell another App's key from this one's, and the environment's copy wins at once,
    so have the broker do one op (a `status`) after the write, before any other copy is deleted.
- **The token.** One step mints an installation token with `actions/create-github-app-token`,
  scoped to that repository and to the permissions the write needs (`statuses`; `contents` and
  `pull-requests` for `merge`, plus `workflows` only when the PR changes a file in
  `.github/workflows`; or `actions` for `rerun` and `dispatch`). It lives only inside that job. It is never printed, passed as an output,
  written to the store, or returned to the caller. Reads use the run's read-only `GITHUB_TOKEN`.
- **Inputs.** `op` (`status`, `merge`, `rerun` or `dispatch`); `pr` and `sha`, plus `state` and `description`
  for `status` and `method` for `merge`; `run` and `full` (`true` re-runs every job, not only the
  failed ones) for `rerun`; `workflow` (a file name in `.github/workflows`) and `ref` for
  `dispatch`; in the event's `client_payload`. They reach the shell only
  through `env:`, and the workflow validates each one, since GitHub does not validate a payload.
- **Checks before acting:**
  - the caller is in the repository variable `APP_BROKER_ACTORS` (unset: the owner of a personal
    repository; on an organization's repository, nobody, since an organization is never the actor, #810);
  - the PR is open, not from a fork, and its head is still `sha`;
  - for `status`, a review of `sha` with the same verdict is on the PR ("The proof" above, #675);
  - for `merge`, the newest `orchestrate/review` at `sha` is `success` and was posted by the App;
  - for `rerun` (#648), the run is completed, concluded `failure`, `cancelled` or `timed_out`, is
    on its first attempt (a run is re-run once: a second failure is a real red), and is not from a
    fork;
  - for `dispatch` (#659, #673), see "Dispatch allowlist" below: `workflow` is a file the installed
    broker names, `ref` is `main` or a `work/*` branch of this repository, `workflow` is not the
    broker itself, the file at `ref` declares `workflow_dispatch`, and that file is unchanged on `ref`.
- **Dispatch allowlist (#673).** Owner decision 2026-12-20: `dispatch` starts only named workflows.
  The `dispatch-workflows` input of the action is a comma-separated list of exact file names in
  `.github/workflows`, set in the installed `app-broker.yml`, which runs from the default branch
  (a run on any other ref is refused), so the list is never read from the branch or the request.
  An empty or missing list starts nothing. An entry is a file name only: no glob, path, display name
  or numeric id, and a bad entry makes the whole list unusable. A request may name the workflow by
  file name, numeric id or display name; an id or a name is resolved to its file through the API
  and then compared with the list exactly, case included; a path or `..` is refused. A refusal
  exits non-zero and names the workflow and the list, never a secret. List no publishing, release
  or prerelease workflow and none that uses a secret.
  Owner decision 2026-12-20 (never, for now): the broker refuses when the workflow's file on the
  branch differs from the default branch's, for every listed workflow, so a branch cannot change a
  named workflow and leak a key. The comparison is of Git object ids at the commit the branch
  points to when the check runs, and it fails closed: a file or branch that cannot be read, a
  file missing on either side, or a call that cannot be resolved is a refusal. It covers the file
  and every reusable workflow (`uses: ./.github/workflows/x.yml`) and local action (`uses: ./dir`,
  the whole directory) it calls from this repository, to a depth of 5; a call to this repository by
  name is refused. The files are parsed as YAML with `yq` (v4, preinstalled on GitHub's Ubuntu
  runners; without it every dispatch is refused), and every `uses` key in them is read whatever
  its spelling. A `uses` whose value is not plainly `./path`, `docker://...` or
  `owner/repo[/path]@ref` is refused, not skipped. The condition to relax the changed-copy rule
  later is that the App's key lives only in the `app-broker` environment (#673), so a workflow run
  on a branch cannot read it (`doctor` prints no `move:` line then).
  **List only workflows with no secret and no write permission.** An unchanged workflow still
  runs the branch's own scripts and files (a `run: ./script.sh`, a Makefile, a test), so a branch can
  make a listed workflow run any code it likes with that workflow's token and every secret its
  steps get. The broker therefore also refuses a workflow (and any reusable workflow or action it
  calls) that has a `secrets` key (`secrets: inherit` or a map), reads the `secrets` context in an
  expression or an `if`, has any write permission (`write-all`, or a `write` value, `id-token`
  included), or leaves a job without declared permissions (set `permissions:` at the top or on
  each job). That enforces the issue's "refuse a workflow that references secrets" for the scanned
  files. It cannot see a secret that the branch's scripts read some other way, or a token that
  the repository's settings make writable, which is why the list stays short and by hand.
  Other limits: the scripts and files a workflow runs from the checkout are not compared, and the
  branch can move between the check and the call.
  The call names the branch as `refs/heads/<branch>`, never the bare name, which could also be a
  tag of the same name. Before the call the head is read again and must still be the commit that
  was compared; after it, the started run's `head_sha` must be that commit, or the run is
  cancelled and the step fails (a run that does not appear in a minute also fails the step, since
  nothing then says what it runs; the run is the newest one with an id above those before the
  call, so a run somebody else starts on the same workflow and ref in that minute can be taken for
  it). The concurrency group of the broker workflow is the workflow text of the request and the
  ref, with `cancel-in-progress: false`: GitHub keeps one pending run per group and a newer one
  replaces it, so two dispatches of the same workflow on one branch in quick succession can lose
  the first, while dispatches of different workflows do not affect each other. It is not a safety
  check. A directory of 1000 entries or more cannot be listed whole and is refused. The default
  branch counts under whatever name it has. A fix to a post-merge workflow itself
  therefore cannot be run on its branch: it is verified after it merges. An installed broker that
  moves its pin must add `dispatch-workflows:` to its `app-broker.yml`; until it does, `dispatch`
  starts nothing.
- **The call.** The broker then calls `POST /repos/{repo}/statuses/{sha}`,
  `PUT /repos/{repo}/pulls/{pr}/merge` with `sha`, or
  `POST /repos/{repo}/actions/runs/{run}/rerun-failed-jobs` (`/rerun` with `full`), or
  `POST /repos/{repo}/actions/workflows/{workflow}/dispatches` with `ref`. The Claude
  GitHub App a cloud session uses has no Actions write, so a session's own re-run or
  `gh workflow run` is a 403
  ("Resource not accessible by integration", kaeawc/spectra#1272); the App needs Actions write.
- **The caller.** A cloud session runs `"$SCRIPTS/app-broker.sh" status|merge --repo R --pr N --sha S`,
  `"$SCRIPTS/app-broker.sh" rerun --repo R --run ID [--full]` or
  `"$SCRIPTS/app-broker.sh" dispatch --repo R --workflow FILE --ref BRANCH`, which sends that
  event. It confirms the result on its next pass (`app-broker.sh check --sha S`, a read of the PR,
  the run's `run_attempt`, or `app-broker.sh result --workflow FILE --ref BRANCH`: a run whose
  head is BRANCH's head) and never assumes success from the dispatch. What an agent needs to know to
  call it, each refusal and its fix included, is the `app-broker` skill (`../app-broker/SKILL.md`, #811).

**Verified 2026-11-21.** waaagh-bot has Commit statuses write. The broker is on the default branch
of waaagh, spectra and krit, and in an open auto-mobile PR. A cloud session ran
`app-broker.sh status` and the run posted `orchestrate/review` as `waaagh-bot[bot]` (run
44891130437, actor `kaeawc`). The owner declined to give the Claude GitHub App Actions write: its
pending permission request would also add Webhooks write and Repository creation write on every
repository.

**Verified end to end 2026-11-23 (#360).** In waaagh (the local action), on PR #368:
- `status` posted `orchestrate/review` = success as `waaagh-bot[bot]` (run 45164491110), and
  `check` read it back.
- These requests were refused, and each wrote nothing:
  - `merge` with no App status: "is not success: absent" (run 45164358898);
  - a SHA that is not the PR's head (run 45164473447);
  - a caller outside `APP_BROKER_ACTORS`, waaagh-bot[bot] itself (run 45164642636).
- `merge` merged the PR that wrote this line at its reviewed head; the run ID is on #360. (#368
  and #378 were merged by hand before the broker ran.) A `merge` sent after a hand merge is
  refused with "PR is not open" and writes nothing (run 45182264941).

In spectra (the action pinned `@805b65b # v0.1.0`), on throwaway PR spectra#703:
- `status` posted success as `waaagh-bot[bot]` (run 45164855639).
- A wrong SHA was refused (run 45164833898).

Dispatches for one PR share a concurrency group. GitHub keeps only one pending run per group, so
when three dispatches for the same PR arrive while the first is still running, the middle one is
cancelled before it starts (spectra run 45164836449). The caller already confirms every request
on its next pass (`check`, or a read of the PR): on `absent`, send it again.

## The cycle (each pass)

1. **Lease.** Exit unless `MODE=traveling` and the lease can be taken.
2. **Main health.** Run `main-health.sh` and report it (`main=<state>`); it holds no merge. On red,
   file one `main-red` issue naming the red runs, then label it `cloud-triage` (worker-triage diagnoses
   it), or comment on the open one and re-add the label, once per set of red runs (journal
   `main-red`). Every 6 hours (`--schedule-hours`) also read the scheduled workflows, which `main-health.sh` doesn't
   ("Red scheduled workflows").
3. **Settle.** Run `review-ledger.sh settle` and mirror new statuses into the ledger. A worker
   label or mark older than 3 hours with no activity is a stalled run: remove it, journal it,
   and dispatch the issue again. `cloud-dispatched` (on the issue since its dispatch) is settled by the issue's `work/<N>-auto` PR: while it is open the label
   stays; once one merged after the issue's latest dispatch (the journal's `label` row, else the
   label's timeline event) the label is removed and journaled (`label-cleared`), so a "Part of
   #N" PR that leaves the issue open makes it a dispatch candidate again, `cloud-ready` kept. A
   merge from before that dispatch is the previous round's and clears nothing: the new worker may
   still be running. With no open PR that counts on the branch and none whose body names `#N`, the label goes
   once the issue is idle 3 hours.
4. **Merge.** Ask the App broker to merge each PR that meets the rule above. Journal each request,
   and journal the merge once the next read confirms it.
5. **Review.** Add `cloud-review` to READY PRs that have no verdict at their head, with a cap per
   pass. So too a PR that is READY but for a repair's review-ship hold, or but for a ship verdict
   its head has moved past (`review:stale`), as after a `cloud-repair` label added by hand.
6. **Repair.** Add `cloud-repair` to PRs with a failing required check or a conflict, at most once
   an hour per PR at one head (a repair that pushed has a new head, and nothing there waits for the hour) and at most 2 per stack. A fix-first verdict (the App's `orchestrate/review` is
   `failure` at the head) counts too, even with every check green: once per head (#647). So do,
   once per head:
   - a PR review-flagged (`pr-ready.sh` SKIP `review:stale` or `review:fix-first`) or held
     until review-ship by a repair (SKIP `hold`), that would be BLOCK with a failing check or a
     conflict without that exclusion (`pr-ready.sh --judged`, column 7). Without this, its hold
     or stale verdict hides the failure, and a review never sees it READY. The verdicts
     `rethink` and `fixing`, the `hold` label and any hold the owner set are never repaired;
   - a PR whose only blocker is unresolved review threads that count (`threads=<n>`;
     `thread-resolution.md`; any other is a `thread-ignored` line; `threads=unclear`, a reply that is
     no exact answer, starts no repair and waits for the owner), with no review-ship hold: the repair worker
     answers each thread with a change or a reason, and does not resolve it. Readiness here counts a thread started by someone else (a reviewer, a bot) whose last
     comment that counts is a reply from the PR's author as answered (`pr-ready.sh --answered-threads`); a
     thread the author's account started never counts, whoever replies. The PR goes READY and to
     worker-review, which judges each answer: an inadequate one is a finding, fix-first if its priority holds a PR in that round. Such a PR merges
     only on an App `orchestrate/review` success newer than the newest answer (pr-ready.sh's
     `answered:<time>`, column 7); an older verdict, say from before a reply that pushed nothing,
     sends it to review again, and a newer failure is a fix-first like any other, with its own
     repair at that head. No threads
     repair starts while `cloud-review` is on the PR, and the reviewer reads the threads again
     just before it posts, so a status newer than an answer has judged that answer.

   A PR with a repair in flight (`review-ledger.sh inflight`) gets no second one. A Dependabot
   PR is never pushed to: on a conflict the pass comments `@dependabot rebase`, once per head; a
   failing check waits for the host.
7. **Dispatch.** (Steps 7 and its Route are refill's while that routine is alive.) Add `cloud-dispatched`, then `cloud-dispatch`, to `cloud-ready` issues that have no `hold` label,
   no answer by their last worker (above), no other engine on them (`hive: in progress`, `hive-ready`, an active `lanes.tsv` row, a dispatch of the
   last day in `cloud-sessions.tsv`), no PR that counts and no open blocker (`open-blockers.sh`: native links, body lines, and "Blocked by #N" in comments
   by an owner, a member or the App), up to the
   workers in flight (above).
   Order: `main-red` first, then by `priority:p1`, `p2`, `p3` label (an issue with none comes last), then the oldest.
   A PR counts when its branch is in this repository (only someone with write access can push one;
   Dependabot's never counts) or its author is an `OWNER`, a `MEMBER`,
   the App or the login the scripts run as (unreadable: a `CONTRIBUTOR`'s counts too, as it may be the owner's). Anyone can open
   one that says "Fixes #N" (#898): any other stops neither dispatch nor worker, and the pass prints
   `pr-ignored open PR #<pr> by <login> (<association>) names #N ...` for the owner.
   **Route.** When too few dispatchable `cloud-ready` issues are left, ask worker-triage to route
   a batch of unrouted ones (below).
8. **Hygiene.** Strip attribution lines from PR bodies the workers opened.
9. **Write back.** Push the state and release the lease.

## Routing while traveling

Locally the router (`roles/router.md`, `routing.md`) gives every issue its route. While the host is
off nothing else does, so once the `cloud-ready` queue drains dispatch would stop, however large the
unrouted backlog (#672). The orchestrator notices; worker-triage, where judgment is allowed, routes:

- **Need.** After dispatch, `travel-cycle.sh` counts the `cloud-ready` issues still dispatchable: no
  worker label, no open PR closing them, not found blocked (candidates past the busy target are
  not checked for blockers and count). Fewer than `--route-low` (default twice `--busy`, so 20) is
  a need.
- **Request.** It lists the oldest unrouted open issues, at most `--route-cap` (10): no route label
  (`cloud-ready`, `needs-local:*`, `hive-ready`), no skip label (`issue-route.sh`'s defaults), not
  excluded by the owner, not `main-red`, not claimed (assigned, a worker label, `hold`, another engine
  as in step 7, or named by an open PR), and opened by somebody trusted (`outside-issues.md`): a stranger's
  issue waits for the owner, here and in step 7. An issue in a request of the last `--route-again-hours`
  (72) is left out too, so issues triage leaves unrouted cannot fill every batch. One open `route-request` issue carries the batch: filed
  the first time and then labelled `cloud-triage`, after that a comment with the next batch and `cloud-triage` again.
  No new request within `--route-hours` (6) of the last (journal `route-request`). If
  `cloud-triage` or `cloud-triaging` is still on it after that, the run failed: the pass takes it off and
  adds `cloud-triage` again, with the failed batch after any issue not asked for yet. A request GitHub refused is not journaled, so the next pass tries
  again. Nothing unrouted: no request.
- **Routing.** worker-triage routes each listed issue with `issue-route.sh set` by the router's
  rules: `cloud-ready` for code-only work, `needs-local:<type>` with the local-work comment
  otherwise; done or needs-decision issues stay unrouted. It comments the outcome on the request
  issue and takes its mark off. The next pass dispatches what it routed.
- **The owner's exclusion.** An issue labelled `route:parked`, or carrying any label listed in the
  state directory's `route-exclude` file (one label per line, `#` comments; in the store,
  `<owner>__<repo>/route-exclude`), is never routed: the request leaves it out, worker-triage
  skips it, and `issue-route.sh` (status and `set`) treats it as skipped. worker-triage's session
  has no store, so there `issue-route.sh` knows only `route:parked` and the request's text carries
  the file's labels. Label case does not matter. Park a p3
  backlog with one line, `p3`.

Pace every call with `gh-budget.sh`, using the cloud identity's own quota. On exit 75, skip the
step and do not loop.

## Paused while traveling

These wait for the host and are not rerouted to the cloud:

- `needs-local:*` lanes. The router still labels issues for them.
- Device rechecks, and the PRs they hold.
- Self-hosted runners on the host. Turn off the repository variable that routes CI to them.
- Manual-test rounds and the verification cadence.
- Releases. They are cut on the host from a verified-green SHA (`forward-fix.md`, "Releases");
  merging is never frozen for them.
- Resolving review threads. A PR whose only blocker they are gets `cloud-repair` (step 6) to
  answer them, and an answered thread no longer holds it.
- Kotlin and Gradle repairs that the campaign routes to the host.

Owner questions are queued in `decisions.md` and never block. The stated defaults apply
(`owner-decisions.md`).

## Toggle on the host

One command enters and leaves traveling mode. It does a dry run by default, and it never
force-pushes.

- **enter**, in order:
  1. Refuse while the host's merge loop heartbeat is fresh or a device lock is held.
  2. Scan the state for secrets.
  3. Copy the state into the store and set `MODE=traveling` and `LEASE holder=none`.
  4. Push.
  5. Turn off the self-hosted-runner variable.
  6. Turn the travel guard on in each target repository (`travel-guard.sh on`). It requires the
     status from that repository's App: 6221913, tinkworks-bot, on a tinkworks repository, else 5846220,
     waaagh-bot (`orch_app_id_into`).
  7. Write a local `TRAVELING` marker.
  8. The owner then enables the routines.
- **exit**, in order:
  1. The owner disables the routines first.
  2. Refuse while a cloud run holds an unexpired lease.
  3. Write `LEASE holder=host` and `MODE=local`, and push.
  4. Back up the local copies and copy the store's state back.
  5. Turn the travel guard off in each target repository (`travel-guard.sh off`).
  6. Turn the variable on and remove the marker.
  7. Restart the host loops.
- **status** prints the marker, the heartbeat age, held locks, the store's `MODE` and `LEASE`, and
  the variable.

## Failure modes

| Failure | Guard |
|---|---|
| Two writers (the host and the cloud, or two runs) | The lease, fast-forward-only pushes, and exit refusing an unexpired cloud lease |
| A stray event starts a worker | The worker checks its label first, then claims it: only one gets it, the others stop |
| The system's own labels start runs | The order of the labels ("One start per label"); `travel-bursts.bats` replays them against the triggers |
| A worker hangs and still shows as running | The label-age sweep in step 3; route again once |
| Duplicate dispatch | The orchestrator checks the label, ledger, PR and branch; the worker checks the PR and branch again |
| A stale verdict | The status is bound to its SHA, and merging reads the status at the head |
| A forged verdict | Only a status posted by the App counts. The broker posts one only with a review comment for that head and verdict (#675), and checks the head and the App's status again before it merges |
| The App key leaks | The key stays in each repository's Actions secret. No session, prompt or store file ever holds the key or a token |
| Main red | One `main-red` issue, one fix lane (worker-triage, then a `cloud-ready` fix); merges go on (`forward-fix.md`) |
| A scheduled workflow fails | One `schedule-red` issue for that workflow, then worker-triage ("Red scheduled workflows") |
| The `cloud-ready` queue drains | The route step: one `route-request` issue, a capped batch for worker-triage, the owner's exclusion honoured |
| A blocker stated only in a comment | `open-blockers.sh` reads "Blocked by #N" in comments by the App or an author whose `author_association` is OWNER or MEMBER (the App: `tinkworks-bot[bot]` on tinkworks, else `waaagh-bot[bot]`; #672). One by a COLLABORATOR or CONTRIBUTOR, or with no association, may be a member's: it leaves the issue unverified, so not dispatched. Anyone else's is ignored. The pass names both (`blocker-ignored`, `not dispatched`). An issue whose comments can't all be read is not dispatched either |
| Quota spent | `gh-budget.sh` reserves; skip the step |
| A secret in state or a prompt | The toggle's scan; prompts carry numbers only |
| Attribution lines or the skip-CI phrase from a worker | The briefs forbid both. The orchestrator strips attribution, and gives a skip-CI head one empty commit with a normal message |
| Usage spent | Runs stop. The state stays consistent, because every step is journalled and the lease expires |

## Decisions and rejected options

| Question | Decision | Rejected |
|---|---|---|
| State store (#263) | A new private repository, one folder per target repository, plain git with a lease file and fast-forward-only pushes | A branch of the target repository, because a public repository would expose the decision queue |
| How a label starts a worker (#264) | Each worker routine's GitHub event trigger on label events, with the label self-check, and the 30-fires-per-hour cap accepted | An Actions workflow that calls the routine's `/fire` endpoint, because it needs a routine token stored as a secret |
| Merge and verdict identity (#265) | A dedicated GitHub App, created by the owner, who holds its key | The cloud session's own identity, because it is the PR author and cannot satisfy branch protection. Actions' `GITHUB_TOKEN`, because its merges start no workflows |
| How a session acts as the App (#268) | An App broker workflow in each target repository, using that repository's App secrets; the verdict is a commit status; GitHub requires it from the App only while traveling (travel guard) | A central broker in the store, because it needs one more copy of the key. Handing a session the key or a token, because automation never handles the key. A component on the owner's host, because the host is off while traveling. A ruleset that is always on, because local merges at home do not post the status |
