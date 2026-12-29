# CI

The service's CI is three jobs in one workflow, `ci.yml`, for pull requests and pushes to main. The
plugin's shell engine has its own workflows (`test.yml`, `lint.yml`, `models.yml` and others). One Rust job
compiles the workspace once; more of them would each compile it again.

| Job | What |
| --- | --- |
| `check` | rustfmt, clippy (default and all features), docs, every test, the data-layer tests on Postgres 17 and Valkey 8 |
| `policy` | what compiles nothing: workflows, shell scripts, spelling, links, `unsafe`, `repo-rules.toml`, `Cargo.lock` (lock-rules), `cargo deny` (with RustSec advisories), `cargo shear`, tlala on the TLA+ specs |
| `ci` | red if either failed, was cancelled or was skipped. The one check to require, beside the plugin's `scripts` |

`deploy.yml` adds one job after CI passes on main ([hosting.md](hosting.md)).

The repository is public, so CI runs strangers' code. It has a read-only token and no secret, and
only a push to main writes a cache.

A pull request runs only the steps its files can affect. One list says which files need which
check: `ci-verdict.toml`, read by the pinned [ci-verdict](https://github.com/tinkworks/ci-verdict)
(`scripts/ci/verdict.sh`). `scripts/ci/changes.sh` asks it (`ci-verdict plan`, and `ci-verdict kani`
for the crates whose Kani harnesses a push or a dispatch runs) as the first step of `check`,
`policy` and test.yml's `plan`, so a docs-only change still reports green. The checks are `rust`
(`check`), `scripts` (the plugin's suites), `tla` and `loom`. A file no rule covers, or a change
to `ci-verdict.toml`, runs every check. If the plan can't be made (no download, a bad config),
`changes.sh` says so in a warning and runs everything. Main runs everything.

`scripts` is required, so the job always starts, waits for `plan`, `selftest` and `checks`, and passes
when they were skipped because the plan said so. The self-test is split over shards, one job each
(`selftest N`): `plan` deals the suites by the seconds each took in the last runs on main, averaged (saved in
the Actions cache by `scripts`, else `dev/test-timings.tsv`), so the split stays even as suites grow,
and `scripts` fails when a suite has no passing row in any shard's timings. `coverage.yml` splits the
same way (`dev/coverage-plan.sh`, `dev/shard.sh`). Besides
the plugin's own files, its suites read `README.md`, `docs/formal-verification*.md`,
`.claude/settings.json`, `.mcp.json`, the plugin manifests, `testdata/` and some workflows: those
are in its list too.

`ci` runs `ci-verdict gate` through `scripts/ci/gate.sh`: red if a job it needs failed or was
cancelled, and, which `gate` leaves out, if one was skipped (no job here has an `if:` that may skip
it). On a push it lists the merges the run covers. `ci.yml` also runs on `merge_group`, and `policy`
runs `ci-verdict workflows`, which fails when the required check `ci` could stop reporting (a
filtered trigger, a missing `needs:`, an `if:` that skips it). The action that installs ci-verdict
for those two is pinned at the release's commit, and `ci/tools.txt` has the same version for the
plan. `test.yml`'s `scripts` is a required check too and doesn't run on `merge_group` yet.

`waaagh-classify` reads the same file with ci-verdict as a library. Its tests fail when a tracked
file has no rule, a file with loom tests doesn't plan `loom`, or a Rust test reads a file whose
change would skip that test. Pushes to main coalesce: while a run goes, the newest push waits and
replaces an older waiting one.

## What was cut

The template runs these; waaagh doesn't. The right column is how to do it by hand.

| Cut | Why | By hand |
| --- | --- | --- |
| `Release`, `Changelog`, the `semver` job | nothing is published | |
| `Template`, `Strip` | they test the template itself | |
| `Hosts` (macOS, Windows), `i686`, cross-target clippy | waaagh runs on x86_64 Linux only | `scripts/cross-clippy.sh <target>` |
| `Web` and the browser tests | there is no web app | |
| `integration` on Postgres 15, 16 and 18 | Neon runs one major; `check` has 17 | `WAAAGH_TEST_DATABASE_URL=... cargo t` |
| `features` (each feature alone) | two feature sets are built: the default and all | |
| `coverage` | a second full build | `make coverage` |
| `build` | the deploy builds the image | `make docker-dev` |
| `Properties` (nightly) | nobody watches a nightly run here yet | `make props`, `scripts/verify.sh tla-all` |
| `Stress` (weekly) | the same | `make stress` |
| `Reads` (strace after each merge) | a second test run | `waaagh-classify trace --help` |
| `Audit` (daily) | `cargo deny` checks advisories on every run, and Dependabot alerts cover the quiet days | `cargo deny check advisories` |
| `Devup` | tests the local compose stack | `waaagh devup up` |
| `Interaction limits` | it needs a token with admin rights | the repository's Settings, Moderation options |
| Kani | no crate has harnesses, and no job would run them | `scripts/verify.sh kani` |
| Self-hosted runners | waaagh has none | |

With `--features postgres` and no `WAAAGH_TEST_DATABASE_URL`, the `*_on_test_backend` tests and the
`PgStore` contract suite run against an embedded pgmem server, so `cargo nextest run -p waaagh
--features postgres --test e2e` exercises the real SQL without Docker. pgmem is a model, not
Postgres: `check`, which sets the URL, still runs them on Postgres 17. A check pgmem can't pass is
skipped on pgmem only, citing its pgmem issue; none is skipped today. TLS to Postgres stays on a real
server.

## Main is red

The `ci` job's summary lists the merges the run covers. Run the failed step locally at each one,
then fix forward on a branch. A red main deploys nothing.

## Caches

`check` gets its code, the pinned toolchain and the dependencies from
[tinkworks/ci-setup](https://github.com/tinkworks/ci-setup), in two steps: the code first, then, if
the plan says `rust`, both caches at the same time. Its last step, `ci-setup/save`, saves what was
missed, only from a push to main and never from a failed run; `trim` leaves the workspace's own
crates out. The toolchain's key is `rust-toolchain.toml`; the dependencies' is that, `Cargo.lock`,
every `Cargo.toml` and `.cargo/config.toml`, and the runner's image. `ci-setup services` starts
Postgres and Valkey (user, password and database `rb`).

What Bazel fetches, about 700 MB, is saved from pushes to main too, by `bazel.yml` ([bazel.md](bazel.md)).

## A broken target dir

An odd build failure is often a broken cache, not broken code. `scripts/ci/recover.sh <command>`
runs a cargo step, matches a failure's stderr against the table, applies that row's fix once, says
what it did, and retries once. Locally: `scripts/ci/recover.sh cargo clippy --all-targets`.

| Signature | Fix | Retry |
| --- | --- | --- |
| `E0460` "found possibly newer version of crate", `E0786` invalid metadata | `cargo clean -p` each crate named | once |
| an ICE or panic mentioning `rustc_incremental` or the dep graph | delete every profile's `incremental/` | once |
| `E0463` can't find crate for `core`/`std` | none: `rustup target add <triple>` is missing | never |
| rustdoc "invalid template", a `trait.impl` file, or a failure to modify `doc/` | delete the `doc` directories | once |
| "No space left on device" | prune every `incremental/` | only if that freed space |
| "Blocking waiting for file lock" | none: report who holds the lock | never |

Anything else, an ordinary compile error or a failing test, fails as it would have.

## Tool versions

Every tool CI installs is pinned in `ci/tools.txt`, which `make tools` uses too, but for lock-rules
and repo-rules: the pinned commit of ci-setup names their versions. Bump by editing the line. Actions are
pinned by commit; Dependabot proposes updates.
