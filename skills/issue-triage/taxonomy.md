# Choosing labels

The snapshot says which labels a repository has. Use those. A repository's own rules win over this page.
Propose a new label only when five or more open issues need it, and never only to match this page.
The one exception is `from-decision` (below): every repository gets it.

| Group | How many | Rule |
| --- | --- | --- |
| Type | one | What the work delivers. `research` delivers findings or a design; `performance` has a number as its goal and may stand beside another type |
| `epic` | | Has sub-issues. Takes no size |
| `priority:` | one | p1: others wait for it, main is hurt, or it gives a wrong result as if it were right. p2: next. p3: later |
| `size:` | one | S: under a day. M: a few days. L: longer, so consider an epic |
| `area:` | one to three | The code it changes, not everything it mentions |

Issues titled `decision: …` need only `needs-decision`.

## State

| Label | Means |
| --- | --- |
| `blocked` | Waits for other work, with a blocked-by link |
| `queued` | Ready, for the next round. Never with `blocked` |
| `needs-decision` | Only the owner can unblock it |
| `decided` | On the decision's own issue: the owner's answer is recorded there, and the issue stays open as the record until its work is done. One that `decision.sh record --new-issue` made is closed at once |
| `from-decision` | On an issue or pull request whose work follows from a recorded owner decision. Never on the decision's own issue for being the record: that is `decided` |
| `needs-evidence` | Needs a measurement, a repro or a log first |
| `needs-plan` | Needs steps and acceptance criteria first |
| `needs-human` | A person must act: an account, a payment, a secret |
| `likely-done` | Probably finished by merged work; to be confirmed |
| `cross-repo` | Needs work in another repository, with a link to it |

## `from-decision` in every repository

One search for it lists all the work that came from decisions. `decision.sh record` and `answer` add
it to the open issues that waited on the answer, and a lane carries it from its issue to its pull
request. `triage.py audit` puts the label in `mechanical.json` for each repository that lacks it, and
`apply` makes it with the rest of the plan.

A repository that keeps its own label file (`.github/labels.tsv` or the like) gets a mapping instead,
because a label its file doesn't have may be removed again. Write one line in
`~/.claude/orchestrate/<owner>__<repo>/labels.tsv`, tabs between, the shared name first:

```text
from-decision	<that repository's name for it>
```

A line for `decided` works the same way. `decision.sh` then adds that name, and triage never makes the label there: `audit.md` says when the
repository lacks it, and its own label file adds it. The two names may be the same.

## Where it can run

`cloud-ready`: a Linux worker can build and check all of it, without secrets, and nothing blocks it.
`needs-local:<type>`: the check needs that host or device. An issue never has both.
`skills/orchestrate/routing.md` has the rest.
