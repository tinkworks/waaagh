# Publishing a crate

How a tinkworks crate gets to crates.io, and who decides. The repository's own `RELEASING.md` wins
where it differs; it also explains every refusal of the workflow.

Compared on 2026-12-26 with `release.yml` and `RELEASING.md` in
[pgmem](https://github.com/tinkworks/pgmem/blob/f41a3be/RELEASING.md) (a workspace of eight crates)
and [one-unit](https://github.com/tinkworks/one-unit/blob/29682ef/RELEASING.md) (one crate, the
rust-build template's workflow unchanged).

## Who decides

- **The owner:** a crate's first publish, secrets, repository settings, licenses, and yanking.
- **Later releases:** `RELEASING.md` says who may start one. In both repositories that is whoever
  maintains the tool, a person or an agent, once it is ready (CI green, reviewed) and has proven its
  value on a real repository. If the owner kept releases to themselves for a campaign, that wins.
- **An approval covers one version of one crate.** It doesn't carry over to the next.

## Before a release

All four, or don't start. `R` is `tinkworks/<repo>`:

1. **CI is green on the commit.** The workflow takes the newest commit of `main` whose own push run
   of `ci.yml` passed:
   `gh api "repos/$R/actions/workflows/ci.yml/runs?branch=main&event=push&per_page=15" --jq '.workflow_runs[] | [.head_sha, .status, .conclusion] | @tsv'`
2. **The review is done.** Someone who didn't write the changes read everything from the last tag to
   that commit and found nothing blocking. Green CI doesn't replace it: before pgmem 0.2.2 the
   review found a regression CI had not
   ([tinkworks/pgmem#403](https://github.com/tinkworks/pgmem/issues/403)).
3. **The last release's bump pull request is merged.** The version in `main`'s `Cargo.toml` is above
   the highest tag: `git ls-remote --tags "https://github.com/$R" 'v*'`
4. **No lock is waiting for something.** `git ls-remote "https://github.com/$R" refs/heads/release-in-progress`
   prints nothing, or a lock whose release is finished. A lock normally outlives its release: the
   next dispatch deletes it once `main` is past that version (3). Its commit message names its run
   (`release lock: run <id>`). If that run is still going or failed, see "When it fails". Don't delete
   the branch yourself unless `RELEASING.md` says to.

## A normal release

Merging never publishes. Someone starts the workflow by hand, from `main`:

```bash
gh workflow run release.yml -R tinkworks/<repo>
```

Starting or re-running it needs Actions write, which a Claude Code cloud session doesn't have, and
the App broker must not list a release workflow (`traveling-mode.md`). There, report that the
release is ready and stop.

The workflow then:

1. **Picks the commit.** It waits up to 45 minutes for the tip's CI run. It refuses a commit more than
   10 commits or 24 hours behind the tip, unless given `-f override=<reason>`. `-f require=<full SHA>`
   makes it refuse a release without that commit.
2. **Takes the lock**, the branch `release-in-progress`, and checks the version again.
3. **Builds** the archives and packages the crates, then pushes the tag `v<version>`. Never tag by hand.
4. **Creates the GitHub release, then publishes to crates.io** through trusted publishing: no token is
   stored.
5. **Opens the bump pull request** (`release-bump`), which raises `main`'s version. Merge it: the next
   release refuses until then.

`main` always carries the next version. A pull request that breaks something callers rely on raises
the middle number itself. [release-plan](https://github.com/tinkworks/release-plan) makes the
decisions, at the version pinned in `ci/tools.txt`.

Afterwards, check that crates.io has the version of every crate, and that the GitHub release has its
archives and a `.sha256` file for each.

## When it fails

- **Before the tag:** nothing is out and the workflow removes its lock. Fix the cause and start again.
- **After the tag:** the lock stays and the same release must be finished:
  `gh run rerun <id> --failed -R tinkworks/<repo>`. Versions already on crates.io are skipped, so this
  is safe. Dispatching again does the same re-run and then refuses, so dispatch once more for the next
  release. A run older than 30 days can't be re-run: `RELEASING.md` says what to finish by hand.
- **A bad version:** it can't be replaced and its tag never moves. Release a fixed one. The owner may
  yank the bad one.

## A new crate

Trusted publishing can't create a crate, so the owner publishes the first version by hand. The
repository is set up first ("Setting up a new tool" in `RELEASING.md`).

1. Check that the name is free on crates.io.
2. Dispatch the release. In the template's workflow it makes the tag and the GitHub release, and only
   warns about crates.io.
3. Publish the tagged commit with a token that may only publish new crates and expires in a day.
   Revoke it afterwards.
4. On crates.io, add the trusted publisher to each crate: the repository, `release.yml`, the
   environment `crates-io`. Then require trusted publishing for all new versions.

crates.io allows 5 new crates at once, then about one every 10 minutes; its 429 answer names the time
to continue. A 403 "authentication failed" can come from an old token in `~/.cargo/credentials.toml`.
