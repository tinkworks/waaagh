# Choosing labels

The snapshot says which labels a repository has. Use those. A repository's own rules win over this page.
Propose a new label only when five or more open issues need it, and never only to match this page.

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
| `needs-evidence` | Needs a measurement, a repro or a log first |
| `needs-plan` | Needs steps and acceptance criteria first |
| `needs-human` | A person must act: an account, a payment, a secret |
| `likely-done` | Probably finished by merged work; to be confirmed |
| `cross-repo` | Needs work in another repository, with a link to it |

## Where it can run

`cloud-ready`: a Linux worker can build and check all of it, without secrets, and nothing blocks it.
`needs-local:<type>`: the check needs that host or device. An issue never has both.
`skills/orchestrate/routing.md` has the rest.
