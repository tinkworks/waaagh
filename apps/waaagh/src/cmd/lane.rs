//! `waaagh lane`: the `PreToolUse` hook and the deletion guard (skills/orchestrate/lane-safety.md).

use anyhow::{Context, bail};
use serde_json::{Value, json};
use std::io::{Read, Write};
use waaagh_lane::judge::{self, Finding, Places, Verdict};
use waaagh_lane::{guard, session};

const SANDBOX: &str = "/usr/bin/sandbox-exec";

#[derive(clap::Subcommand)]
pub(crate) enum Command {
    /// Judge the tool call in a `PreToolUse` payload on stdin. No output: no rule objects.
    Hook,
    /// Run a shell command under the guard: it deletes only in this worktree and the temp dirs.
    Guard {
        /// Print the sandbox profile instead.
        #[arg(long)]
        profile: bool,
        /// The command line, as one argument.
        #[arg(required_unless_present = "profile")]
        command: Option<String>,
    },
    /// Print a command you said yes to, once, for the shell that runs it.
    #[command(hide = true)]
    Take { name: String },
    /// Print the whole command of an open question.
    Show {
        /// The code in the question.
        name: String,
    },
    /// The hook's questions and your answers: export them for `tot train`, or mark one.
    #[command(subcommand)]
    Alerts(super::alerts::Command),
}

pub(crate) fn run(c: Command) -> anyhow::Result<()> {
    match c {
        Command::Hook => hook(),
        Command::Guard { profile, command } => run_guarded(profile, command),
        Command::Take { name } => {
            write!(std::io::stdout(), "{}", super::ask::take(&home()?, &name))?;
            Ok(())
        }
        Command::Show { name } => {
            writeln!(std::io::stdout(), "{}", super::ask::show(&home()?, &name)?)?;
            Ok(())
        }
        Command::Alerts(c) => super::alerts::run(c),
    }
}

pub(super) fn home() -> anyhow::Result<String> {
    env("HOME").filter(|h| h.starts_with('/')).context("HOME is not set")
}

pub(super) fn env(name: &str) -> Option<String> {
    std::env::var(name).ok()
}

fn hook() -> anyhow::Result<()> {
    if env("WAAAGH_LANE_SAFETY").as_deref() == Some("off") {
        return Ok(());
    }
    let mut text = String::new();
    std::io::stdin().read_to_string(&mut text)?;
    if text.trim().is_empty() {
        return Ok(());
    }
    let payload: Value = serde_json::from_str(&text).context("unreadable payload")?;
    if let Some(out) = answer(&payload)? {
        writeln!(std::io::stdout(), "{out}")?;
    }
    Ok(())
}

/// The hook's output for a payload; none lets the permission mode decide.
fn answer(payload: &Value) -> anyhow::Result<Option<Value>> {
    let field = |v: &Value, name: &str| v.get(name).and_then(Value::as_str).map(str::to_owned);
    let tool = field(payload, "tool_name").context("no tool_name in the payload")?;
    let input = payload.get("tool_input").cloned().unwrap_or(Value::Null);
    let cwd = match field(payload, "cwd").filter(|c| !c.is_empty()) {
        Some(c) => c,
        None => std::env::current_dir()?.to_str().context("the working directory is not UTF-8")?.to_owned(),
    };
    let agent = field(payload, "agent_id").is_some_and(|a| !a.is_empty());
    let places = session::places(&cwd, agent, &env);
    let verdict = match tool.as_str() {
        "Bash" => {
            let Some(command) = field(&input, "command").filter(|c| !c.is_empty()) else { return Ok(None) };
            let v = match judge::judge(&command, &cwd, &places) {
                // Nowhere to run it guarded: the owner decides.
                Verdict::Guard(f) if !can_guard() => Verdict::Ask(f),
                v => v,
            };
            // A model only ever speaks about a question to the owner.
            match v {
                Verdict::Ask(f) if !agent && !places.known_lane => {
                    let id = field(payload, "tool_use_id").unwrap_or_default();
                    let sentence = waaagh_lane::explain::sentence(&f, &places);
                    if super::alerts::consider(&id, &command, &sentence, &f, &places) { Verdict::Pass } else { Verdict::Ask(f) }
                }
                v => v,
            }
        }
        "Edit" | "Write" | "MultiEdit" | "NotebookEdit" => match field(&input, "file_path").or_else(|| field(&input, "notebook_path")) {
            Some(file) => judge::edit(&file, &cwd, &places),
            None => return Ok(None),
        },
        _ => return Ok(None),
    };
    log(&verdict, &places);
    let decide = |decision: &str, reason: String| json!({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": decision, "permissionDecisionReason": reason}});
    // One sentence for a person; `WAAAGH_LANE_EXPLAIN=full` keeps the command and adds the rules' words,
    // for the test tools.
    let question = |f: &[Finding]| {
        let s = waaagh_lane::explain::sentence(f, &places);
        if env("WAAAGH_LANE_EXPLAIN").as_deref() == Some("full") {
            return decide("ask", format!("{s} {}", judge::reasons(f)));
        }
        let id = field(payload, "tool_use_id").unwrap_or_default();
        let Some((shown, details)) = super::ask::shape(&input, &id, &s, &places.home) else { return decide("ask", s) };
        let mut out = decide("ask", details);
        if let Some(o) = out.get_mut("hookSpecificOutput").and_then(Value::as_object_mut) {
            o.insert("updatedInput".to_owned(), shown);
        }
        out
    };
    Ok(match verdict {
        Verdict::Pass => None,
        Verdict::Deny(f) => Some(decide("deny", format!("lane safety (lane-safety.md): {}", judge::reasons(&f)))),
        Verdict::Ask(f) => Some(question(&f)),
        Verdict::Guard(f) => Some(match guarded(&input) {
            Some(updated) => json!({"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "updatedInput": updated,
                "additionalContext": format!(
                    "lane safety could not read all of this command ({}), so it ran under the deletion guard: rm, mv and find delete only in this worktree and temp dirs, and a refused one says `Operation not permitted`. To delete elsewhere, name the literal path in a command of its own. A `cd` or variable set in it does not last.",
                    judge::reasons(&f)
                ),
            }}),
            None => question(&f),
        }),
    })
}

fn can_guard() -> bool {
    env("WAAAGH_LANE_GUARD").as_deref() != Some("off") && std::path::Path::new(SANDBOX).exists()
}

/// The tool input with its command run by `waaagh lane guard`.
fn guarded(input: &Value) -> Option<Value> {
    let me = std::env::current_exe().ok()?;
    let command = input.get("command")?.as_str()?;
    let mut out = input.clone();
    out.as_object_mut()?
        .insert("command".to_owned(), json!(format!("{} lane guard {}", guard::quote(me.to_str()?), guard::quote(command))));
    Some(out)
}

/// Where the hook keeps its records.
pub(super) fn folder(home: &str) -> String {
    let root = env("ORCHESTRATE_STATE_DIR").filter(|v| !v.is_empty()).unwrap_or_else(|| format!("{home}/.claude/orchestrate"));
    format!("{root}/lane-safety")
}

/// One line per call in the decision log, as `lane-safety.sh` writes it, without the command: it can
/// hold a secret. A log that cannot be written changes no decision.
fn log(verdict: &Verdict, places: &Places) {
    let file = match env("WAAAGH_LANE_SAFETY_LOG") {
        Some(v) if v == "off" => return,
        Some(v) if v.starts_with('/') => v,
        _ => {
            format!("{}/decisions.tsv", folder(&places.home))
        }
    };
    let (name, findings): (_, &[Finding]) = match verdict {
        Verdict::Pass => ("allow", &[]),
        Verdict::Guard(f) => ("guard", f),
        Verdict::Ask(f) => ("ask", f),
        Verdict::Deny(f) => ("deny", f),
    };
    let mut rules: Vec<&str> = findings.iter().map(|f| f.rule).collect();
    rules.dedup();
    let rules = if rules.is_empty() { "-".to_owned() } else { rules.join(",") };
    let lane = places.lane.as_deref().filter(|_| places.known_lane).unwrap_or("outside");
    let now = utc(std::time::UNIX_EPOCH.elapsed().map_or(0, |d| d.as_secs()));
    let _ = append(&file, &format!("{now}\t{name}\t{rules}\t{lane}\t-\t-\n"), 1 << 20);
}

/// Seconds since 1970 as `2026-12-27T08:00:00Z` (Hinnant's civil-from-days, for days since 1970).
pub(super) fn utc(secs: u64) -> String {
    let (days, day) = (secs / 86_400, secs % 86_400);
    let z = days + 719_468;
    let (era, doe) = (z / 146_097, z % 146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (d, m) = (doy - (153 * mp + 2) / 5 + 1, if mp < 10 { mp + 3 } else { mp - 9 });
    let y = yoe + era * 400 + u64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z", day / 3600, day % 3600 / 60, day % 60)
}

/// A directory only its owner can read.
pub(super) fn private_dir(dir: &std::path::Path) -> std::io::Result<()> {
    let mut make = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut make, 0o700);
    make.recursive(true).create(dir)
}

/// Adds a line to a private file. Past `max` bytes the file is set aside first, as `<file>.1`.
pub(super) fn append(file: &str, line: &str, max: u64) -> std::io::Result<()> {
    let path = std::path::Path::new(file);
    if let Some(d) = path.parent() {
        private_dir(d)?;
    }
    if std::fs::metadata(path).is_ok_and(|m| m.len() >= max) {
        std::fs::rename(path, format!("{file}.1"))?;
    }
    let mut open = std::fs::OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut open, 0o600);
    open.create(true).append(true).open(path)?.write_all(line.as_bytes())
}

fn run_guarded(print: bool, command: Option<String>) -> anyhow::Result<()> {
    let cwd = std::env::current_dir()?;
    let places = session::places(cwd.to_str().context("the working directory is not UTF-8")?, false, &env);
    let search: Vec<String> = env("PATH").unwrap_or_default().split(':').filter(|d| d.starts_with('/')).map(str::to_owned).collect();
    let profile = guard::profile(&places, &search).map_err(anyhow::Error::msg)?;
    let Some(command) = command.filter(|_| !print) else {
        write!(std::io::stdout(), "{profile}")?;
        return Ok(());
    };
    exec(&profile, &command)
}

#[cfg(unix)]
#[expect(clippy::disallowed_methods, reason = "running the caller's command is what this subcommand is for")]
fn exec(profile: &str, command: &str) -> anyhow::Result<()> {
    use std::os::unix::process::CommandExt;
    if !std::path::Path::new(SANDBOX).exists() {
        bail!("{SANDBOX} is missing: the guard needs macOS; nothing was run");
    }
    // The Bash tool runs the user's shell; another name than zsh or bash is not one it uses.
    let shell = env("SHELL").filter(|s| s.ends_with("/zsh") || s.ends_with("/bash")).unwrap_or_else(|| "/bin/zsh".to_owned());
    let e = std::process::Command::new(SANDBOX).args(["-p", profile, &shell, "-c", command]).exec();
    bail!("could not start {SANDBOX}: {e}; nothing was run")
}

#[cfg(not(unix))]
fn exec(_: &str, _: &str) -> anyhow::Result<()> {
    bail!("the guard needs macOS; nothing was run")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utc_matches_known_times() {
        assert_eq!(utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(utc(951_782_400), "2000-02-29T00:00:00Z");
        assert_eq!(utc(1_798_380_061), "2026-12-27T14:01:01Z");
    }
}
