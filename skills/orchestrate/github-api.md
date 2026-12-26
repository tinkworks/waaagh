# GitHub API: what the documentation does not tell you

Rules from a campaign over about 20 repositories (#800). The hourly budget has its own page:
[gh-budget.md](gh-budget.md).

## Reading

- **Never take the last line of `gh`'s output.** `gh pr create` and `gh pr view` can print a hint
  after the answer, so `| tail -1` returns the hint. Ask for `--json` fields, or match the URL.
- **Job logs**: use `job-log.sh`. `gh` 2.108 refuses a response with terminal escape sequences, as
  most build logs have; the script repeats the read with `gh api --allow-escape-sequences` and
  strips them.

## Writing

- Pass text with `--body-file`, never in quotes on the command line: the shell eats backticks and
  `$`. Read the body back afterwards.
- Space writes about a second apart and stop at the first rate-limit answer. Keep a ledger of
  finished writes, so a second run never posts a comment twice.
- Merge with `--match-head-commit`, so only the reviewed commit can merge.
- Give a squash merge its message (`--subject`, `--body-file`). Without one it is built from the
  commits, and agents' co-author lines end up in public history. `pr-merge.sh` makes it from the
  pull request's title and description; `merge-queue.sh` merges through it.

## Issue relationships

- `POST issues/N/sub_issues` takes `sub_issue_id`, and `POST issues/N/dependencies/blocked_by` takes
  `issue_id`. Both want the issue's database id (`gh api repos/O/R/issues/N --jq .id`), not its number.
- A parent holds at most 100 sub-issues, closed ones included.
- One GraphQL query reads `parent`, `subIssues`, `blockedBy` and `blocking` for every open issue.

## Actions

- A pull request or push made with a workflow's `GITHUB_TOKEN` does not start the normal checks. Use
  an App's token.
- A run older than 30 days cannot be run again.
- A job can push a tag and still fail afterwards. Read what exists before repeating it.

## Refs as locks

Creating a ref fails if it exists, which makes a branch a lock. Release it with GraphQL `updateRefs`
and `beforeOid`, which fails if someone else moved it; a plain delete does not check.

## Trust

- `performed_via_github_app` was null on real GitHub where the documentation suggests a value. Never
  use it alone to recognize your own App's issues: code that did would have opened duplicates.
- Agents post with the owner's account, so a comment by the owner is no proof of a decision by the
  owner ([owner-decisions.md](owner-decisions.md)).
