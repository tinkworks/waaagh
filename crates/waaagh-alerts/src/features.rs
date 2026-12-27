//! A question as a record under the schema `shell_alert`.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::LazyLock;
use tot_core::record::{Record, Schema, Value};
use waaagh_lane::judge::{Finding, Places};

/// The rules a model may not quiet: they ask about something that cannot be seen or undone, and the
/// owner decided to be asked (tinkworks/waaagh#638, #704).
pub const ALWAYS_ASKED: &[&str] =
    &["ls-backgrounded", "ls-eval-subst", "ls-silenced", "ls-stdin-pipe", "ls-stdin-procsub", "ls-xargs-code"];

const RULES: &[&str] = &[
    "ls-backgrounded",
    "ls-cmd-expansion",
    "ls-delete-outside",
    "ls-gradle-stop",
    "ls-rm-lane-root",
    "ls-rm-var",
    "ls-silenced",
    "ls-write-outside",
    "other",
];
const TOOLS: &[&str] =
    &["cp", "find", "git", "gradle", "kill", "ln", "mv", "redirect", "rm", "rsync", "sed", "shell", "tee", "touch", "xargs", "other"];
/// Where the most serious path is, the mildest first.
const PLACES: &[&str] =
    &["none", "temp", "worktree", "cache", "plain", "outside", "other_checkout", "own_repo", "claude", "hidden", "library", "system"];

/// The schema, version 1. tot refuses a model trained on another one.
///
/// # Panics
/// Never: a test reads it.
pub static SCHEMA: LazyLock<Schema> = LazyLock::new(|| {
    let list = |v: &[&str]| format!("[{}]", v.iter().map(|w| format!("\"{w}\"")).collect::<Vec<_>>().join(","));
    let category = |name: &str, values: &[&str], default: &str| {
        format!(r#"{{"name":"{name}","type":"category","values":{},"encoding":"one_hot","default":"{default}"}}"#, list(values))
    };
    let number = |name: &str| format!(r#"{{"name":"{name}","type":"number","default":0.0}}"#);
    let flag = |name: &str| format!(r#"{{"name":"{name}","type":"bool","default":false}}"#);
    let fields = [
        category("rule", RULES, "other"),
        category("tool", TOOLS, "other"),
        category("place", PLACES, "none"),
        number("findings"),
        number("commands"),
        number("log_bytes"),
        number("approved_before"),
        number("refused_before"),
        flag("recursive"),
        flag("glob"),
        flag("unread"),
        flag("exists"),
        flag("in_worktree"),
    ];
    let text = format!(r#"{{"name":"shell_alert","version":1,"fields":[{}]}}"#, fields.join(","));
    Schema::parse(&text).unwrap_or_else(|e| panic!("the shell_alert schema: {e:?}"))
});

/// How often questions like this one were answered yes and no before.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Before {
    pub approved: u32,
    pub refused: u32,
}

/// Past answers by [`kind_of`] a question.
pub type History = BTreeMap<String, Before>;

/// A question's facts.
#[derive(Debug, Clone, PartialEq)]
pub struct Alert {
    pub record: Record,
    /// The rule, tool and place: what "a question like this one" means.
    pub kind: String,
}

/// The facts of a question about `command`: `findings` are the rules that object to it, the first one
/// the main one. `history` holds the answers given before it.
pub fn alert(command: &str, findings: &[Finding], places: &Places, history: &History) -> Alert {
    let main = findings.iter().max_by_key(|f| (place_rank(f, places), ALWAYS_ASKED.contains(&f.rule)));
    let rule = main.map_or("other", |f| known(RULES, f.rule));
    let tool = main.map_or("other", |f| tool(&f.text));
    let place = main.map_or("none", |f| place(f, places));
    let kind = format!("{rule} {tool} {place}");
    let before = history.get(&kind).copied().unwrap_or_default();
    let script = waaagh_lane::shell::read(command);
    let number = |v: f64| Value::number(v).unwrap_or(Value::Bool(false));
    let count = |n: u32| number(f64::from(n).ln_1p());
    let small = |n: usize| u32::try_from(n).unwrap_or(u32::MAX);
    let record = Record::new()
        .with("rule", Value::Category(rule.to_owned()))
        .with("tool", Value::Category(tool.to_owned()))
        .with("place", Value::Category(place.to_owned()))
        .with("findings", number(f64::from(small(findings.len()))))
        .with("commands", count(small(script.cmds.len())))
        .with("log_bytes", count(small(command.len())))
        .with("approved_before", count(before.approved))
        .with("refused_before", count(before.refused))
        .with("recursive", Value::Bool(findings.iter().any(|f| f.text.starts_with("rm -r") || f.text.starts_with("find -delete"))))
        .with("glob", Value::Bool(findings.iter().any(|f| f.text.split(": ").next().is_some_and(|t| t.contains(['*', '?'])))))
        .with("unread", Value::Bool(!script.unread.is_empty()))
        .with("exists", Value::Bool(main.and_then(|f| f.path.as_deref()).is_some_and(|p| Path::new(p).exists())))
        .with("in_worktree", Value::Bool(places.lane.is_some()));
    Alert { record, kind }
}

fn known<'a>(values: &[&'a str], v: &str) -> &'a str {
    values.iter().find(|x| **x == v).copied().unwrap_or("other")
}

/// The tool a finding's text starts with.
fn tool(text: &str) -> &'static str {
    let first = text.split([' ', ':']).next().unwrap_or_default();
    match first {
        "backgrounded" | "silenced" => text.split_once('(').map_or("other", |(_, t)| tool(t)),
        "sh" | "bash" | "zsh" | "eval" | "source" => "shell",
        "install" => "cp",
        "rmdir" | "unlink" | "shred" => "rm",
        "perl" => "sed",
        t => known(TOOLS, t),
    }
}

fn place_rank(f: &Finding, places: &Places) -> usize {
    let p = place(f, places);
    PLACES.iter().position(|x| *x == p).unwrap_or_default()
}

fn place(f: &Finding, places: &Places) -> &'static str {
    let Some(p) = f.path.as_deref() else { return "none" };
    let inside = |root: &str| waaagh_lane::path::inside(p, root);
    let in_real = |root: &String| waaagh_lane::path::real(root).is_some_and(|r| inside(&r));
    if places.lane.as_ref().is_some_and(in_real) {
        return "worktree";
    }
    if places.allowed.iter().any(in_real) {
        return "temp";
    }
    let home = &places.home;
    if !inside(home) {
        let system =
            ["/Applications", "/System", "/Library", "/usr", "/bin", "/sbin", "/etc", "/opt", "/private/etc"].iter().any(|r| inside(r));
        return if system { "system" } else { "outside" };
    }
    let rest = p.get(home.len()..).unwrap_or_default().trim_start_matches('/');
    match rest.split('/').next().unwrap_or_default() {
        ".cache" => "cache",
        ".claude" => "claude",
        "Library" if rest.starts_with("Library/Caches") || rest.starts_with("Library/Logs") => "cache",
        "Library" => "library",
        d if d.starts_with('.') => "hidden",
        _ => {
            let own = places.common_dir.as_deref().and_then(Path::parent).and_then(Path::to_str).is_some_and(inside);
            let checkout = Path::new(p).ancestors().take_while(|a| *a != Path::new(home)).any(|a| a.join(".git").exists());
            if own {
                "own_repo"
            } else if checkout {
                "other_checkout"
            } else {
                "plain"
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use waaagh_lane::judge::{Verdict, judge};

    fn places() -> Places {
        Places { home: "/h/u".into(), lane: Some("/h/u/wt".into()), allowed: vec!["/t".into()], ..Places::default() }
    }

    fn facts(cmd: &str) -> Alert {
        let findings = match judge(cmd, "/h/u/wt", &places()) {
            Verdict::Pass => Vec::new(),
            Verdict::Guard(f) | Verdict::Ask(f) | Verdict::Deny(f) => f,
        };
        alert(cmd, &findings, &places(), &History::new())
    }

    #[test]
    fn a_question_is_named_by_rule_tool_and_place() {
        for (cmd, kind) in [
            ("rm -rf /h/u/other/x", "ls-delete-outside rm plain"),
            ("echo x > /h/u/.zshrc", "ls-write-outside redirect hidden"),
            ("cp a /usr/local/x", "ls-write-outside cp system"),
            ("rm -rf \"$X\"", "ls-rm-var rm none"),
            ("kill \"$P\" 2>/dev/null", "ls-silenced kill none"),
            ("ls", "other other none"),
        ] {
            assert_eq!(facts(cmd).kind, kind, "{cmd}");
        }
    }

    /// The most serious place names a command that touches several.
    #[test]
    fn the_worst_place_counts() {
        assert_eq!(facts("rm -rf /h/u/other/x; rm -rf /h/u/.config/x").kind, "ls-delete-outside rm hidden");
    }

    #[test]
    fn every_record_fits_the_schema_and_holds_no_text_of_the_command() {
        for cmd in ["rm -rf /h/u/hush-hush", "x | xargs -I{} mv {} /h/u/hush-hush", "\u{0}", "", "((", "eval \"$(hush-hush)\""] {
            let a = facts(cmd);
            assert_eq!(SCHEMA.check(&a.record), Ok(()), "{cmd}");
            assert!(!format!("{a:?}").contains("hush"), "{a:?}");
        }
    }
}
