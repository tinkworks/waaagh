# Working with mek and the tinkworks tools

Read this first in a session on a `tinkworks/*` repository, then that repository's `AGENTS.md`. Each
tool's own docs, linked below, say how to use it. This page holds only what they don't say, or what a
session gets wrong without it. Checked on 2026-12-26 against each README at the version in the table.
When a tool has moved on, its README wins: fix this page in the same pull request.

## mek

[mek](https://github.com/tinkworks/mek) is the CI service (checked at 55421e3; it has no release).

- **The pipeline** is `mek/pull-request.js`. mek runs it on the files as they would be after the merge, and
  only for pull requests into the default branch. For a fork it runs the target branch's file.
- **One check.** mek posts `mek` on the commit: the verdict, with each job and its reason in the summary. A
  job has a check of its own only where the pipeline asks for one
  ([`report`](https://github.com/tinkworks/mek/blob/main/docs/design.md#a-jobs-own-answer-report)).
- **Serving a repository** takes two things: its name in mek's Actions variable `MEK_GITHUB_REPOSITORIES`,
  which counts from the next deploy on, and the GitHub App installed on it
  ([hosting.md](https://github.com/tinkworks/mek/blob/main/docs/hosting.md#switching-it-on)). Setting the
  variable replaces the whole list and several sessions edit it: read it again right before you write it.
  `new-tool.sh connect` does that; the whole way for a new repository is [new-tool.md](new-tool.md).
- **A merge to mek's `main` deploys**, once CI passes there; a red main deploys nothing. After a merge, check
  the Deploy run of your commit, or of a newer one that has it. Read its summary too: without a Fly token the
  run is green and deployed nothing.
- **Reuse.** A passed job is reused when its inputs are the same, for the functions whose inputs mek can name
  (its README lists them). An input nobody named means an old answer for new files, so a review of a
  pipeline or of a new function asks first: what does this job read?
- **Why is it red?** Ask mek before GitHub. `mek run why RUN` gives the first error of a red Actions run, and
  `mek mcp` offers the same commands as tools. They read GitHub's runs, not mek's own jobs: for a red `mek`
  check use `mek-check.sh why` in this skill's `scripts/`, which also works without mek installed.

## Tools

| Tool | Checked at | What a session needs to know |
|---|---|---|
| [ci-verdict](https://github.com/tinkworks/ci-verdict) | v0.5.0 | Decides which jobs a change needs and gives the one required verdict. Pin the action to a full commit id. Exit 2 means "can't decide". |
| [lock-rules](https://github.com/tinkworks/lock-rules) | v0.5.5 | Says what a change did to `Cargo.lock`. Exit 2 means "can't tell": with `--deny-toml`, run `cargo deny` for the answer. |
| [nagz](https://github.com/tinkworks/nagz) | v0.1.0, and `main` at c222eae | Fast lints that are meant to replace clippy. Not complete, so clippy still runs beside it. The release and `main` differ: on `main` every lint is off until the root `Cargo.toml` turns it on. Exit 4 means "something wasn't checked". |
| [one-unit](https://github.com/tinkworks/one-unit) | v0.3.7 | Runs one test, or with `affected <base>` tests the crates a change touches and lints them and those that depend on them. Exit 125 means "can't tell". |
| [pgmem](https://github.com/tinkworks/pgmem) | v0.2.3 | Postgres in memory, for tests. It is a model: code that passes on pgmem and fails on Postgres has a bug, so run the same tests on a real server too. |
| [pgmig](https://github.com/tinkworks/pgmig) | v0.2.1 | Schema migrations from plain SQL, planned in pgmem. `--shadow <url>` plans in a real, empty Postgres instead. |
| [release-plan](https://github.com/tinkworks/release-plan) | v0.5.0 | Decides what a release may publish. Exit 0 also covers `refuse` and `wait`: read the output, not only the code. Exit 2 means "can't decide". A crate's first version goes to crates.io by hand. |
| [repo-rules](https://github.com/tinkworks/repo-rules) | v0.5.3 | Checks a repository's written rules (`repo-rules.toml`). Exit 2 means "can't check". |
| [rust-build](https://github.com/tinkworks/rust-build) | `main` at 79d1d6e | The template new tools start from. Fix a shared problem there first; the copies take it with `scripts/template/update.sh`. |
| [spectra](https://github.com/tinkworks/spectra) | v0.3.2 | Says what loads the machine (`spectra load`). Which question goes to which command: [host-load.md](host-load.md). |

## What went wrong, as rules

- **"Can't tell" is never a pass.** Most blocking review findings in these tools were a check that reported
  success for something it had not looked at. A brief for a checker names its exit codes, and what it does
  when it can't read something.
- **Write the whole rule before the code.** Fixing one example at a time left a bug beside the last fix,
  review after review. An allow-list ended that where a deny-list did not.
- **Version constants.** Parallel pull requests that raise the same cache version merge one at a time. List the
  constant in `<state dir>/version-constants` ([SKILL.md](SKILL.md), "Campaign state").
- **Numbers in descriptions.** Reviews often found a wrong count or timing. Say when, where and with which
  command it was measured, and whether the machine was busy.
- **Busy machines.** Only builds and tests go through a build slot ([host-load.md](host-load.md)). Comparison
  and fuzz programs run outside the slots, so they can overload a machine whose slots look free: ask
  `host-load.sh` before you start one.
- **Other sessions.** Before you start on a file, ask which session owns it. Several sessions and cloud workers
  change mek at once.
