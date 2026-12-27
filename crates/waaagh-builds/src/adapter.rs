//! Adapters (docs/build-scheduler.md, section 3): from a command's `argv` its tool, kind, serial key,
//! defaults and the environment that caps it. Milestone 1: cargo, nextest, make and generic.
//!
//! Caps go in the environment, on every grant, never in `argv`: lanes run `just`, hooks and `sh -c`,
//! and a flag reaches only the outermost command. Every grant exports every variable of [`grant_env`].

use std::collections::BTreeMap;

use crate::protocol::{GrantId, Kind, Tool};

/// What an adapter read from a command, before the request's own fields override it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Plan {
    pub tool: Tool,
    pub kind: Kind,
    /// The fewest cores the build may start with.
    pub cores_min: u32,
    /// The memory peak assumed before the key has history: a setting, not a measurement.
    pub mem_default_mb: u64,
    /// Two grants with the same serial key never overlap.
    pub serial_key: Option<String>,
    /// Whether the grant gets a jobserver FIFO.
    pub jobserver: bool,
}

/// What the adapter needs besides `argv`, read by the caller: this crate does no I/O.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Context<'a> {
    /// The command's working directory.
    pub cwd: &'a str,
    /// The workspace root, if the caller found it (`cargo metadata` or a walk up); else `cwd`.
    pub workspace: Option<&'a str>,
    /// `CARGO_TARGET_DIR` in the command's environment.
    pub env_target_dir: Option<&'a str>,
    /// `build.target-dir` from `.cargo/config.toml`, if the caller read one.
    pub config_target_dir: Option<&'a str>,
}

/// The most the default `cores_min` of cargo, nextest and make is: `ORCHESTRATE_CARGO_MIN_JOBS`'s.
pub const CARGO_CORES_MIN: u32 = 4;

/// The most a default `cores_min` may be on a host of `cpus` cores: an eighth of them, at least 1 and
/// at most [`CARGO_CORES_MIN`]. With 4 on a host of 4, any outside load kept every cargo build out.
pub fn default_cores_min(cpus: u32) -> u32 {
    (cpus / 8).clamp(1, CARGO_CORES_MIN)
}

/// The `cores_max` of a request that names none: a quarter of the host's cores, at least 2 (1 on a
/// host of 1). Most builds use one or two, and what one build holds the others wait for.
pub fn default_cores_max(cpus: u32) -> u32 {
    (cpus / 4).max(2).min(cpus.max(1))
}

/// cargo's memory default before history, in MB.
pub const CARGO_MEM_MB: u64 = 4096;
/// Every other tool's memory default before history, in MB.
pub const OTHER_MEM_MB: u64 = 2048;

fn base(arg: &str) -> &str {
    arg.rsplit('/').next().unwrap_or(arg)
}

/// cargo's global flags that take a value as the next word.
const CARGO_VALUE_FLAGS: &[&str] = &["--color", "--config", "--explain", "-C", "-Z"];

/// The words of a cargo command after `cargo`, `+toolchain` and its global flags.
fn cargo_rest(argv: &[String]) -> &[String] {
    let mut i = 1;
    while let Some(a) = argv.get(i) {
        if a.starts_with('+') {
            i += 1;
        } else if CARGO_VALUE_FLAGS.contains(&a.as_str()) {
            i += 2;
        } else if a.starts_with('-') {
            i += 1;
        } else {
            break;
        }
    }
    argv.get(i..).unwrap_or(&[])
}

/// The value of `--flag X` or `--flag=X` before any `--`.
fn flag_value<'a>(argv: &'a [String], flag: &str) -> Option<&'a str> {
    let mut it = argv.iter().take_while(|a| a.as_str() != "--");
    while let Some(a) = it.next() {
        if a == flag {
            return it.next().map(String::as_str);
        }
        if let Some(v) = a.strip_prefix(flag).and_then(|r| r.strip_prefix('=')) {
            return Some(v);
        }
    }
    None
}

fn join(dir: &str, path: &str) -> String {
    if path.starts_with('/') { path.to_owned() } else { format!("{}/{path}", dir.trim_end_matches('/')) }
}

/// The target dir of a cargo command: `--target-dir`, `CARGO_TARGET_DIR`, `.cargo/config.toml`, else
/// `<workspace>/target`.
pub fn cargo_target_dir(argv: &[String], cx: &Context<'_>) -> String {
    let root = cx.workspace.unwrap_or(cx.cwd);
    if let Some(d) = flag_value(argv, "--target-dir") {
        return join(cx.cwd, d);
    }
    if let Some(d) = cx.env_target_dir.filter(|d| !d.is_empty()) {
        return join(cx.cwd, d);
    }
    if let Some(d) = cx.config_target_dir.filter(|d| !d.is_empty()) {
        return join(root, d);
    }
    join(root, "target")
}

fn cargo_kind(sub: &str) -> Option<Kind> {
    Some(match sub {
        "check" | "c" => Kind::Check,
        "build" | "b" => Kind::Build,
        "clippy" | "lint" => Kind::Lint,
        "doc" | "d" => Kind::Doc,
        "test" | "t" => Kind::Test,
        "bench" => Kind::Bench,
        _ => return None,
    })
}

/// The plan for `argv` run in `cx`. An empty `argv` is generic.
pub fn plan(argv: &[String], cx: &Context<'_>) -> Plan {
    let generic =
        Plan { tool: Tool::Generic, kind: Kind::Other, cores_min: 1, mem_default_mb: OTHER_MEM_MB, serial_key: None, jobserver: false };
    let Some(prog) = argv.first().map(|a| base(a)) else { return generic };
    match prog {
        "cargo" => {
            let rest = cargo_rest(argv);
            let sub = rest.first().map_or("", String::as_str);
            let (tool, kind) = if sub == "nextest" {
                (Tool::Nextest, Kind::Test)
            } else if let Some(kind) = cargo_kind(sub) {
                (Tool::Cargo, kind)
            } else {
                // fmt, metadata, tree and the rest build nothing.
                (Tool::Cargo, Kind::Other)
            };
            let builds = kind != Kind::Other;
            Plan {
                tool,
                kind,
                cores_min: if builds { CARGO_CORES_MIN } else { 1 },
                mem_default_mb: if builds { CARGO_MEM_MB } else { OTHER_MEM_MB },
                serial_key: builds.then(|| cargo_target_dir(argv, cx)),
                jobserver: builds,
            }
        }
        "cargo-nextest" => Plan {
            tool: Tool::Nextest,
            kind: Kind::Test,
            cores_min: CARGO_CORES_MIN,
            mem_default_mb: CARGO_MEM_MB,
            serial_key: Some(cargo_target_dir(argv, cx)),
            jobserver: true,
        },
        "make" | "gmake" => Plan {
            tool: Tool::Make,
            kind: Kind::Build,
            cores_min: CARGO_CORES_MIN,
            mem_default_mb: OTHER_MEM_MB,
            serial_key: Some(flag_value(argv, "-C").map_or_else(|| cx.cwd.to_owned(), |d| join(cx.cwd, d))),
            jobserver: true,
        },
        _ => generic,
    }
}

/// The environment of a grant of `cores` cores: every variable of the adapter table, whatever the
/// tool, so a cargo call three levels down inside a `just test` grant is bounded too.
///
/// With a jobserver FIFO, `MAKEFLAGS` and `CARGO_MAKEFLAGS` name it in GNU make's `fifo:` form.
pub fn grant_env(id: &GrantId, cores: u32, jobserver: Option<&str>) -> BTreeMap<String, String> {
    let n = cores.max(1).to_string();
    let makeflags = match jobserver {
        Some(path) => format!("-j{n} --jobserver-auth=fifo:{path}"),
        None => format!("-j{n}"),
    };
    let mut env = BTreeMap::new();
    env.insert("CARGO_BUILD_JOBS".to_owned(), n.clone());
    env.insert("CARGO_MAKEFLAGS".to_owned(), makeflags.clone());
    env.insert("MAKEFLAGS".to_owned(), makeflags);
    env.insert("NEXTEST_TEST_THREADS".to_owned(), n.clone());
    env.insert("RUST_TEST_THREADS".to_owned(), n.clone());
    env.insert("WAAAGH_BUILD_CORES".to_owned(), n);
    env.insert("WAAAGH_BUILD_GRANT".to_owned(), id.to_string());
    env
}

/// The `nice` every grant starts at, as the scripts' slots do today.
pub const NICE: i32 = 5;

/// Flags whose value is part of what is built, kept in the key with it.
const KEYED_VALUE_FLAGS: &[&str] =
    &["--bench", "--bin", "--cargo-profile", "--example", "--features", "--package", "--profile", "--target", "--test", "-E", "-F", "-p"];

/// The key's `argv` part: paths and test filters removed (section 4, History), so two runs of the
/// same command in two worktrees, or with two filters, learn together. A shell's or an interpreter's
/// command keeps its script's file name or its code's hash, so two different ones don't (waaagh#871). What
/// only starts another command, as `timeout 600` does, isn't in the key.
pub fn key_argv(argv: &[String]) -> Vec<String> {
    let argv = crate::script::launched(argv);
    let Some(prog) = argv.first().map(|a| base(a)) else { return Vec::new() };
    let script = crate::script::named(prog, argv);
    let is_script = script.is_some();
    let (mut out, done) = script.unwrap_or_else(|| (vec![prog.to_owned()], 1));
    let mut seen_sub = false;
    let mut skip_value = false;
    let mut keep_value = false;
    for a in argv.iter().skip(done) {
        if a == "--" {
            break;
        }
        if skip_value {
            skip_value = false;
            continue;
        }
        if keep_value {
            keep_value = false;
            if !a.contains('/') {
                out.push(a.clone());
            }
            continue;
        }
        if a.starts_with('-') {
            // A script's word after an option may be its value, a token say: only one before any stays.
            seen_sub |= is_script;
            let name = a.split('=').next().unwrap_or(a);
            if ["--target-dir", "--manifest-path", "-C", "--config"].contains(&name) {
                // A path follows, or is joined with `=`: keep the flag, drop the path.
                skip_value = !a.contains('=');
                out.push(name.to_owned());
            } else if !a.contains('/') {
                keep_value = KEYED_VALUE_FLAGS.contains(&a.as_str());
                out.push(a.clone());
            }
            continue;
        }
        if a.contains('/') || a.starts_with('.') {
            continue;
        }
        // The subcommand and its own subcommand (`nextest run`) stay; later words are filters.
        if !seen_sub || (out.last().is_some_and(|l| l == "nextest") && a == "run") {
            out.push(a.clone());
            seen_sub = true;
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn v(s: &str) -> Vec<String> {
        s.split_whitespace().map(str::to_owned).collect()
    }

    fn cx() -> Context<'static> {
        Context { cwd: "/w/a", ..Context::default() }
    }

    #[test]
    fn cargo_kind_skips_the_toolchain_and_global_flags() {
        for (cmd, kind) in [
            ("cargo +nightly --locked check --all-targets", Kind::Check),
            ("/x/bin/cargo -Z unstable-options build", Kind::Build),
            ("cargo --config a=1 clippy --all-targets", Kind::Lint),
            ("cargo c", Kind::Check),
            ("cargo test -p x", Kind::Test),
            ("cargo doc", Kind::Doc),
        ] {
            let p = plan(&v(cmd), &cx());
            assert_eq!((p.tool, p.kind, p.jobserver, p.cores_min), (Tool::Cargo, kind, true, 4), "{cmd}");
        }
        let p = plan(&v("cargo nextest run"), &cx());
        assert_eq!((p.tool, p.kind), (Tool::Nextest, Kind::Test));
        let p = plan(&v("cargo fmt --all"), &cx());
        assert_eq!((p.kind, p.serial_key, p.jobserver, p.cores_min), (Kind::Other, None, false, 1));
    }

    #[test]
    fn the_target_dir_comes_from_the_flag_then_the_env_then_the_config_then_the_workspace() {
        let argv = v("cargo build --target-dir t2");
        assert_eq!(cargo_target_dir(&argv, &Context { env_target_dir: Some("/e"), ..cx() }), "/w/a/t2");
        assert_eq!(cargo_target_dir(&v("cargo build --target-dir=/abs"), &cx()), "/abs");
        let build = v("cargo build");
        assert_eq!(cargo_target_dir(&build, &Context { env_target_dir: Some("/e"), config_target_dir: Some("c"), ..cx() }), "/e");
        assert_eq!(cargo_target_dir(&build, &Context { workspace: Some("/w"), config_target_dir: Some("c"), ..cx() }), "/w/c");
        assert_eq!(cargo_target_dir(&build, &Context { workspace: Some("/w"), ..cx() }), "/w/target");
        // A `--target-dir` after `--` belongs to the program, not to cargo.
        assert_eq!(cargo_target_dir(&v("cargo run -- --target-dir x"), &cx()), "/w/a/target");
    }

    #[test]
    fn make_and_generic() {
        let p = plan(&v("make -C sub all"), &cx());
        assert_eq!((p.tool, p.serial_key.as_deref(), p.jobserver), (Tool::Make, Some("/w/a/sub"), true));
        let p = plan(&v("just test"), &cx());
        assert_eq!((p.tool, p.kind, p.cores_min, p.serial_key, p.jobserver), (Tool::Generic, Kind::Other, 1, None, false));
        assert_eq!(plan(&[], &cx()).tool, Tool::Generic);
    }

    #[test]
    fn every_grant_exports_every_cap() {
        let id = GrantId::new("a", 1);
        let env = grant_env(&id, 6, Some("/s/js/a-1"));
        assert_eq!(env["MAKEFLAGS"], "-j6 --jobserver-auth=fifo:/s/js/a-1");
        assert_eq!(env["CARGO_MAKEFLAGS"], env["MAKEFLAGS"]);
        for k in ["CARGO_BUILD_JOBS", "NEXTEST_TEST_THREADS", "RUST_TEST_THREADS", "WAAAGH_BUILD_CORES"] {
            assert_eq!(env[k], "6", "{k}");
        }
        assert_eq!(env["WAAAGH_BUILD_GRANT"], "a-1");
        assert_eq!(grant_env(&id, 2, None)["MAKEFLAGS"], "-j2");
    }

    #[test]
    fn the_key_drops_paths_and_filters() {
        assert_eq!(key_argv(&v("/u/bin/cargo test -p waaagh-core retry -- --nocapture")), v("cargo test -p waaagh-core"));
        assert_eq!(key_argv(&v("cargo nextest run --target-dir /a/t some::test")), v("cargo nextest run --target-dir"));
        assert_eq!(key_argv(&v("cargo build --manifest-path=/a/Cargo.toml --release")), v("cargo build --manifest-path --release"));
        assert_eq!(key_argv(&v("cargo build ./x")), v("cargo build"));
    }

    #[test]
    fn defaults_are_an_eighth_to_a_quarter_of_the_host() {
        let got = [1, 2, 4, 8, 10, 16, 64].map(|c| (default_cores_min(c), default_cores_max(c)));
        assert_eq!(got, [(1, 1), (1, 2), (1, 2), (1, 2), (1, 2), (2, 4), (4, 16)]);
    }
}
