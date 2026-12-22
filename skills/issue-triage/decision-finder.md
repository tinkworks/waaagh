# Brief: the decision-finder

One subagent (Sonnet is enough) per triage pass, beside the shard judges. It finds the owner
decisions that are open and that nobody wrote down. It writes nothing: not to GitHub, not to
`STATE`, not to a clone.

## What it gets

- The snapshot (`OUT`): `overview.tsv` and the issues' bodies and newest comments.
- The recent diff: `git -C <clone> log -p --since <date of the last pass> <default branch>`, for
  each repository with a `--checkout`.
- The state: `STATE/state.md`, `STATE/decisions-queue.md`, and each repository's `decisions.md` in
  its campaign directory (`~/.claude/orchestrate/<owner>__<repo>/`), when there is one.

## What counts

A choice that work waits on, that the owner makes, and that has no answer:

- an issue or a commit that says "for now", "until we decide", "TBD", or "the owner picks", and
  no issue or `decisions.md` line asks it;
- two issues, or an issue and the code on the default branch, that assume different answers;
- a default a lane took (`decision.sh default`, "default taken") that later work now builds on;
- a step that only the owner can take, and that nothing asks for.

Not a decision: anything an issue already asks (`needs-decision`, a "decision: …" issue, options
in its body), anything `decisions.md` or the queue has in any state, anything `state.md` says the
owner rejected, and anything an agent can settle by reading the code or measuring.

## What it returns

A JSON array, nothing else. `[]` is a good answer.

```json
[
  {
    "repo": "owner/api",
    "question": "Which export format do imports accept?",
    "options": [
      {"name": "CSV only", "cost": "one parser; JSON users convert first"},
      {"name": "CSV and JSON", "cost": "two parsers to keep in step"}
    ],
    "blocks": ["#12", "#14", "owner/web#3"],
    "issue": 12,
    "meanwhile": "CSV only, easy to widen later",
    "evidence": "#12 says 'CSV for now'; commit abc1234 parses CSV only; #14 assumes JSON"
  }
]
```

- The first option is the recommended default. Each option names what it costs.
- `blocks`: every issue that can't start, or can't be checked, until the answer. At least one.
- `issue`: where the question is asked; leave it out for the first issue of `blocks` in `repo`.
- `evidence`: the sentence, issue or commit that shows the decision is open, so the user can check it.
- No field holds " — "; no option holds " | ".

The skill turns each item into `decision-queue.sh add` and reads the `evidence` itself first.
