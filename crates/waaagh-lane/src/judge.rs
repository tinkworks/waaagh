//! The lane rules, applied to a command the reader read.

mod find;
mod git;
mod input;
mod places;
mod tools;

#[cfg(test)]
mod tests;

pub(crate) use places::{CLAUDE_OWN, PLAIN_BELOW_HOME};
pub use places::{Places, edit, reasons};

use crate::path;
use crate::shell::{self, Cmd, Piece, RedirKind, Runs, Scope, Script, Word};
use std::collections::{HashMap, HashSet};

/// How far `sh -c` and `eval` scripts are followed.
const MAX_SCRIPTS: usize = 4;
/// Directories a command may run in, past which the working directory counts as unknown.
const MAX_CWDS: usize = 8;
/// Texts a word may have that are judged.
const MAX_GIVEN: usize = 32;
/// Of a word with braces, the texts judged: its variable's values times its words.
const MAX_BRACED: usize = 1024;
/// The longest text followed: `A=$A$A` doubles one each time.
const MAX_TEXT: usize = 1 << 20;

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
    let mut j = Judge {
        places,
        findings: Vec::new(),
        scripts: 0,
        outer: Outer::default(),
        guard_env: false,
        listed: false,
        listed_file: false,
        inherit: HashMap::new(),
        seen: HashSet::new(),
        git_made: None,
        aliases: Vec::new(),
        start: cwd.to_owned(),
    };
    j.script(text, vec![cwd.to_owned()]);
    verdict(j.findings, text, places)
}

/// A variable the deletion guard reads its places from, or that says which programs it runs.
fn guard_reads(name: &str) -> bool {
    name.starts_with("WAAAGH_")
        || name.starts_with("DYLD_")
        || matches!(name, "HOME" | "ORCHESTRATE_STATE_DIR" | "TMPDIR" | "ANDROID_HOME" | "ANDROID_SDK_ROOT" | "PATH" | "SHELL" | "CDPATH")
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
/// the owner's to look at. The last ones start a sandbox of their own, which cannot nest, nor can the
/// guard.
fn guardable(text: &str) -> bool {
    let t = text.to_lowercase();
    let word = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == '-';
    // The profile stops a signal from pkill and killall, not from kill, which is a shell's own too.
    if t.split(|c| !word(c)).any(|w| w == "kill") || t.split([';', '&', '|', '\n']).any(git_clean) {
        return false;
    }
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
        "lane guard",
        "/dev/disk",
        "/dev/rdisk",
    ]
    .iter()
    .any(|w| t.contains(w))
}

/// `line` runs `git clean`, which deletes with git's own code: the guard does not hold it.
fn git_clean(line: &str) -> bool {
    let mut words = line.split_whitespace().skip_while(|w| w.rsplit(|c: char| !c.is_ascii_alphanumeric()).next() != Some("git")).skip(1);
    while let Some(w) = words.next() {
        match w {
            "-c" | "--git-dir" | "--work-tree" | "--namespace" => {
                words.next();
            }
            w if w.starts_with('-') => {}
            w => return w.trim_matches(|c: char| !c.is_ascii_alphanumeric()) == "clean",
        }
    }
    false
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
    /// It is one of several names nobody wrote out: what `read` reads, an array's.
    many: bool,
    /// It holds `$PWD` after a `cd` that cannot be followed.
    lost: bool,
    /// It is what a file held, `$(cat FILE)`, also by way of a variable.
    kept: bool,
    /// It is `$(cat FILE)` for this file.
    cat: Option<String>,
    /// It is the output of this one command, written out: `$(brew shellenv)`.
    runs: Option<Vec<String>>,
    /// Unknown because the command sets a name the shell itself keeps, such as `$HOME`.
    moved: bool,
    /// It stands for everything below its folder: a match of `find`.
    deep: bool,
    /// Not known, and it can be several words.
    splits: bool,
    /// Not known, but these are texts it may have: its variable was given each of them.
    maybe: Vec<String>,
    /// It holds what the command reads from a list: a name `read` sets, or an item of `xargs`.
    input: bool,
    /// It starts with that.
    leads: bool,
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
    /// The working directory is not known since a `cd` to what a list named.
    lost_to_input: bool,
    git: git::Env,
}

/// What a script has from the command that runs it.
#[derive(Debug, Clone, Default)]
struct Outer {
    git: git::Env,
    /// Its stdin may be a pipe.
    fed: bool,
    /// Its stdin, when that is a heredoc, a here-string or a command's output.
    stdin: Option<Val>,
    /// As in [`At`].
    silent: bool,
    errors_only: bool,
}

pub(crate) struct Judge<'a> {
    pub(crate) places: &'a Places,
    pub(crate) findings: Vec<Finding>,
    scripts: usize,
    outer: Outer,
    /// The command sets a variable the guard reads.
    guard_env: bool,
    /// Variables a handler (`trap`) sees that hold a process this command started or recorded.
    inherit: HashMap<String, Var>,
    /// The command lists processes, and may write what it found to a file.
    listed: bool,
    listed_file: bool,
    /// What was judged as a text some variable may have, with where: once is enough.
    seen: HashSet<String>,
    /// The step that may have changed which work tree git uses.
    git_made: Option<String>,
    /// Each `git config alias.NAME VALUE` so far.
    aliases: Vec<(String, Val)>,
    /// The directory of the call.
    start: String,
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
    /// Every text a name was given so far.
    given: HashMap<String, Vec<String>>,
    /// The script lists processes for another command: what `read` reads may be one.
    search: bool,
    /// Set before the script, to anything: `$X` of the calling shell.
    cwds: Vec<String>,
    /// The scopes entered, each with the directories at its start.
    stack: Vec<(Scope, Vec<String>, Option<usize>)>,
    list: usize,
    /// Where the script changes directory.
    cds: Vec<usize>,
    /// The subshells that call a function of the script.
    callers: HashSet<usize>,
    /// The directories before a `cd` of this list that may not have happened.
    before_cd: Option<Vec<String>>,
    /// What `pushd` left, for `popd`.
    pushed: Vec<(Vec<String>, Option<usize>)>,
    reads_only: bool,
    /// How far below a folder that a list named the last `cd` went, when it is in one, and the one before.
    to_input: Option<usize>,
    was_input: Option<usize>,
    /// After `exec >/dev/null` or `exec <<E`: what the commands in these subshells have from it.
    exec: Option<(Vec<Scope>, Outer)>,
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
        self.listed |= script.cmds.iter().any(tools::lists);
        let names = Names::of(&script);
        self.guard_env |= names.blind || names.count.keys().any(|n| guard_reads(n));
        let calls = |c: &Cmd| tools::program(c).is_some_and(|n| script.functions.iter().any(|(f, _)| f.eq_ignore_ascii_case(&n)));
        let made = |c: &Cmd| {
            let part = |w: &Word| w.pieces.iter().any(|p| matches!(p, Piece::Sub { .. } | Piece::Part(_)));
            // `f() { echo $1 >g; }`: a function's operand.
            let given = |w: &Word| w.pieces.iter().any(|p| matches!(p, Piece::Special(s) if s.is_ascii_digit() || "@*".contains(*s)));
            // `bash run.sh`: a script, as any program.
            let file = c.words.get(1).and_then(Word::literal).is_some_and(|t| !t.starts_with('-'));
            let runs =
                tools::program(c).is_some_and(|n| tools::is_shell(&n) && !file || matches!(n.as_str(), "exec" | "eval" | "source" | "."));
            tools::lists(c)
                || c.piped_in
                || c.closes.is_some()
                || c.heredoc.and_then(|h| script.heredocs.get(h)).is_some_and(|doc| !doc.literal)
                || c.herestring.is_some()
                || calls(c)
                || runs
                || c.words.iter().any(|w| part(w) || given(w))
        };
        self.listed_file |= script.cmds.iter().any(|c| {
            tools::runs(c).is_some_and(|(n, _)| matches!(n.as_str(), "tee" | "dd"))
                || made(c) && c.redirects.iter().any(|r| r.kind == RedirKind::Write && r.target.literal().as_deref() != Some("/dev/null"))
        });
        let mut run = Run {
            cds: (0..).zip(&script.cmds).filter(|(_, c)| tools::program(c).is_some_and(|n| changes_dir(&n))).map(|(i, _)| i).collect(),
            callers: script
                .cmds
                .iter()
                .filter(|c| c.scope.iter().any(|s| s.sub) && calls(c))
                .flat_map(|c| &c.scope)
                .map(|s| s.id)
                .collect(),
            names,
            script: &script,
            vars: std::mem::take(&mut self.inherit),
            given: HashMap::new(),
            search: script.cmds.iter().any(|c| (c.piped_out || c.scope.iter().any(|s| s.sub)) && searches(c)),
            cwds,
            stack: Vec::new(),
            list: 0,
            before_cd: None,
            pushed: Vec::new(),
            reads_only: true,
            to_input: None,
            was_input: None,
            exec: None,
        };
        for (i, cmd) in script.cmds.iter().enumerate() {
            self.step(&mut run, i, cmd);
        }
        self.scripts = self.scripts.saturating_sub(1);
    }

    fn step(&mut self, run: &mut Run<'_>, i: usize, cmd: &Cmd) {
        run.enter(i, cmd, self.places);
        if let Some((name, words)) = &cmd.loop_var {
            let vals = run.values(words, self.places);
            let search = vals.iter().any(|v| v.search);
            run.given.entry(name.clone()).or_default().extend(vals.into_iter().filter_map(|v| v.text));
            run.vars.insert(name.clone(), Var { val: Val { search, output: true, ..Val::default() }, scope: cmd.scope.clone() });
            return;
        }
        let mut at = At {
            cwds: run.cwds.clone(),
            piped_in: cmd.fed || self.outer.fed,
            background: cmd.background,
            top: cmd.scope.is_empty() && !cmd.piped_in && !cmd.piped_out,
            reads_before: run.reads_only && !cmd.after_or && !cmd.piped_out,
            stdin: cmd.herestring.as_ref().map(|w| run.value(w, self.places)),
            lost_to_input: run.to_input.is_some() && run.cwds.is_empty(),
            git: self.outer.git.clone(),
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
            self.group_stdin(run, cmd, &at);
            for (name, value) in &cmd.assigns {
                run.assign(name, value.as_ref(), cmd, self.places);
            }
            return;
        }
        for name in run.names.count.keys().filter(|n| n.starts_with("GIT_")) {
            at.git.add(name, run.lookup(name, self.places));
        }
        for (name, value) in &cmd.assigns {
            if name.starts_with("GIT_") {
                at.git.add(name, value.as_ref().map_or_else(Val::default, |w| run.value(w, self.places)));
            }
            self.guard_env |= guard_reads(name);
        }
        at.git.set |= run.names.blind;
        self.inherited(run, cmd, &mut at);
        let vals = run.values(&cmd.words, self.places);
        if matches!(vals.as_slice(), [one] if one.is("exec")) {
            // `exec 9>/dev/null` hides nothing.
            let silent = nulls.iter().any(|fd| fd.is_none_or(|n| n == 1 || n == 2));
            let kept = Outer { stdin: at.stdin.clone(), silent, errors_only: at.errors_only, ..Outer::default() };
            run.exec = Some((cmd.scope.iter().copied().filter(|s| s.sub).collect(), kept));
        }
        self.listed_file |= vals.iter().any(|v| v.search) && cmd.redirects.iter().any(|r| r.kind == RedirKind::Write);
        self.shell_builtin(run, cmd, &vals);
        if vals.first().is_some_and(|v| v.is("trap")) {
            // The handler runs later, wherever the shell is then.
            at.cwds = Run::also(at.cwds, run.moves(i, &cmd.scope, None, self.places));
            let own = |v: &Var| Var { val: Val { own_pid: v.val.own_pid, kept: v.val.kept, ..Val::default() }, scope: Vec::new() };
            self.inherit = run
                .vars
                .iter()
                // Set once: a later `P=$(pgrep x)` is there before the handler runs.
                .filter(|(n, v)| v.val.own_pid || v.val.kept && run.names.count.get(*n) == Some(&1))
                .map(|(n, v)| (n.clone(), own(v)))
                .collect();
        }
        self.command(&vals, &at);
        self.inherit.clear();
        if !tools::reads(&vals) {
            run.reads_only = false;
        }
    }

    /// Adds to `at` what `cmd` has from the script it is in: its stdin, and where its output goes.
    fn inherited(&self, run: &Run<'_>, cmd: &Cmd, at: &mut At) {
        let exec = run.exec.as_ref().filter(|(s, _)| s.iter().all(|s| cmd.scope.contains(s))).map(|(_, o)| o);
        let own = cmd.fed || cmd.heredoc.is_some() || cmd.herestring.is_some() || cmd.redirects.iter().any(|r| r.kind == RedirKind::Read);
        if !own {
            at.stdin = exec.and_then(|o| o.stdin.clone()).or_else(|| self.outer.stdin.clone());
        }
        for o in exec.into_iter().chain([&self.outer]).filter(|o| o.silent) {
            at.errors_only = o.errors_only && (at.errors_only || !at.silent);
            at.silent = true;
        }
    }

    /// `{ rm x; } >/dev/null`: the commands of the group just closed are silenced with it.
    fn silenced_group(&mut self, run: &Run<'_>, closer: &Cmd) {
        let hit = run.group(closer).any(|c| tools::program(c).is_some_and(|n| matches!(n.as_str(), "rm" | "kill" | "rmdir")));
        if hit {
            self.find("ls-silenced", Weight::Ask, "silenced destructive command (a group sent to /dev/null): let its output show");
        }
    }

    /// `{ sh; } <<E`: a shell in the group just closed reads what the group is given.
    fn group_stdin(&mut self, run: &Run<'_>, closer: &Cmd, at: &At) {
        if at.stdin.is_none() {
            return;
        }
        let bare = |c: &Cmd| c.words.iter().skip(1).all(|w| w.literal().is_some_and(|t| t.starts_with('-') && !t.contains('c')));
        if let Some(sh) = run.group(closer).filter(|c| bare(c)).filter_map(tools::program).find(|n| tools::is_shell(n)) {
            self.stdin_script(&sh, at);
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
                    run.pushed.push((run.cwds.clone(), run.to_input));
                    run.cd(cmd, Some(dir), false, self.places);
                }
                _ => {
                    run.pushed.clear();
                    run.cwds.clear();
                }
            },
            // It may go anywhere, in this shell.
            "eval"
                if vals.iter().skip(1).any(|v| {
                    v.text.as_deref().is_some_and(|t| {
                        t.split(|c: char| !c.is_ascii_alphanumeric()).any(|w| matches!(w, "cd" | "chdir" | "pushd" | "popd"))
                    })
                }) =>
            {
                run.cwds.clear();
            }
            "read" | "mapfile" | "readarray" => {
                let names = vals.iter().skip(1).filter_map(|v| v.text.clone()).chain(["REPLY".to_owned()]);
                for name in names.filter(|n| shell::is_name(n)) {
                    let val = Val { search: run.search, output: run.search, many: true, input: true, ..Val::default() };
                    run.vars.insert(name, Var { val, scope: cmd.scope.clone() });
                }
            }
            "popd" => {
                let back = run.pushed.pop();
                // With nothing pushed it goes nowhere.
                run.to_input = back.as_ref().map_or(run.to_input, |(_, input)| *input);
                let back = back.map(|(b, _)| b).filter(|_| vals.len() == 1 && cmd.scope.is_empty() && !cmd.piped_in && !cmd.piped_out);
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
                        let mut value = Word { splits: w.splits, ..Word::default() };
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
    fn enter(&mut self, i: usize, cmd: &Cmd, places: &Places) {
        if cmd.list != self.list {
            self.list = cmd.list;
            if let Some(before) = self.before_cd.take() {
                self.either(before);
            }
        }
        let common = self.stack.iter().zip(&cmd.scope).take_while(|((a, ..), b)| a == *b).count();
        while self.stack.len() > common {
            if let Some((scope, before, input)) = self.stack.pop() {
                // A subshell's `cd` ends with it; a loop's or condition's may not have happened.
                if scope.sub {
                    self.cwds = before;
                    self.to_input = input;
                } else {
                    self.either(before);
                }
            }
        }
        for (depth, s) in cmd.scope.iter().enumerate().skip(common) {
            self.stack.push((*s, self.cwds.clone(), self.to_input));
            if s.runs != Runs::Here {
                let around = cmd.scope.get(..depth).unwrap_or_default();
                self.cwds = Self::also(self.cwds.clone(), self.moves(i, around, Some(*s), places));
            }
        }
    }

    /// `cwds` and `more`, or none when either is not known.
    fn also(cwds: Vec<String>, more: Option<Vec<String>>) -> Vec<String> {
        let mut out = cwds;
        match more {
            Some(more) if !out.is_empty() => {
                out.extend(more);
                out.sort();
                out.dedup();
                if out.len() > MAX_CWDS { Vec::new() } else { out }
            }
            _ => Vec::new(),
        }
    }

    /// The directories that a `cd` written at command `from` or later can lead to, for commands that
    /// run after it all the same: those of the loop or function `body`, or without one a trap's, which
    /// stands in the scopes `around`. None when one of them is not known.
    fn moves(&self, from: usize, around: &[Scope], body: Option<Scope>, places: &Places) -> Option<Vec<String>> {
        let mut out = Vec::new();
        let mut relative = false;
        let called = body.filter(|b| b.runs == Runs::Called);
        for &at in self.cds.iter().filter(|at| **at >= from) {
            let Some(c) = self.script.cmds.get(at) else { continue };
            let within = body.is_some_and(|b| c.scope.contains(&b));
            if !within && (body.is_some() && called.is_none() || !c.scope.starts_with(around)) {
                continue;
            }
            let Some(n) = tools::program(c) else { continue };
            let past = if within { around.len().saturating_add(1) } else { around.len() };
            let inner = c.scope.get(past..).unwrap_or_default();
            // A subshell keeps its `cd` to itself, but it can call the function after it, or another
            // that does.
            if inner.iter().any(|s| s.sub) && !(called.is_some() && inner.iter().any(|s| s.sub && self.callers.contains(&s.id))) {
                continue;
            }
            let mut to = c.words.iter().skip(1).filter(|w| !w.literal().is_some_and(|t| t.starts_with('-') && t.len() > 1));
            let text = match (n.as_str(), to.next(), to.next()) {
                ("popd", ..) | (_, _, Some(_)) => None,
                (_, None, _) => self.lookup("HOME", places).text,
                (_, Some(w), _) => {
                    let v = self.value(w, places);
                    v.text.filter(|t| !v.glob && !t.is_empty() && t != "-")
                }
            }?;
            if text.starts_with('/') {
                out.push(path::norm(&text, "/"));
            } else if relative || within || places.cdpath || inner.iter().any(|s| s.runs != Runs::Here) {
                return None;
            } else {
                relative = true;
                let starts: Vec<String> = self.cwds.iter().chain(&out).cloned().collect();
                out.extend(starts.iter().map(|b| path::norm(&text, b)));
            }
            out.sort();
            out.dedup();
            if out.len() > MAX_CWDS {
                return None;
            }
        }
        Some(out)
    }

    /// The commands of the group whose redirects `closer` holds.
    fn group<'c>(&'c self, closer: &'c Cmd) -> impl Iterator<Item = &'c Cmd> {
        self.script.cmds.iter().filter(|c| closer.closes.is_some_and(|id| c.scope.iter().any(|s| s.id == id)))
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
        let to_input = match target {
            Some(v) if v.input => Some(0),
            Some(v) if v.is("-") => self.was_input,
            // `cd "$PWD"`, or to the top of the repository.
            Some(v) if v.lost || v.runs.as_deref().is_some_and(|w| w.starts_with(&["git".to_owned(), "rev-parse".to_owned()])) => {
                self.to_input
            }
            // `..` can leave it. A variable does, most often.
            Some(v) => v.text.as_deref().filter(|t| !t.starts_with('/')).and_then(|t| {
                t.split('/').try_fold(self.to_input?, |below, part| match part {
                    "" | "." => Some(below),
                    ".." => below.checked_sub(1),
                    _ => below.checked_add(1),
                })
            }),
            None => None,
        };
        self.was_input = std::mem::replace(&mut self.to_input, to_input);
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
        let given = self.given.entry(name.to_owned()).or_default();
        for t in val.text.iter().chain(&val.maybe) {
            // One more than are judged says that there are more.
            if given.len() <= MAX_GIVEN && !given.contains(t) {
                given.push(t.clone());
            }
        }
        val.many |= value.is_none();
        if !once || !sure {
            val.text = None;
        }
        // One that may not have been set names no other process.
        val.own_pid &= once;
        self.vars.insert(name.to_owned(), Var { val, scope: cmd.scope.clone() });
    }

    fn lookup(&self, name: &str, places: &Places) -> Val {
        if SPECIAL.contains(&name) {
            let search = self.vars.get(name).is_some_and(|v| v.val.search);
            return Val { moved: self.names.count.contains_key(name), search, ..Val::default() };
        }
        if let Some(v) = self.vars.get(name) {
            let here = self.stack.iter().map(|(s, ..)| *s);
            // Outside the subshell that set it, it has another value.
            if v.scope.iter().copied().filter(|s| s.sub).all(|s| here.clone().any(|h| h == s)) {
                return v.val.clone();
            }
            return Val { search: v.val.search, output: v.val.output, many: v.val.many, ..Val::default() };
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
        Val { text, lost: name == "PWD" && self.cwds.is_empty(), ..Val::default() }
    }

    /// The words of a command, brace expansions written out.
    fn values(&self, words: &[Word], places: &Places) -> Vec<Val> {
        let mut out = Vec::new();
        for w in words {
            let texts = if word_braced(w) { self.brace_texts(w, places) } else { None };
            match (word_braced(w), texts.as_ref().map(|(t, sure)| (t.as_slice(), *sure))) {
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
                (true, Some(([text], true))) => match braces(text) {
                    Some(all) => {
                        let literal = w.literal().is_some();
                        out.extend(all.into_iter().map(|t| Val { literal, ..self.value(&brace_word(&t), places) }));
                    }
                    None => out.extend(self.unknown_braces(w, places)),
                },
                // Each word may be what one of the variable's values makes it, or what none of them does.
                (true, Some((texts, _))) => match texts.iter().map(|t| braces(t)).collect::<Option<Vec<_>>>() {
                    Some(all) => {
                        let most = MAX_BRACED.checked_div(all.len()).unwrap_or_default();
                        for i in 0..all.iter().map(Vec::len).max().unwrap_or_default().min(most).max(2) {
                            let maybe = all.iter().filter_map(|words| self.value(&brace_word(words.get(i)?), places).text).collect();
                            out.push(Val { many: true, maybe, ..self.value(w, places) });
                        }
                    }
                    None => out.extend(self.unknown_braces(w, places)),
                },
                // A part of it is not known.
                (true, None) => out.extend(self.unknown_braces(w, places)),
            }
        }
        out
    }

    /// Braces the hook cannot write out: two words at least, so that `mv "$X"{,.old}` has a source and
    /// a destination.
    fn unknown_braces(&self, w: &Word, places: &Places) -> [Val; 2] {
        let v = Val { many: true, ..self.value(w, places) };
        [v.clone(), v]
    }

    /// The texts `w` may be, its quoted letters and its variables' values set apart, which the shell
    /// puts in after the braces, and whether it surely is one of them: a variable may also have a value
    /// the hook does not know. `None` when no text is known.
    fn brace_texts(&self, w: &Word, places: &Places) -> Option<(Vec<String>, bool)> {
        let mut sure = true;
        let marked = |t: &str| t.chars().map(|c| QUOTED.iter().find(|(q, _)| *q == c).map_or(c, |(_, m)| *m)).collect::<String>();
        let mut out = vec![String::new()];
        for p in &w.pieces {
            let parts = match p {
                Piece::Plain(t) => vec![t.clone()],
                Piece::Quoted(t) => vec![marked(t)],
                Piece::Var(n) => {
                    let (values, known) = self.texts(n, places);
                    sure &= known;
                    if values.is_empty() {
                        return None;
                    }
                    // An unquoted value's blanks and globs would count.
                    if w.splits && values.iter().any(|t| t.contains([' ', '\t', '\n', '*', '?', '['])) {
                        return None;
                    }
                    values.iter().map(|t| marked(t)).collect()
                }
                _ => return None,
            };
            out = out.iter().flat_map(|o| parts.iter().map(move |p| format!("{o}{p}"))).take(MAX_GIVEN.saturating_add(1)).collect();
            if out.iter().any(|t| t.len() > MAX_TEXT) {
                return None;
            }
        }
        Some((out, sure)).filter(|(o, _)| !o.is_empty())
    }

    /// The texts variable `n` may hold, and whether the one there is surely it. After a `cd` that may
    /// not have run, `$PWD` is any of the directories.
    fn texts(&self, n: &str, places: &Places) -> (Vec<String>, bool) {
        match self.lookup(n, places).text {
            Some(t) => (vec![t], true),
            None if n == "PWD" && !self.names.blind && !self.names.count.contains_key("PWD") => (self.cwds.clone(), false),
            None => (self.given.get(n).cloned().unwrap_or_default(), false),
        }
    }

    fn value(&self, word: &Word, places: &Places) -> Val {
        match cwd_tilde(word) {
            Some(w) => self.value_of(&w, places),
            None => self.value_of(word, places),
        }
    }

    fn value_of(&self, word: &Word, places: &Places) -> Val {
        let mut val = Val { show: word.show(), literal: word.literal().is_some(), splits: word.splits, ..Val::default() };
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
                    // A trap's handler does not set it itself.
                    val.kept |= word.only().is_some() && v.kept && self.names.count.get(n).is_none_or(|c| *c == 1);
                    if word.only().is_some() && self.names.count.get(n) == Some(&1) {
                        val.tail.clone_from(&v.tail);
                    }
                    val.search |= v.search;
                    val.output |= v.output;
                    val.many |= v.many;
                    val.input |= v.input;
                    val.leads |= v.input && i == 0;
                    val.lost |= v.lost;
                    val.own_pid |= v.own_pid && names_process(word);
                    // The shell acts on these in an unquoted value: bash splits and globs it.
                    val.glob |= v.text.as_deref().is_some_and(|t| t.contains(['*', '?', '[']));
                    add(v.text.as_deref());
                }
                Piece::Special(c) => {
                    val.own_pid |= *c == '!' && names_process(word);
                    add(None);
                }
                Piece::Sub { from, to } => {
                    val.output = true;
                    let inner = self.script.cmds.get(*from..*to).unwrap_or_default();
                    if let ([one], Some(_)) = (inner, word.only()) {
                        val.runs = one.words.iter().map(Word::literal).collect();
                        val.cat = match (one.words.as_slice(), one.redirects.as_slice()) {
                            ([cat, file], _) if cat.literal().as_deref() == Some("cat") => {
                                // Not what is piped to it.
                                val.kept = !stdin_file(file);
                                if one.redirects.is_empty() { self.value(file, places).text } else { None }
                            }
                            ([], [r]) if r.kind == RedirKind::Read => {
                                val.kept = !stdin_file(&r.target);
                                self.value(&r.target, places).text
                            }
                            _ => None,
                        };
                    }
                    val.search |= inner.iter().any(|c| searches(c) || c.words.iter().any(|w| self.value_searches(w)));
                    add(None);
                }
                Piece::ProcSub => {
                    val.output = true;
                    add(None);
                }
                Piece::Part(n) => {
                    let v = self.lookup(n, places);
                    val.search |= v.search;
                    val.output |= v.output;
                    val.many |= v.many;
                    add(None);
                }
                Piece::Unknown => add(None),
            }
        }
        // Braces around a variable, `{"$A","$B"}`: `values` writes them out.
        val.text = text.filter(|t| t.len() <= MAX_TEXT && !word_braced(word));
        if val.text.is_none() {
            val.maybe = self.maybe(word, places);
        }
        val
    }

    /// The texts `word` may have, when each variable in it was only given known ones.
    fn maybe(&self, word: &Word, places: &Places) -> Vec<String> {
        if word_braced(word) {
            return Vec::new();
        }
        let mut out = vec![String::new()];
        for (i, p) in word.pieces.iter().enumerate() {
            let parts = match p {
                Piece::Plain(t) if i == 0 && (t == "~" || t.starts_with("~/")) => match self.lookup("HOME", places).text {
                    Some(h) => vec![format!("{h}{}", t.trim_start_matches('~'))],
                    None => return Vec::new(),
                },
                Piece::Plain(t) | Piece::Quoted(t) => vec![t.clone()],
                Piece::Var(n) => self.texts(n, places).0,
                _ => return Vec::new(),
            };
            out = out.iter().flat_map(|o| parts.iter().map(move |p| format!("{o}{p}"))).take(MAX_GIVEN.saturating_add(1)).collect();
            if out.iter().any(|t| t.len() > MAX_TEXT) {
                return Vec::new();
            }
        }
        out
    }

    fn value_searches(&self, w: &Word) -> bool {
        w.pieces.iter().any(|p| matches!(p, Piece::Var(n) if self.vars.get(n).is_some_and(|v| v.val.search)))
    }
}

/// `~+` and `~+/x` with the variable they stand for, `$PWD`.
fn cwd_tilde(w: &Word) -> Option<Word> {
    let (Piece::Plain(first), rest) = w.pieces.split_first()? else { return None };
    let below = first.strip_prefix("~+")?;
    // `~+"/x"` is no such tilde: the quotes end it.
    let ends = if below.is_empty() { rest.is_empty() } else { below.starts_with('/') };
    if !ends {
        return None;
    }
    let mut pieces = vec![Piece::Var("PWD".to_owned())];
    if !below.is_empty() {
        pieces.push(Piece::Plain(below.to_owned()));
    }
    pieces.extend_from_slice(rest);
    Some(Word { pieces, ..w.clone() })
}

/// `$PID` alone, or `-$PID`, its group.
fn names_process(w: &Word) -> bool {
    let parts: Vec<&Piece> = w.pieces.iter().filter(|p| !matches!(p, Piece::Quoted(t) if t.is_empty())).collect();
    match parts.as_slice() {
        [Piece::Var(_) | Piece::Special(_)] => true,
        [Piece::Plain(t) | Piece::Quoted(t), Piece::Var(_) | Piece::Special(_)] => t == "-",
        _ => false,
    }
}

/// `-` or `/dev/stdin`: what is piped in, and no file.
fn stdin_file(w: &Word) -> bool {
    w.literal().is_some_and(|f| f == "-" || f.starts_with("/dev/"))
}

fn changes_dir(program: &str) -> bool {
    matches!(program, "cd" | "chdir" | "pushd" | "popd")
}

/// The command lists processes.
fn searches(c: &Cmd) -> bool {
    tools::runs(c).is_some_and(|(n, _)| matches!(n.as_str(), "pgrep" | "pidof" | "lsof" | "ps"))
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

/// The word a text of [`Run::brace_texts`] is.
fn brace_word(t: &str) -> Word {
    let mut pieces: Vec<Piece> = Vec::new();
    for c in t.chars() {
        match (QUOTED.iter().find(|(_, m)| *m == c), pieces.last_mut()) {
            (Some((q, _)), _) => pieces.push(Piece::Quoted(q.to_string())),
            (None, Some(Piece::Plain(last))) => last.push(c),
            (None, _) => pieces.push(Piece::Plain(c.to_string())),
        }
    }
    Word { pieces, splits: false }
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

/// The numbers of `1..20`; `None` for another range, or one of over 100.
fn range(t: &str) -> Option<Vec<String>> {
    let (a, b) = t.split_once("..")?;
    // `01..10` pads.
    let number = |t: &str| t.parse::<i64>().ok().filter(|n| n.to_string() == t);
    let (a, b) = (number(a)?, number(b)?);
    (a.abs_diff(b) < 100).then(|| (a.min(b)..=a.max(b)).map(|n| n.to_string()).collect())
}

/// The words of a brace expansion; `None` for one too large, or one not surely read.
fn braces(t: &str) -> Option<Vec<String>> {
    let mut done = vec![String::new()];
    let mut rest = t;
    while let Some(open) = rest.find('{') {
        let (before, after) = (rest.get(..open)?, rest.get(open.checked_add(1)?..)?);
        let close = after.find('}')?;
        let inner = after.get(..close)?;
        let range = range(inner);
        if inner.contains('{') || range.is_none() && !inner.contains(',') || before.contains('}') {
            return None;
        }
        let alts = range.unwrap_or_else(|| inner.split(',').map(str::to_owned).collect());
        let mut next = Vec::new();
        for d in &done {
            for alt in &alts {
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
