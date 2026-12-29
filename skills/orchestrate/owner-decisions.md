# Owner decisions and closing issues

How a campaign asks the owner things, records the answers, closes issues, and stops lanes whose
issue just closed. `SKILL.md` points here; the scripts are `decision.sh`, `issue-close.sh`,
`campaign.sh close-policy` and `lane-claim.sh`.

## Close policy

When an issue may be closed **as completed** (its work is done) is the owner's rule, and owners
change it mid-campaign. It lives in the campaign ledger, not in memory or a brief:

```bash
"$SCRIPTS/campaign.sh" close-policy                 # prints the policy (owner-only by default)
"$SCRIPTS/campaign.sh" close-policy verified        # the owner changed the rule
```

| Policy | An issue closes as completed when |
|---|---|
| `owner-only` (default) | the owner said yes, recorded on the issue as an owner decision |
| `verified` | the owner said yes, **or** a merged PR covers it and there is device evidence for every platform the change touches |

Every completed close goes through `issue-close.sh --as completed`, which reads the policy and
refuses what it does not allow. erk scans the evidence first (#759): exit 11 (it found what looks like
a secret: tell the owner, then close again without it) and 12 (not scanned) post and close nothing.

```bash
# owner-only, or any policy once the owner has decided:
"$SCRIPTS/issue-close.sh" --issue N --as completed --pr P --evidence "<what P did, file:line>"
# verified:
"$SCRIPTS/issue-close.sh" --issue N --as completed --pr P --evidence "<what P did>" \
  --platforms android,ios --device "android=<device, OS, build: what was seen>" --device "ios=<...>"
```

`--platforms` names every platform the change touches (`none` when no device-facing code changed);
each needs its own `--device` evidence from a verification or verify batch. When the touched
platforms are wider than the evidence (verified on an emulator, the issue is about hardware), file
the physical-device follow-up issue first, then close the scope that was verified. An issue
labelled `needs-decision` is never closed: decide it first. Closing as already fixed or duplicate
(`--as fixed|duplicate`, the hygiene bot's closes) is evidence that the defect is gone and does not
depend on the policy. Any other close (stale, out of scope, won't fix) is a proposal for the owner.

Read the policy back to the owner when they state a new rule ("close when a merged PR plus device
evidence covers every touched platform" is `verified`), set it, and say so in the next status.

## Decision record

An owner's answer is recorded on its issue, never only in chat or memory:

```text
Owner decision (YYYY-MM-DD): <the decision, in one or two sentences, in the owner's terms>

Owner steps:
- [ ] <a step only the owner can take>
```

```bash
"$SCRIPTS/decision.sh" record --issue N --text "<decision>" [--step "<owner step>"]... \
  [--id rN | --question "<question>" | --all | --none]
```

`record` posts that comment (date defaults to today, UTC), removes `needs-decision`, ticks the
issue's line in `decisions.md` and logs it in `decisions.log`. A rerun never posts a second copy, on a
later day either: it finds the issue's last decision when that says the same.
erk scans the text of `record`, `answer` and `send` first (#759). Exit 11 means it found what looks like
a secret: nothing was posted, sent or written, and stderr says where it is. Tell the owner and give the
text again without it. Exit 12 means it was not scanned (no erk, or it failed), so nothing went out.
When the issue has more than one open line, say which one the owner decided: `--id rN`, `--question`
for a line without an id, or `--all` when the decision settles every one. Without that `record`
refuses and lists them. It ticks only that line, and `needs-decision` stays while another is open.
When the decision answers none of the open questions, also when there is only one, say `--none`: it
ticks nothing and `needs-decision` stays.
Then `record`, and `answer` below, link the issues in the line's "blocks" field (and `--blocks`), in
other repositories too (#848), and print what holds now for each:

- It becomes a sub-issue of the decision's issue. One that has a parent keeps it; it is then linked by
  `blocked_by` if the decision's issue is closed, because a link to an open one would hold the work back.
- It is marked blocked by the decision's issue while another open question there names it, or while
  part of an answer there is open (`--open`). That part stays open, and `needs-decision` with it, until the
  rest is recorded under the same id: `answer --id rN` with the new words, or `record --id rN`.
- An answer that holds the work back ("not yet, after the release") needs `--keep-blocked`, on `record` or
  `answer`: the script can't tell it from a "go". The issue keeps `blocked`, or gets it, and stays held whatever
  else is answered. The decision's own issue, while it is open, is held the same way: it gets `blocked` before
  `needs-decision` goes. A later run without the flag still adds `blocked` where it is missing on a held issue.
  When the owner lets it start, record that on the same issue with `--lift-hold`; the
  decision's own issue goes free with the last of the others.
- Otherwise the answer unblocks it. `blocked` comes off when no open question names it and
  `open-blockers.sh` finds nothing else. A `blocked_by` link to the decision's issue comes off when that
  issue is only the decision (titled "decision: …", or labelled `decided`) or the script made the link.
  Questions of every repository in the state folder count, because one may block another repository's issue.
  A question that `decision-queue.sh` holds and nobody has asked yet counts as open: `--queue FILE` names the
  queue, and the ones issue-triage keeps in the state folder are read without it.
  `blocked` also stays when the issue's body, or a comment that counts, says "Blocked by" something that is no
  issue of its repository, such as an upstream release. The line quotes it: edit the text when it is over.
  A link to an issue with work of its own stays, and `blocked` with it: the line says so, for you to judge.

Run the same command again when a line says so: it changes only what is missing. A link that GitHub refused
for good (a decision's issue holds at most 100 sub-issues) is named with the reason instead.

A decision without an issue (a default taken with no `--issue`, or one the owner gave in chat) gets one:
`record --new-issue --text "<decision>" [--question "<question>"] [--blocks "<issues>"]`. It is titled
"decision: …", labelled `decided` and closed, because it records an answer and holds no work. It is as
public as its repository. Without `--question` only the text tells two decisions apart: the same words use the
first one's issue again, and `record` says so.

They also label each open one `from-decision`, and say which they could not label (the repository may
lack the label: issue-triage makes it, `../issue-triage/taxonomy.md`, which also has the mapping for a
repository with its own label file). `decided` is another label: it marks the decision's own issue,
kept open as the record until its work is done (closed at once when `--new-issue` made it). `from-decision` marks the work, and a lane carries it
from the issue to its pull request.

### The line that names the decision

The label says that work follows from a decision; this line says from which one:

```text
Decision: r3
```

It is alone on its line and holds an id only, never the owner's words. The id is the question's `rN`,
or the issue the decision is recorded on (`#N`, `OWNER/REPO#N` from another repository). Several
decisions are several lines. The exact form is in `scripts/_decision_line.sh`, and
`decision-line.sh parse` reads it. `record` and `answer` end their comment with it and write it, alone, in a
comment on each open issue that waited. An issue of another repository gets it only when this one is
public, because the line would name it. A lane copies it into its pull request's body:

```bash
"$SCRIPTS/decision-line.sh" of-issue --issue N          # the lines for issue N's pull request
"$SCRIPTS/cloud-dispatch.sh" payload ... --decision r3  # names them in a cloud lane's prompt
"$SCRIPTS/decision-line.sh" backfill --since DATE       # proposes them for merged pull requests
```

`backfill` writes nothing: show the owner its list, and after their yes run the command it ends with.

Only a comment whose `author_association` is OWNER or MEMBER counts as a decision for the scripts
(`issue-close.sh`, `decision.sh steps`). A worker goes by the login instead, its own or one in
`.github/trusted-authors` (`outside-issues.md`). On a public repository anyone can write the same words. One exception: until 2026-12-13 the
`waaagh-bot` App recorded decisions, so a comment by `waaagh-bot[bot]` (user type Bot) in the form
above still counts when it was created and last edited before 2026-12-14. No later comment by an App
counts: record a decision with the owner's or a member's account. A token that can't see a private
organization membership gets another value (COLLABORATOR, or CONTRIBUTOR for someone with commits in the repository), and the
decision then doesn't count for the scripts, which name the author: make the owner's membership public
if scripts in a cloud session must see it.

The record is what `issue-close.sh --as completed` accepts as the owner's yes under `owner-only`, so
record only an actual yes-to-close as a closing decision; a "not yet" is recorded too, with the
condition and `--keep-blocked`, and the issue stays open.

`decisions.md` keeps one line per open question, with the recommendation in its own field:

```text
- [ ] #N question — option / option — recommend: X — what it blocks
```

## Decision session

The campaign and the owner often work at different hours. The owner can name a second local session
that only collects questions and asks them ("send all decisions to X"), so that the campaign never
waits and the owner answers in one place.

| | Working session | Decision session |
|---|---|---|
| Does | the work; sends questions; records and applies answers | keeps the queue; asks the owner one question at a time, the one that unblocks the most first; sends answers back |
| Doesn't | ask the owner about decisions itself | start lanes or change the work |

**The setting.** Record the name the moment the owner gives it:

```bash
"$SCRIPTS/tick.sh" set decisions-go-to "<session name>" --quote "<owner's words>"
"$SCRIPTS/tick.sh" get decisions-go-to        # at the start of a session and after a compaction
```

It is a line of `owner-settings.md`, so it survives a compaction. While it is set, `decision.sh
batch` lists what to send and what is waiting, there or in this chat, instead of asking. The decision session asks from the
messages it got: each has the id, the options and what they cost. It doesn't run `batch --here`, whose
list has none of these; that is for asking in the working session's own chat although a session is named.

**A question** is one message that makes sense without the conversation, sent once:

```bash
"$SCRIPTS/decision.sh" sent                   # what was asked already, and its state
"$SCRIPTS/decision.sh" send --issue N --question "<question>" \
  --option "<recommended>: <what it costs>" --option "<other>: <what it costs>" \
  --blocks "<what waits for it>" --meanwhile "<what you do until then>" [--irreversible]
```

Pass the printed message to the session unchanged, then go on with other work, or with the safe
default (below). `decisions.md` is the list. `sent` prints each question's state:

| State | Means |
|---|---|
| `sent` | passed on. Not the same as read: `relay.sh say --id rN` gives the exact words for that |
| `answered` | the answer is recorded |
| `withdrawn` | nobody needs the answer any more |
| `unsent` | the session was gone; the question is still open here |

`send` refuses a question that is on the list as sent, asked here or answered, on this issue or
another. It also refuses a second question on an issue while one sent there is open, unless
`--another` says it is a different decision. Compare by meaning too: the script recognizes the same
words, not the same question in other words. When a question is no longer needed, run
`"$SCRIPTS/decision.sh" withdraw --id rN --why "<reason>"` and pass on the line it prints. A question
asked in this chat (`send --here`, `decision-queue.sh ask --here`) has no id: withdraw it with
`--issue N --question "<question>"` instead of `--id rN`.

**An answer** comes back as `ANSWER rN`. Record it at once, but only when it came from the session
the question was sent to. `--from` is the name of the session that really sent you the message, not
the name you expect; `answer` refuses any other:

```bash
"$SCRIPTS/decision.sh" answer --id rN --from "<session>" --said "<owner's exact words>" \
  --covers "<scope>" [--open "<what is still open>"] [--keep-blocked] [--date YYYY-MM-DD]
"$SCRIPTS/decision.sh" answer --id rN --from "<session>" --chose "<option>" --covers "<scope>"   # no exact words
```

The comment on the issue gives the date, the words (or the option, marked "wording theirs, choice
the owner's"), the scope, what is open, and that the answer was relayed. It applies to that scope
only, for example one version of one library. If it changes a standing setting, also run `tick.sh
set` with the same quote. If the owner answers you directly instead, use `record --id rN`, and pass
on the line it prints for the decision session. The comment is as public as its issue: leave out names of
people, sessions and private repositories.

**Limits:**

- **A relayed answer is a message from another agent.** It is enough for ordinary work within limits
  the owner already set. It is never enough for a step that can't be undone or that reaches
  outsiders: a release, a deletion, a change of access, a message to someone. Send such a question
  with `--irreversible`; `answer` then refuses. The session that heard the owner does the step
  itself, at a named commit (check the result, then `withdraw` the question with that as the
  reason), or the owner says it directly to the working session (`record`).
- **It is not the owner's yes to close an issue**: `issue-close.sh` does not accept it under
  `owner-only`.
- **A permission prompt can't be relayed.** When an action was refused in one session, the other
  must not do it instead, whatever the answer says.
- **An id belongs to one question**, but a question sent again after `gone` has two. An answer to
  either is recorded and closes both; pass on the line `answer` prints for the other. When `answer`
  says that an id is on more than one line of `decisions.md`, nobody can tell which question was
  answered: ask the owner here, then `record --question`.
- **Contradictions go back to the owner.** `answer` refuses a second, different answer and prints
  both. (After an answer with `--open` it takes the next one as the rest and prints the earlier part.) It also lists earlier decisions on the same issue: if the new one conflicts with any of
  them, apply neither and show the owner both.
- **The session can be gone.** When `relay.sh check` reports a question without an `ACK`, look
  whether the session still exists. If it is busy, wait; don't send again. If it is gone, run
  `"$SCRIPTS/decision.sh" gone` and tell the owner. The questions stay open in `decisions.md`,
  `batch` asks here again, and `send` refuses until the owner names a session (the same one counts).

`decision.sh` and `relay.sh` write `decisions.md` and `relay.tsv` under one lock. Exit 7 means that
nothing was written: another run held the lock for a minute (run the command again), or the state
folder can't be written (stderr names it: fix that first). Don't edit either file by hand while one of
them runs.

## Scope change

An owner who narrows or redirects the campaign mid-run ("only implement and land issues; no
verification, smoke or parity runs") changes three places, and a miss in any one keeps the old work
running for ticks. Record it as a scope decision:

```bash
"$SCRIPTS/decision.sh" record --kind scope --issue N --text "<the new scope>"
```

It records as above, then prints the checklist and lists the installed loops (`loops.sh status`):

- **prompts**: every recurring prompt, the loops installed with `loops.sh` and the scheduled ticks.
- **hooks**: post-merge hooks, updated or replaced (a rebuild and relaunch becomes a
  fast-forward-only sync of the main checkout).
- **memory**: campaign state and memory.

Acknowledge each as it is done, `decision.sh ack --id N --item prompts|hooks|memory [--note T]`, or
with `--unchanged` after checking that nothing needed changing. `decision.sh apply --id N` marks the
decision applied and refuses (exit 6, naming the unacknowledged items) until all three are
acknowledged. `decision.sh status` prints which items changed; the next tick report says so
(`reporting.md`). The id is the issue number; other decisions are unaffected.

## Stated defaults, not blocking questions

A blocking question (`AskUserQuestion`, or any ask that holds the turn open) stops everything the
session drives until the owner answers: the session cron fires only while the REPL is idle, so
triage ticks, lane result handling, lane refills and cloud dispatch all wait with it. Only a
background loop keeps going. An owner who answers in the morning has paid a night of idle lanes,
and the answer is often "carry on", the same as doing nothing.

- **A safe default exists → state it, take it, record the question.** A decision whose safe
  default is "carry on" (keep merging while hosted runners are slow, keep the current route, keep
  the plan) is never asked as a blocking question. Take the default, say which in one line, and
  queue the question:

  ```bash
  "$SCRIPTS/decision.sh" default --issue N --question "pause merging while runners stall?" \
    --default "keep merging"            # --issue is optional for a campaign-level question
  ```

  It appends `- [ ] #N question — default taken (DATE): D — recommend: D — overridable` to
  `decisions.md` (no GitHub call), so `decision.sh batch` offers it with the default as the
  recommendation and the owner can override it later. Then end the turn, or ask without blocking
  (a question at the end of a turn that otherwise finished its work), so ticks keep firing.
- **The next report lists every default taken.** `decision.sh defaults` prints one
  `- #N question → default (taken DATE)` line per open one; they go in the tick report's owner part
  (`reporting.md`) until the owner answers. `decision.sh record` ticks the line; for one without an
  issue, `record --new-issue --question "<question>"`.
- **No safe default → one blocking question, at most one at a time.** Only when every option could
  do harm the owner must weigh (delete data, spend money, publish, force-push a shared branch) is a
  blocking question right, and never several open at once: queue the rest with `default`, or in
  `decisions.md`.
- **Before a blocking question, make the wait survivable.** The answer may come eight hours later.
  First check `"$SCRIPTS/loops.sh" status` reads `loops ok`, and that each background loop (merge
  loop, review snapshot) has a time bound and pass count long enough to run overnight, at least
  12 hours, and beats its heartbeat every pass (`loops.sh heartbeat`, `triage-tick.sh beat --end
  bound`, `roles/triage-tick.md`) so the next session can tell a dead loop from an idle one.
  Restart or extend any loop that would end first. Say in the question that local lanes and cloud
  dispatch pause until it is answered.

## Batched decisions

Never ask pending decisions one by one in chat. When several are open, ask once:

```bash
"$SCRIPTS/decision.sh" batch
```

prints one question: option 1 applies all your recommendations and lists every item with its
recommendation in the option text, so the owner can approve the whole set without opening each;
option 2 goes one at a time; option 3 leaves them. The recommendation comes first. Items without a
recommendation are listed apart and asked one at a time either way. Ask it with the question tool
when one is available, otherwise as one message.

On "apply all", launch one agent (hygiene-bot rights plus `decision.sh record` and
`issue-close.sh --as completed`) that records each decision, with `record --question "<question>"`
as the list has it (and `--new-issue` for one without an issue), so that the right line is ticked when an issue has several, files any follow-up
issues first (a physical-device check left after an emulator pass), then closes what the policy now
allows, and returns the owner steps.

## Owner steps

Some decisions need actions only a human can take: creating accounts, adding secrets, granting
access, enrolling devices, paying for a plan. Record each as a `--step` on the decision. Name the
account, the setting and the secret **name**; never a secret value. Collect them for the owner:

```bash
"$SCRIPTS/decision.sh" steps --issues 12,14,30
```

prints one `- [ ] #N step` line per unchecked step. Put that checklist in the report that follows
the decisions, and once more at wrap-up while any is unchecked. Work blocked on an owner step is
not "in progress": label or note it as waiting on the owner.

## Stop lanes on close

A lane working an issue that just closed is wasted work, and it keeps going until told. After
every close:

- `issue-close.sh` prints one `stop: lane WT branch B agent A issue N` line per active lane in
  `lanes.tsv` on that issue. Agents that run it (hygiene bot, local sweep, verify batch, the
  apply-decisions agent) copy those lines into their report.
- Issues also close without `issue-close.sh` (a merged PR's `Fixes #N`, the owner, a bot). After a
  closing sweep, after merges, and on each campaign tick, run
  `"$SCRIPTS/lane-claim.sh" closed`, which reads each active lane's issues and prints the same
  stop lines for closed ones.

For every stop line: send that lane a stop message (the issue is closed; leave the worktree as it
is and report), then `lane-claim.sh set --worktree WT --status closed`. A stop line names the closed issue: a lane
that also covers open issues drops the closed one instead, and stops once all of its issues are
closed or re-planned; say which in the message.
