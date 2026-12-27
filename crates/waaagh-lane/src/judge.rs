//! The lane rules, applied to a command the reader read.

mod find;
mod places;
mod tools;

#[cfg(test)]
mod tests;

pub(crate) use places::{CLAUDE_OWN, PLAIN_BELOW_HOME};
pub use places::{Places, edit, reasons};

use crate::path;
use crate::shell::{self, Cmd, Piece, RedirKind, Scope, Script, Word};
use std::collections::HashMap;

/// How far `sh -c` and `eval` scripts are followed.
const MAX_SCRIPTS: usize = 4;
/// Directories a command may run in, past which the working directory counts as unknown.
const MAX_CWDS: usize = 8;

/// What a rule's finding means for the call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Weight {
    /// Never allowed.
    Deny,
    /// A lane may not; the owner decides in their own session.
    Lane,
    /// The owner decides, in a lane too.
    Ask,
    /// Code nobody can see before it runs: a lane may not, the owner decides.
    Code,
    /// Not read, so not judged: a lane may not; in the owner's session it runs under the guard.
    Unread,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Finding {
    /// The rule's stable id, as in `lane-safety.md`.
    pub rule: &'static str,
    pub weight: Weight,
    pub text: String,
    /// The path written or deleted, links resolved, when the finding is about one.
    pub path: Option<String>,
}

/// The answer for a call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    /// No rule objects: the permission mode decides.
    Pass,
    /// Runs under the guard's profile, and the permission mode decides.
    Guard(Vec<Finding>),
    Ask(Vec<Finding>),
    Deny(Vec<Finding>),
}

/// Judges `text`, a Bash call's command run in `cwd`.
pub fn judge(text: &str, cwd: &str, places: &Places) -> Verdict {
    // The guard's own line, sent again by the agent (auto mode may ask it to): the command inside counts.
    if let Some(inner) = in_guard(text) {
        return match judge(&inner, cwd, places) {
            Verdict::Guard(_) => Verdict::Pass,
            v => v,
        };
    }
    let mut j = Judge { places, findings: Vec::new(), scripts: 0, git_env: false };
    j.script(text, vec![cwd.to_owned()]);
    verdict(j.findings, text, places)
}

/// `CMD` when `text` is `waaagh lane guard 'CMD'` and nothing else.
fn in_guard(text: &str) -> Option<String> {
    let script = shell::read(text);
    let [cmd] = script.cmds.as_slice() else { return None };
    if !script.unread.is_empty()
        || cmd.background
        || cmd.piped_in
        || cmd.piped_out
        || !(cmd.scope.is_empty() && cmd.redirects.is_empty() && cmd.assigns.is_empty())
    {
        return None;
    }
    let words: Option<Vec<String>> = cmd.words.iter().map(Word::literal).collect();
    match words?.as_slice() {
        [waaagh, lane, guard, inner]
            if waaagh.rsplit('/').next() == Some("waaagh") && lane == "lane" && guard == "guard" && inner.len() < text.len() =>
        {
            Some(inner.clone())
        }
        _ => None,
    }
}

fn verdict(findings: Vec<Finding>, text: &str, places: &Places) -> Verdict {
    if findings.is_empty() {
        return Verdict::Pass;
    }
    let any = |w: &[Weight]| findings.iter().any(|f| w.contains(&f.weight));
    let pick = |w: &[Weight]| findings.iter().filter(|f| w.contains(&f.weight)).cloned().collect::<Vec<_>>();
    if any(&[Weight::Deny]) {
        return Verdict::Deny(pick(&[Weight::Deny]));
    }
    // A subagent has nobody to answer an ask.
    if places.agent {
        return Verdict::Deny(findings);
    }
    if places.known_lane && any(&[Weight::Lane, Weight::Code, Weight::Unread]) {
        return Verdict::Deny(pick(&[Weight::Lane, Weight::Code, Weight::Unread]));
    }
    if any(&[Weight::Lane, Weight::Ask, Weight::Code]) || !guardable(text) {
        return Verdict::Ask(findings);
    }
    Verdict::Guard(findings)
}

/// The guard contains deletions, not these: a line that names one of them and could not be read is
/// the owner's to look at. The last ones start a sandbox of their own, which cannot nest.
fn guardable(text: &str) -> bool {
    let t = text.to_lowercase();
    ![
        "kill-server",
        "emu kill",
        "simctl",
        "simulator",
        "osascript",
        "--stop",
        "curl",
        "wget",
        "sandbox-exec",
        "xcodebuild",
        "swift build",
        "swift test",
        "swift run",
        "bazel",
    ]
    .iter()
    .any(|w| t.contains(w))
}

/// A word's value as far as it is known.
#[derive(Debug, Clone, Default)]
pub(crate) struct Val {
    /// The one text it surely is.
    text: Option<String>,
    /// `text` holds a glob the shell expands.
    glob: bool,
    /// As written, for a message.
    show: String,
    /// It holds the output of a process search (`pgrep`).
    search: bool,
    /// It is `$!`: a process this command started.
    own_pid: bool,
    /// It holds a command's output or a file the shell makes from one.
    output: bool,
    quoted: bool,
    /// Written out in the command: no variable or substitution in it.
    literal: bool,
    /// What follows its last `/` when that part is written out: `$S/run.sh` runs `run.sh`.
    tail: Option<String>,
    /// It is `$(cat FILE)` for this file.
    cat: Option<String>,
    /// It is `$(NAME ...)`, the output of this one command, which runs no other.
    runs: Option<String>,
    /// Unknown because the command sets a name the shell itself keeps, such as `$HOME`.
    moved: bool,
    /// It stands for everything below its folder: a match of `find`.
    deep: bool,
}

impl Val {
    fn known(text: &str) -> Val {
        Val { text: Some(text.to_owned()), show: text.to_owned(), quoted: true, literal: true, ..Val::default() }
    }
    fn is(&self, s: &str) -> bool {
        self.text.as_deref() == Some(s)
    }
    fn starts(&self, s: &str) -> bool {
        self.text.as_deref().is_some_and(|t| t.starts_with(s))
    }
}

/// Where and how a command runs.
#[derive(Debug, Clone, Default)]
pub(crate) struct At {
    /// The directories it may run in; none: unknown.
    cwds: Vec<String>,
    piped_in: bool,
    /// Its output, or its group's, goes to `/dev/null`.
    silent: bool,
    /// Only its errors do.
    errors_only: bool,
    background: bool,
    /// Its stdin when a heredoc or here-string gives it.
    stdin: Option<Val>,
    /// At the top level and alone on its pipe.
    top: bool,
    /// Only `cd` and commands that read ran before it.
    reads_before: bool,
}

pub(crate) struct Judge<'a> {
    pub(crate) places: &'a Places,
    pub(crate) findings: Vec<Finding>,
    scripts: usize,
    /// The script being read was given a `GIT_*` variable.
    git_env: bool,
}

/// The names a script sets, looked at once for the whole of it: a loop runs its body again.
#[derive(Default)]
struct Names {
    /// How often a name is set.
    count: HashMap<String, usize>,
    /// A setter whose names are not known: no name is.
    blind: bool,
}

impl Names {
    fn of(script: &Script) -> Names {
        let mut n = Names::default();
        let add = |n: &mut Names, name: &str, times: usize| {
            let c = n.count.entry(name.to_owned()).or_default();
            *c = c.saturating_add(times);
        };
        for s in &script.sets {
            add(&mut n, s, 2);
            n.blind |= s == shell::ANY_NAME;
        }
        let programs = programs(script);
        for c in &script.cmds {
            // `X=1 cmd` sets X for cmd only.
            if c.words.is_empty() {
                for (name, _) in &c.assigns {
                    add(&mut n, name, 1);
                }
            }
            if let Some((name, _)) = &c.loop_var {
                add(&mut n, name, 2);
            }
            let texts: Vec<Option<String>> = c.words.iter().map(Word::literal).collect();
            // `$TOOL args` runs what TOOL was set to; by a path it is a program, which sets nothing here.
            let word = |i: usize| {
                texts.get(i).cloned().flatten().or_else(|| {
                    let w = c.words.get(i)?;
                    if let Some(Piece::Var(name)) = w.only() { programs.get(name.as_str()).cloned() } else { program(&w.pieces) }
                })
            };
            let mut i = 0;
            while matches!(word(i).as_deref(), Some("command" | "builtin")) {
                i = i.saturating_add(1);
            }
            let rest = texts.iter().skip(i.saturating_add(1));
            match word(i).as_deref() {
                Some("export" | "declare" | "typeset" | "local" | "readonly" | "integer" | "float") => {
                    for (w, t) in c.words.iter().skip(i.saturating_add(1)).zip(rest) {
                        // `export X=$Y`: the name is known when the text up to = is.
                        let head = t.clone().or_else(|| match w.pieces.first() {
                            Some(Piece::Plain(p)) if p.contains('=') => Some(p.clone()),
                            _ => None,
                        });
                        match head {
                            // `declare -n R=X`: R is another name of X.
                            Some(h) if h.starts_with('-') => n.blind |= h.contains('n'),
                            // One assignment, as a command of its own would be; without = nothing is set.
                            Some(h) => {
                                if let Some((name, _)) = h.split_once('=') {
                                    add(&mut n, name.trim_end_matches('+'), 1);
                                }
                            }
                            None => n.blind = true,
                        }
                    }
                }
                Some("read" | "mapfile" | "readarray" | "getopts" | "unset" | "let" | "vared") => {
                    for t in rest {
                        match t {
                            Some(t) => {
                                for name in t.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_')) {
                                    add(&mut n, name, 2);
                                }
                            }
                            None => n.blind = true,
                        }
                    }
                }
                Some("printf" | "print") => {
                    // `printf "$F"`: the first word can be -v.
                    n.blind |= texts.get(i.saturating_add(1)).is_some_and(Option::is_none)
                        && !c.words.get(i.saturating_add(1)).is_some_and(|w| matches!(w.pieces.first(), Some(Piece::Plain(t) | Piece::Quoted(t)) if !t.is_empty() && !t.starts_with('-')));
                    let mut after = false;
                    for t in rest {
                        if after || t.as_deref().is_some_and(|t| t.starts_with("-v") && t.len() > 2) {
                            match t {
                                Some(t) => add(&mut n, t.trim_start_matches("-v"), 2),
                                None => n.blind = true,
                            }
                        }
                        after = t.as_deref() == Some("-v");
                    }
                }
                // A handler that runs between the commands that follow.
                Some("trap") => n.blind |= texts.iter().flatten().any(|t| matches!(t.as_str(), "DEBUG" | "ERR" | "ZERR" | "RETURN")),
                Some("zstyle" | "zformat" | "zregexparse") => n.blind = true,
                // Code of its own, in this shell.
                Some("source" | "." | "eval" | "zparseopts" | "emulate" | "setopt" | "set" | "shopt" | "enable" | "alias") => {
                    if word(i).as_deref() != Some("set")
                        || texts
                            .iter()
                            .skip(i.saturating_add(1))
                            .any(|t| !t.as_deref().is_some_and(|t| t.starts_with('-') || t == "pipefail"))
                    {
                        n.blind = true;
                    }
                }
                None if c.words.len() > i => n.blind |= c.words.len() > i.saturating_add(1),
                _ => {}
            }
        }
        n
    }
}

/// The program `pieces` name when a path to it is written out, whatever is before its last `/`.
fn program(pieces: &[Piece]) -> Option<String> {
    let (Piece::Plain(t) | Piece::Quoted(t)) = pieces.last()? else { return None };
    let name = t.rsplit_once('/').map(|(_, name)| name).filter(|n| !n.is_empty() && !n.contains(['*', '?', '[', '{']))?;
    Some(format!("/{name}"))
}

/// The variables set once in `script` to a program: what each runs as a command, a path to it as
/// `/NAME`, which is no builtin's name.
fn programs(script: &Script) -> HashMap<&str, String> {
    let mut out: HashMap<&str, Option<String>> = HashMap::new();
    for c in script.cmds.iter().filter(|c| c.words.is_empty()) {
        for (name, value) in &c.assigns {
            let runs =
                value.as_ref().and_then(|w| program(&w.pieces).or_else(|| w.literal().filter(|t| !t.is_empty() && !t.contains(' '))));
            out.entry(name).and_modify(|v| *v = None).or_insert(runs);
        }
    }
    out.into_iter().filter_map(|(k, v)| Some((k, v?))).collect()
}

/// Names the shell itself gives a value, whatever a script sets them to.
const SPECIAL: &[&str] = &[
    "BASH_COMMAND",
    "CDPATH",
    "COLUMNS",
    "DIRSTACK",
    "EPOCHREALTIME",
    "EPOCHSECONDS",
    "FPATH",
    "FUNCNAME",
    "GROUPS",
    "HISTCMD",
    "LINENO",
    "LINES",
    "MANPATH",
    "MATCH",
    "MBEGIN",
    "MEND",
    "MODULE_PATH",
    "OLDPWD",
    "OPTARG",
    "OPTIND",
    "PATH",
    "PIPESTATUS",
    "PPID",
    "RANDOM",
    "REPLY",
    "SECONDS",
    "SRANDOM",
    "UID",
    "_",
    "argv",
    "cdpath",
    "fpath",
    "manpath",
    "match",
    "mbegin",
    "mend",
    "module_path",
    "path",
    "pipestatus",
    "status",
];

/// A name's value, from where it was set on.
struct Var {
    val: Val,
    scope: Vec<Scope>,
}

struct Run<'s> {
    script: &'s Script,
    names: Names,
    vars: HashMap<String, Var>,
    /// Set before the script, to anything: `$X` of the calling shell.
    cwds: Vec<String>,
    /// The scopes entered, each with the directories at its start.
    stack: Vec<(Scope, Vec<String>)>,
    list: usize,
    /// The directories before a `cd` of this list that may not have happened.
    before_cd: Option<Vec<String>>,
    /// What `pushd` left, for `popd`.
    pushed: Vec<Vec<String>>,
    reads_only: bool,
}

impl Judge<'_> {
    pub(crate) fn find(&mut self, rule: &'static str, weight: Weight, text: impl Into<String>) {
        self.find_at(rule, weight, text, None);
    }

    pub(crate) fn find_at(&mut self, rule: &'static str, weight: Weight, text: impl Into<String>, path: Option<&str>) {
        let f = Finding { rule, weight, text: text.into(), path: path.map(str::to_owned) };
        if !self.findings.contains(&f) {
            self.findings.push(f);
        }
    }

    /// Reads and judges a script.
    pub(crate) fn script(&mut self, text: &str, cwds: Vec<String>) {
        if self.scripts >= MAX_SCRIPTS {
            self.find("ls-nest-deep", Weight::Unread, "scripts nested too deep to follow");
            return;
        }
        self.scripts = self.scripts.saturating_add(1);
        let script = shell::read(text);
        for what in &script.unread {
            self.find("ls-subst", Weight::Unread, format!("the command holds {what}, which the hook does not read"));
        }
        let mut run = Run {
            names: Names::of(&script),
            script: &script,
            vars: HashMap::new(),
            cwds,
            stack: Vec::new(),
            list: 0,
            before_cd: None,
            pushed: Vec::new(),
            reads_only: true,
        };
        for cmd in &script.cmds {
            self.step(&mut run, cmd);
        }
        self.scripts = self.scripts.saturating_sub(1);
    }

    fn step(&mut self, run: &mut Run<'_>, cmd: &Cmd) {
        run.enter(cmd);
        if let Some((name, words)) = &cmd.loop_var {
            let search = words.iter().any(|w| run.value(w, self.places).search);
            run.vars.insert(name.clone(), Var { val: Val { search, output: true, ..Val::default() }, scope: cmd.scope.clone() });
            return;
        }
        let mut at = At {
            cwds: run.cwds.clone(),
            piped_in: cmd.piped_in,
            background: cmd.background,
            top: cmd.scope.is_empty() && !cmd.piped_in && !cmd.piped_out,
            reads_before: run.reads_only && !cmd.after_or && !cmd.piped_out,
            stdin: cmd.herestring.as_ref().map(|w| run.value(w, self.places)),
            ..At::default()
        };
        if let Some(doc) = cmd.heredoc.and_then(|h| run.script.heredocs.get(h)) {
            at.stdin = Some(Val { text: doc.literal.then(|| doc.text.clone()), show: "a heredoc".to_owned(), ..Val::default() });
        }
        let mut nulls = Vec::new();
        for r in &cmd.redirects {
            let target = run.value(&r.target, self.places);
            match r.kind {
                RedirKind::Write if target.is("/dev/null") => nulls.push(r.fd),
                RedirKind::Write => {
                    run.reads_only = false;
                    self.write(&target, &at, "redirect");
                }
                RedirKind::Read if at.stdin.is_none() && target.output => at.stdin = Some(target),
                RedirKind::Read | RedirKind::Dup => {}
            }
        }
        at.silent = !nulls.is_empty();
        at.errors_only = nulls == [Some(2)] && cmd.redirects.len() == 1;
        if cmd.words.is_empty() {
            if at.silent {
                self.silenced_group(run, cmd);
            }
            for (name, value) in &cmd.assigns {
                run.assign(name, value.as_ref(), cmd, self.places);
            }
            return;
        }
        for (name, _) in &cmd.assigns {
            if name.starts_with("GIT_") {
                run.names.count.insert(name.clone(), 1);
            }
        }
        let vals = run.values(&cmd.words, self.places);
        self.shell_builtin(run, cmd, &vals);
        let git_env = self.git_env || run.names.blind || run.names.count.keys().any(|n| n.starts_with("GIT_"));
        self.command(&vals, &at, git_env);
        if !tools::reads(&vals) {
            run.reads_only = false;
        }
    }

    /// `{ rm x; } >/dev/null`: the commands of the group just closed are silenced with it.
    fn silenced_group(&mut self, run: &Run<'_>, closer: &Cmd) {
        let depth = closer.scope.len();
        let hit = run.script.cmds.iter().filter(|c| c.scope.len() > depth && c.list < closer.list.saturating_add(1)).any(|c| {
            c.words.first().and_then(Word::literal).is_some_and(|w| matches!(w.rsplit('/').next(), Some("rm" | "kill" | "rmdir")))
        });
        if hit {
            self.find("ls-silenced", Weight::Ask, "silenced destructive command (a group sent to /dev/null): let its output show");
        }
    }

    /// `cd` and `export`, which change what later commands mean.
    fn shell_builtin(&mut self, run: &mut Run<'_>, cmd: &Cmd, vals: &[Val]) {
        let vals = match vals {
            [first, rest @ ..] if first.is("command") || first.is("builtin") => rest,
            v => v,
        };
        let Some(name) = vals.first().and_then(|v| v.text.as_deref()) else { return };
        match name {
            "cd" | "chdir" => {
                let physical = vals.iter().skip(1).any(|v| v.is("-P"));
                let targets: Vec<&Val> =
                    vals.iter().skip(1).filter(|v| !(v.starts("-") && v.text.as_deref().is_some_and(|t| t.len() > 1))).collect();
                match targets.as_slice() {
                    // `cd OLD NEW` is a replacement in zsh and an error in bash.
                    [_, _, ..] => run.cd(cmd, Some(&Val::default()), physical, self.places),
                    t => run.cd(cmd, t.first().copied(), physical, self.places),
                }
            }
            "pushd" => match vals.get(1..) {
                Some([dir]) if !dir.starts("-") && !dir.starts("+") => {
                    run.pushed.push(run.cwds.clone());
                    run.cd(cmd, Some(dir), false, self.places);
                }
                _ => {
                    run.pushed.clear();
                    run.cwds.clear();
                }
            },
            "popd" => {
                let back = run.pushed.pop().filter(|_| vals.len() == 1 && cmd.scope.is_empty() && !cmd.piped_in && !cmd.piped_out);
                match (back, run.cwds.clone()) {
                    // After a `pushd` that failed it goes nowhere or further back.
                    (Some(b), now) => {
                        run.cwds = b;
                        if run.pushed.is_empty() { run.either(now) } else { run.cwds.clear() }
                    }
                    (None, _) => run.cwds.clear(),
                }
            }
            "export" | "declare" | "typeset" | "readonly" | "local" => {
                for w in cmd.words.iter().skip(1) {
                    if let Some(Piece::Plain(p)) = w.pieces.first()
                        && let Some((name, rest)) = p.split_once('=')
                    {
                        let mut value = Word::default();
                        if !rest.is_empty() {
                            value.pieces.push(Piece::Plain(rest.to_owned()));
                        }
                        value.pieces.extend(w.pieces.iter().skip(1).cloned());
                        run.assign(name, Some(&value), cmd, self.places);
                    }
                }
            }
            _ => {}
        }
    }
}

impl Run<'_> {
    /// Moves to `cmd`: leaves the lists and groups it is not in, enters the ones it is.
    fn enter(&mut self, cmd: &Cmd) {
        if cmd.list != self.list {
            self.list = cmd.list;
            if let Some(before) = self.before_cd.take() {
                self.either(before);
            }
        }
        let common = self.stack.iter().zip(&cmd.scope).take_while(|((a, _), b)| a == *b).count();
        while self.stack.len() > common {
            if let Some((scope, before)) = self.stack.pop() {
                // A subshell's `cd` ends with it; a loop's or condition's may not have happened.
                if scope.sub { self.cwds = before } else { self.either(before) }
            }
        }
        for s in cmd.scope.iter().skip(common) {
            self.stack.push((*s, self.cwds.clone()));
        }
    }

    /// The working directory may also be one of `others`.
    fn either(&mut self, others: Vec<String>) {
        if self.cwds.is_empty() || others.is_empty() {
            self.cwds.clear();
            return;
        }
        for o in others {
            if !self.cwds.contains(&o) {
                self.cwds.push(o);
            }
        }
        if self.cwds.len() > MAX_CWDS {
            self.cwds.clear();
        }
    }

    fn cd(&mut self, cmd: &Cmd, target: Option<&Val>, physical: bool, places: &Places) {
        let before = self.cwds.clone();
        let text = match target {
            None if self.names.blind || self.names.count.contains_key("HOME") => self.lookup("HOME", places).text,
            None => Some(places.home.clone()),
            Some(v) if v.glob || v.is("-") || v.is("") => None,
            Some(v) => v.text.clone(),
        };
        let relative = text.as_deref().is_some_and(|t| !t.starts_with('/'));
        // CDPATH sends a relative cd elsewhere, and a loop repeats it.
        let lost = text.is_none()
            || self.names.count.contains_key("CDPATH")
            || (relative && (places.cdpath || cmd.scope.iter().any(|s| !s.sub)))
            || cmd.piped_in
            || cmd.piped_out;
        self.cwds = match text {
            Some(t) if !lost && t.starts_with('/') => {
                let to = if physical { path::walk(&t, "/").and_then(|p| path::real(&p)) } else { Some(path::norm(&t, "/")) };
                to.into_iter().collect()
            }
            Some(t) if !lost => {
                let to =
                    before.iter().map(|b| if physical { path::walk(&t, b).and_then(|p| path::real(&p)) } else { Some(path::norm(&t, b)) });
                to.collect::<Option<Vec<_>>>().unwrap_or_default()
            }
            _ => Vec::new(),
        };
        self.cwds.dedup();
        // The commands joined by `&&` run only if it worked; those of the next list run anyway.
        let sure = !cmd.cond && !self.cwds.is_empty() && self.cwds.iter().all(|c| std::path::Path::new(c).is_dir());
        if !sure {
            self.before_cd = Some(self.before_cd.take().unwrap_or(before));
        }
    }

    fn assign(&mut self, name: &str, value: Option<&Word>, cmd: &Cmd, places: &Places) {
        // A value counts when the name is set once in the whole script, where it surely runs.
        let once = self.names.count.get(name) == Some(&1) && !self.names.blind;
        let sure = !cmd.cond && !cmd.piped_in && !cmd.piped_out && !cmd.background;
        let mut val = value.map_or_else(Val::default, |w| self.value(w, places));
        if !once || !sure {
            val.text = None;
            val.own_pid = false;
        }
        self.vars.insert(name.to_owned(), Var { val, scope: cmd.scope.clone() });
    }

    fn lookup(&self, name: &str, places: &Places) -> Val {
        if SPECIAL.contains(&name) {
            return Val { moved: self.names.count.contains_key(name), ..Val::default() };
        }
        if let Some(v) = self.vars.get(name) {
            let here = self.stack.iter().map(|(s, _)| *s);
            // Outside the subshell that set it, it has another value.
            if v.scope.iter().copied().filter(|s| s.sub).all(|s| here.clone().any(|h| h == s)) {
                return v.val.clone();
            }
            return Val { search: v.val.search, output: v.val.output, ..Val::default() };
        }
        if self.names.blind || self.names.count.contains_key(name) {
            return Val::default();
        }
        let text = match name {
            "HOME" => Some(places.home.clone()),
            "PWD" => match self.cwds.as_slice() {
                [one] => Some(one.clone()),
                _ => None,
            },
            "TMPDIR" => places.tmpdir.clone(),
            _ => None,
        };
        Val { text, ..Val::default() }
    }

    /// The words of a command, brace expansions written out.
    fn values(&self, words: &[Word], places: &Places) -> Vec<Val> {
        let mut out = Vec::new();
        for w in words {
            match (word_braced(w), brace_text(w)) {
                (false, _) => {
                    let v = self.value(w, places);
                    // An unquoted value with spaces is several words in bash and one in zsh: both are
                    // judged. As a command's name the whole of it is no program.
                    let name = out.is_empty();
                    let many = !v.quoted && w.pieces.iter().any(|p| matches!(p, Piece::Var(_)));
                    if many && self.names.count.contains_key("IFS") {
                        out.push(Val { text: None, ..v });
                        continue;
                    }
                    if let Some(t) = v.text.as_deref().filter(|t| many && t.contains(char::is_whitespace)) {
                        out.extend(t.split_whitespace().map(Val::known));
                        if name {
                            continue;
                        }
                    }
                    out.push(v);
                }
                (true, Some(text)) => match braces(&text) {
                    Some(all) => out.extend(all.into_iter().map(|t| self.value(&brace_word(&t), places))),
                    None => out.push(Val { show: w.show(), ..Val::default() }),
                },
                // A variable beside the braces.
                _ => out.push(Val { show: w.show(), ..Val::default() }),
            }
        }
        out
    }

    fn value(&self, word: &Word, places: &Places) -> Val {
        let mut val = Val { show: word.show(), literal: word.literal().is_some(), ..Val::default() };
        if let Some(Piece::Plain(t) | Piece::Quoted(t)) = word.pieces.last() {
            val.tail = t.rsplit_once('/').map(|(_, name)| name.to_owned());
        }
        let mut text = Some(String::new());
        let mut add = |t: Option<&str>| match (t, text.as_mut()) {
            (Some(t), Some(s)) => s.push_str(t),
            _ => text = None,
        };
        for (i, p) in word.pieces.iter().enumerate() {
            match p {
                Piece::Plain(t) => {
                    val.glob |= t.contains(['*', '?', '[']);
                    if i == 0 && t.starts_with('~') {
                        let rest = t.trim_start_matches('~');
                        let whole = word.pieces.len() == 1 || !rest.is_empty();
                        let known = t.len() == rest.len().saturating_add(1)
                            && (rest.is_empty() || rest.starts_with('/'))
                            && whole
                            && !self.names.blind;
                        if known {
                            let home = self.lookup("HOME", places);
                            val.moved |= home.text.is_none();
                            add(home.text.as_deref());
                            add(Some(rest));
                        } else {
                            add(None);
                        }
                    } else if has_brace(t) {
                        add(None);
                    } else {
                        add(Some(t));
                    }
                }
                Piece::Quoted(t) => {
                    val.quoted = true;
                    add(Some(t));
                }
                Piece::Var(n) => {
                    let v = self.lookup(n, places);
                    val.moved |= v.moved;
                    if word.only().is_some() && self.names.count.get(n) == Some(&1) {
                        val.tail.clone_from(&v.tail);
                    }
                    val.search |= v.search;
                    val.output |= v.output;
                    val.own_pid |=
                        v.own_pid && word.pieces.iter().all(|p| matches!(p, Piece::Var(_)) || *p == Piece::Quoted(String::new()));
                    // The shell acts on these in an unquoted value: bash splits and globs it.
                    val.glob |= v.text.as_deref().is_some_and(|t| t.contains(['*', '?', '[']));
                    add(v.text.as_deref());
                }
                Piece::Special(c) => {
                    val.own_pid |= *c == '!' && word.only().is_some();
                    add(None);
                }
                Piece::Sub { from, to } => {
                    val.output = true;
                    let inner = self.script.cmds.get(*from..*to).unwrap_or_default();
                    if let ([one], Some(_)) = (inner, word.only()) {
                        // `$(mise exec -- ./gen.sh)` prints what gen.sh does.
                        let words: Option<Vec<String>> = one.words.iter().map(Word::literal).collect();
                        val.runs = words
                            .filter(|w| !w.iter().any(|t| matches!(t.as_str(), "exec" | "x" | "run" | "--")))
                            .and_then(|w| w.into_iter().next());
                        val.cat = match (one.words.as_slice(), one.redirects.as_slice()) {
                            ([cat, file], []) if cat.literal().as_deref() == Some("cat") => self.value(file, places).text,
                            ([], [r]) if r.kind == RedirKind::Read => self.value(&r.target, places).text,
                            _ => None,
                        };
                    }
                    val.search |= inner.iter().any(|c| {
                        c.words
                            .first()
                            .and_then(Word::literal)
                            .is_some_and(|w| matches!(w.rsplit('/').next(), Some("pgrep" | "pidof" | "lsof" | "ps")))
                            || c.words.iter().any(|w| self.value_searches(w))
                    });
                    add(None);
                }
                Piece::ProcSub => {
                    val.output = true;
                    add(None);
                }
                Piece::Unknown => add(None),
            }
        }
        val.text = text;
        val
    }

    fn value_searches(&self, w: &Word) -> bool {
        w.pieces.iter().any(|p| matches!(p, Piece::Var(n) if self.vars.get(n).is_some_and(|v| v.val.search)))
    }
}

/// Quoted letters that would mean something unquoted, while a word's braces are written out.
const QUOTED: &[(char, char)] = &[
    ('{', '\u{E000}'),
    ('}', '\u{E001}'),
    (',', '\u{E002}'),
    ('*', '\u{E003}'),
    ('?', '\u{E004}'),
    ('[', '\u{E005}'),
    ('~', '\u{E006}'),
    ('.', '\u{E007}'),
];

/// `w` as one text, its quoted letters set apart; `None` when a part of it is not known.
fn brace_text(w: &Word) -> Option<String> {
    let mut out = String::new();
    for p in &w.pieces {
        match p {
            Piece::Plain(t) => out.push_str(t),
            Piece::Quoted(t) => out.extend(t.chars().map(|c| QUOTED.iter().find(|(q, _)| *q == c).map_or(c, |(_, m)| *m))),
            _ => return None,
        }
    }
    Some(out)
}

/// The word a text of [`brace_text`] is.
fn brace_word(t: &str) -> Word {
    let mut pieces: Vec<Piece> = Vec::new();
    for c in t.chars() {
        match (QUOTED.iter().find(|(_, m)| *m == c), pieces.last_mut()) {
            (Some((q, _)), _) => pieces.push(Piece::Quoted(q.to_string())),
            (None, Some(Piece::Plain(last))) => last.push(c),
            (None, _) => pieces.push(Piece::Plain(c.to_string())),
        }
    }
    Word { pieces }
}

/// The shell expands braces in `w`, which quoted parts and variables may lie between.
fn word_braced(w: &Word) -> bool {
    let plain: String = w.pieces.iter().map(|p| if let Piece::Plain(t) = p { t.as_str() } else { "\u{E000}" }).collect();
    has_brace(&plain)
}

/// An unquoted text the shell expands as braces: `{a,b}` or `{1..3}`.
fn has_brace(t: &str) -> bool {
    t.contains('{') && t.contains('}') && (t.contains(',') || t.contains("..")) && !t.starts_with("{}")
}

/// The words of a brace expansion; `None` for a range, one too large, or one not surely read.
fn braces(t: &str) -> Option<Vec<String>> {
    let mut done = vec![String::new()];
    let mut rest = t;
    while let Some(open) = rest.find('{') {
        let (before, after) = (rest.get(..open)?, rest.get(open.checked_add(1)?..)?);
        let close = after.find('}')?;
        let inner = after.get(..close)?;
        if inner.contains('{') || !inner.contains(',') || before.contains('}') {
            return None;
        }
        let mut next = Vec::new();
        for d in &done {
            for alt in inner.split(',') {
                next.push(format!("{d}{before}{alt}"));
            }
        }
        if next.len() > 100 {
            return None;
        }
        done = next;
        rest = after.get(close.checked_add(1)?..)?;
    }
    if rest.contains('}') {
        return None;
    }
    Some(done.into_iter().map(|d| d + rest).collect())
}
