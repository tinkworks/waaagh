# Which questions are worth asking

The lane-safety hook asks the owner about risky shell commands
([lane-safety.md](../skills/orchestrate/lane-safety.md)). In one week it asked 1,548 times and the answer was
yes every time (2026-12-27, the owner's session logs), because each question was a paragraph and there were
too many to read. So a question is now one short sentence (`crates/waaagh-lane/src/explain.rs`), the rules ask
less, and a model of past answers, described here, can quiet more.

## What you see

The first line in Claude Code's box is the question; the command follows if it is short. A longer one waits in a
private file, `lane-safety/asked/`, and one short line stands for it:

```text
# Deletes ~/photos (312 files), and 2 more risky steps.
eval "$(waaagh lane take 3f9c2a7be01d44aa)"
```

The details show how the command starts, and `waaagh lane show 3f9c2a7be01d44aa` prints all of it. The code is the hash of
the command: `take` prints it once, and a command that was changed after the question is not run. It runs in the same
shell as before, so `cd` and variables keep their meaning. An unanswered one is removed after a week.

The file is in waaagh's own folder and not in the worktree: no repository needs an ignore rule, no `git clean`
removes it while you decide, and no build or commit picks it up.

## Your answers are the labels

When it asks, the hook writes the question's facts to `lane-safety/questions.jsonl`: the rule, the tool, the kind of place,
a few counts and flags, and how often you said yes and no to questions of the same kind before. It has no text of the
command, no path and no name. It is written then and not rebuilt later, because by then the command has run, and a
file that is gone gives the answer away. `crates/waaagh-alerts` finds your answer in the session's log:

| What happened | Label |
|---|---|
| You said yes to a short question, and not faster than one can read it | `false_alarm` |
| You refused it, not faster than one can read it | `real` |
| `waaagh lane alerts mark ID real` or `false_alarm` | that, over the others |
| The answer came too fast, a hook or auto mode stopped it, a model quieted it, or no answer is in the log | none |
| It was asked in the old, long form | none: a yes was likely not read. `--older` writes these apart, for replays |

A command that you cut off by stopping the session is logged as refused too. Outside a question that is no answer, and
it is left out: nearly all 131 refused commands in the logs up to 2026-12-27 were such cuts.

```bash
waaagh lane alerts export --out ~/shell-alerts     # from ~/.claude/projects; outside every repository
tot holdout ~/shell-alerts --by time --recipe shell-alert.json --slice rule --allow-real
tot train shell-alert.json ~/shell-alerts --out ~/.claude/orchestrate/lane-safety/model.json --allow-real
```

`tot train` prints the model's id; write it to `model.json.id` beside the model. The hook refuses a model whose file
does not match it, or that was trained on another version of the schema. The recipe is tot's `models/recipes/shell-alert.json`.

## What the model may do

- It scores a question that a rule has already raised, in the owner's own session. It never sees a command no
  rule objects to, never allows one that a rule denies, and has no say in a lane or a subagent.
- **Shadow is the default.** The question is asked whatever the model says, and both are
  recorded (`waaagh lane alerts list`).
- `WAAAGH_LANE_MODEL_MODE=quiet` lets a question pass that the model calls a false alarm. The hook then gives no
  decision, so Claude Code's permission mode still judges the command. One in twenty is asked all the same, or nothing
  would show that the model is wrong.
- Some questions are never quieted (`ALWAYS_ASKED` in `features.rs`): a silenced or backgrounded deletion or kill, and code
  from a pipe or a command's output.
- Without a model, or with one that cannot be read, every question is asked.

## Before you turn quiet on

Agreement says little here: "always quiet" agrees nearly always. What counts is how many `real` ones it would catch.

- To say that it catches 90% of them, it must catch 29 of 29 that it was not trained on.
- To say that you object to at most 5% of one kind of question, you need 59 read answers of that kind and no objection.

Both are for 95% confidence and independent answers. Until there are that many, rules decide what is asked. Search for
`real` cases in past incidents and mark them; don't wait for them.
