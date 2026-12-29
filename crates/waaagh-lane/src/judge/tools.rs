//! What each command does with its operands.

use super::{At, Finding, Judge, Outer, Val, Weight, git, guard_reads, guardable, input};
use crate::{path, shell};

/// Commands that change nothing, whatever their operands.
const READ_ONLY: &[&str] = &[
    "[", "awk", "basename", "cat", "cd", "cksum", "cmp", "column", "comm", "cut", "date", "df", "diff", "dirname", "du", "echo", "egrep",
    "exit", "false", "fgrep", "file", "fold", "gawk", "grep", "head", "id", "jq", "ls", "md5", "nl", "od", "paste", "pgrep", "printf",
    "ps", "pwd", "readlink", "realpath", "return", "rev", "rg", "seq", "set", "shasum", "sleep", "stat", "strings", "tail", "test", "tr",
    "true", "type", "uname", "uniq", "wait", "wc", "which", "xxd",
];

pub(super) fn is_shell(name: &str) -> bool {
    matches!(name, "sh" | "bash" | "zsh" | "dash" | "ksh")
}

/// Languages whose program reads code from its stdin or a file: `python3.12`, `perl`.
pub(super) fn interprets(name: &str) -> bool {
    matches!(name, "node" | "ruby" | "php" | "perl")
        || name.strip_prefix("python").is_some_and(|v| v.chars().all(|c| c.is_ascii_digit() || c == '.'))
}

/// The letters that give a language its code or name a module, and its options that take a value.
pub(super) fn code_flags(name: &str) -> (&'static [char], &'static [&'static str]) {
    match name {
        "perl" => (&['e', 'E'], &["-M", "-m", "-I"]),
        "ruby" => (&['e'], &["-r", "-I", "-C", "-E", "--encoding"]),
        "node" => (&['e', 'p'], &["-r", "-C", "--require", "--import", "--conditions", "--env-file", "--loader"]),
        "php" => (&['r'], &["-d"]),
        _ => (&['c', 'm'], &["-W", "-X"]),
    }
}

/// `args` leave the language `name` to read its code from its input: no script, no code (`-c`,
/// `-ne'print'`, but not `-Werror` or `-rjson`), and nothing it would only say.
fn reads_code(name: &str, args: &[Val]) -> bool {
    let (letters, valued) = code_flags(name);
    let mut value = false;
    let mut says = false;
    for v in args {
        if std::mem::take(&mut value) {
            continue;
        }
        let Some(t) = v.text.as_deref().filter(|t| t.starts_with('-')) else {
            if v.starts("-") {
                continue;
            }
            return v.starts("/dev/stdin") || v.starts("/dev/fd/0");
        };
        if t == "-" {
            return true;
        }
        value = valued.contains(&t);
        if value || valued.iter().any(|f| t.starts_with(f)) {
            continue;
        }
        let code = if t.starts_with("--") { t.starts_with("--eval") || t.starts_with("--print") } else { t.contains(letters) };
        if code {
            return false;
        }
        says |= ["-V", "-v", "-h", "--version", "--help", "--check", "--test"].iter().any(|f| t.starts_with(f));
        // `php -l` checks a file; perl's and ruby's `-l` is about line ends.
        says |= name == "php" && t == "-l";
    }
    !says
}

/// Commands with a second name on a Mac: Homebrew puts GNU's under a `g`.
const GNU: &[&str] = &[
    "awk", "cat", "chgrp", "chmod", "chown", "cp", "cut", "date", "dd", "df", "du", "echo", "env", "find", "grep", "head", "install",
    "kill", "link", "ln", "ls", "mkdir", "mv", "nice", "nohup", "printf", "readlink", "realpath", "rm", "rmdir", "sed", "shred", "sort",
    "stat", "stdbuf", "tail", "tar", "tee", "test", "time", "timeout", "touch", "tr", "truncate", "uniq", "unlink", "wc", "xargs",
];

/// The program `text` names: without its folder and GNU's `g`, and in lower case, as this disk finds it.
fn known(text: &str) -> String {
    let name = text.rsplit('/').next().unwrap_or(text).to_ascii_lowercase();
    match name.strip_prefix('g').filter(|n| GNU.contains(n)) {
        Some(n) => n.to_owned(),
        None => name,
    }
}

/// The program a command's first word names; none when an expansion or a glob makes it.
pub(super) fn name(v: &Val) -> Option<String> {
    match v.text.as_deref() {
        Some(t) => (!v.glob || matches!(t, "[" | "[[")).then(|| known(t)),
        None => v.tail.as_deref().filter(|t| !t.is_empty()).map(known),
    }
}

/// The program `c` names in its first word, when that is written out.
pub(super) fn program(c: &shell::Cmd) -> Option<String> {
    let mut words = c.words.iter().map(shell::Word::literal);
    words.find(|w| !matches!(w.as_deref(), Some("command" | "builtin")))?.map(|t| known(&t))
}

/// The program `c` runs past its wrappers (`sudo`, `timeout 5`), with its operands.
pub(super) fn runs(c: &shell::Cmd) -> Option<(String, Vec<Val>)> {
    let vals: Vec<Val> = c.words.iter().map(|w| Val { text: w.literal(), show: w.show(), ..Val::default() }).collect();
    let rest = unwrap_simple(&vals);
    Some((name(rest.first()?)?, rest.get(1..).unwrap_or_default().to_vec()))
}

/// `c` lists processes nobody named: `pgrep`, `lsof`, `ps` but for `ps -p PID`.
pub(super) fn lists(c: &shell::Cmd) -> bool {
    let Some((n, args)) = runs(c) else { return false };
    match n.as_str() {
        "pgrep" | "pidof" | "lsof" => true,
        "ps" => {
            let one = |v: &Val| v.starts("-p") || v.is("--pid") || v.starts("--pid=");
            let mut past = false;
            !args.iter().any(one)
                || args.iter().any(|v| {
                    // An option's value, a PID, and options that only shape the output.
                    let value = std::mem::replace(&mut past, v.is("-p") || v.is("--pid") || v.is("-o"));
                    !(value || one(v) || v.starts("-o") || v.starts("-w") || v.text.is_none())
                })
        }
        _ => false,
    }
}

/// `-r`, `-rf`, `--recursive`, or a word that may be one.
pub(super) fn recursive_flag(v: &Val) -> bool {
    match v.text.as_deref() {
        Some(t) if t.starts_with("--") => t.len() > 3 && "--recursive".starts_with(t),
        Some(t) => t.starts_with('-') && t.contains(['r', 'R']),
        None => false,
    }
}

/// The command reads and prints only.
pub(super) fn reads(vals: &[Val]) -> bool {
    let vals = match unwrap(vals) {
        // `time -o FILE` writes, whatever it times.
        Ok(u) if !u.writes.is_empty() => return false,
        Ok(u) => u.rest,
        Err(_) => vals,
    };
    let Some(n) = vals.first().and_then(name) else { return vals.is_empty() };
    let rest = vals.get(1..).unwrap_or_default();
    match n.as_str() {
        "sed" => !rest.iter().any(|v| {
            v.text.is_none() && !v.quoted
                || v.starts("-i")
                || v.starts("-I")
                || v.starts("--in")
                || v.text.as_deref().is_some_and(|t| t.starts_with('-') && !t.starts_with("--") && t.contains('i'))
        }),
        "sort" => !rest.iter().any(|v| v.starts("-o") || v.starts("--o")),
        "git" => {
            let at = (0..rest.len()).find(|i| {
                !rest.get(*i).is_some_and(|v| v.starts("-")) && !i.checked_sub(1).and_then(|p| rest.get(p)).is_some_and(|p| p.is("-C"))
            });
            let sub = at.and_then(|i| rest.get(i)).and_then(|v| v.text.as_deref());
            let words = at.and_then(|i| rest.get(i.saturating_add(1)..)).unwrap_or_default();
            (matches!(
                sub,
                Some(
                    "show"
                        | "log"
                        | "diff"
                        | "status"
                        | "rev-parse"
                        | "ls-files"
                        | "ls-tree"
                        | "cat-file"
                        | "blame"
                        | "grep"
                        | "rev-list"
                        | "merge-base"
                        | "describe"
                        | "show-ref"
                )
            ) || sub.is_some_and(|s| git::reads(s, words)))
                && !rest.iter().any(|v| v.is("-c") || v.starts("--output"))
        }
        n => READ_ONLY.contains(&n),
    }
}

/// A script that reads and prints only.
pub(super) fn script_reads(text: &str) -> bool {
    let s = shell::read(text);
    let val = |w: &shell::Word| Val { text: w.literal(), show: w.show(), quoted: true, ..Val::default() };
    s.unread.is_empty()
        && s.cmds.iter().all(|c| {
            c.redirects.iter().all(|r| r.kind != shell::RedirKind::Write || r.target.literal().as_deref() == Some("/dev/null"))
                && (c.words.is_empty() || reads(&c.words.iter().map(val).collect::<Vec<_>>()))
        })
}

/// Past the wrappers without options of their own here: `command`, `nohup`, `env X=1`.
pub(super) fn unwrap_simple(vals: &[Val]) -> &[Val] {
    match unwrap(vals) {
        Ok(Unwrapped { rest, .. }) => rest,
        Err(_) => vals,
    }
}

struct Unwrapped<'v> {
    rest: &'v [Val],
    /// `env GIT_DIR=...`.
    git: Vec<(String, Val)>,
    /// `time -o FILE`.
    writes: Vec<&'v Val>,
    /// `env` changes a variable the deletion guard reads.
    guard_env: bool,
    /// It runs as another user.
    sudo: bool,
}

struct Wrapper {
    name: &'static str,
    /// Options with a value in the next word, or glued on.
    valued: &'static [&'static str],
    flags: &'static [&'static str],
    /// Operands before the command.
    operands: usize,
}

const WRAPPERS: &[Wrapper] = &[
    Wrapper { name: "command", valued: &[], flags: &["-p"], operands: 0 },
    Wrapper { name: "builtin", valued: &[], flags: &[], operands: 0 },
    Wrapper { name: "exec", valued: &["-a"], flags: &["-c", "-l"], operands: 0 },
    Wrapper { name: "nohup", valued: &[], flags: &[], operands: 0 },
    Wrapper {
        name: "time",
        valued: &["-o", "-f", "--output", "--format"],
        flags: &["-p", "-l", "-h", "-v", "-a", "-lp", "-ph"],
        operands: 0,
    },
    Wrapper { name: "nice", valued: &["-n", "--adjustment"], flags: &[], operands: 0 },
    Wrapper {
        name: "timeout",
        valued: &["-s", "-k", "--signal", "--kill-after"],
        flags: &["-v", "--verbose", "--foreground", "--preserve-status"],
        operands: 1,
    },
    Wrapper {
        name: "sudo",
        valued: &["-u", "-g", "-p", "-h", "-C", "--user", "--group"],
        flags: &["-n", "-E", "-H", "-k", "-b", "-S"],
        operands: 0,
    },
    Wrapper { name: "doas", valued: &["-u"], flags: &["-n"], operands: 0 },
    Wrapper { name: "env", valued: &["-u", "--unset"], flags: &["-i", "-", "--ignore-environment", "-0", "-v"], operands: 0 },
    Wrapper {
        name: "caffeinate",
        valued: &["-t", "-w"],
        flags: &["-d", "-i", "-m", "-s", "-u", "-di", "-dims", "-is", "-dis", "-disu", "-dimsu"],
        operands: 0,
    },
    Wrapper { name: "stdbuf", valued: &["-i", "-o", "-e", "--input", "--output", "--error"], flags: &[], operands: 0 },
    Wrapper { name: "ionice", valued: &["-c", "-n", "--class", "--classdata"], flags: &["-t"], operands: 0 },
    Wrapper { name: "taskpolicy", valued: &["-c", "-d", "-g", "-t", "-l"], flags: &["-b", "-B", "-a", "-s"], operands: 0 },
    Wrapper { name: "arch", valued: &["-arch", "-e", "-d"], flags: &["-arm64", "-x86_64", "-arm64e", "-64"], operands: 0 },
    Wrapper { name: "sandbox-exec", valued: &["-n", "-f", "-p", "-D"], flags: &[], operands: 0 },
    Wrapper { name: "chronic", valued: &[], flags: &["-e", "-v", "-ev", "-ve"], operands: 0 },
    Wrapper { name: "setsid", valued: &[], flags: &["-c", "-f", "-w", "--ctty", "--fork", "--wait"], operands: 0 },
    Wrapper { name: "unbuffer", valued: &[], flags: &["-p"], operands: 0 },
    Wrapper { name: "busybox", valued: &[], flags: &[], operands: 0 },
    Wrapper { name: "toybox", valued: &[], flags: &[], operands: 0 },
];

/// Past every wrapper in front of the command, or the rule and reason it cannot be followed by.
fn unwrap(vals: &[Val]) -> Result<Unwrapped<'_>, (&'static str, String)> {
    let mut out = Unwrapped { rest: vals, git: Vec::new(), writes: Vec::new(), guard_env: false, sudo: false };
    loop {
        let Some(w) = out.rest.first().and_then(name).and_then(|n| WRAPPERS.iter().find(|w| w.name == n)) else { return Ok(out) };
        out.sudo |= matches!(w.name, "sudo" | "doas");
        let mut rest = out.rest.get(1..).unwrap_or_default();
        let mut ended = false;
        while let Some(v) = rest.first() {
            // `env X="$Y" CMD`: a variable whose value is not known.
            let sets = |t: &str| t.split_once('=').is_some_and(|(n, _)| shell::is_name(n));
            let given = v.text.as_deref().unwrap_or(&v.show);
            if w.name == "env"
                && let Some((name, _)) = given.split_once('=').filter(|_| given.starts_with("GIT_"))
            {
                let value = |t: &str| t.split_once('=').map_or_else(String::new, |(_, v)| v.to_owned());
                let val = Val { text: v.text.as_deref().map(value), show: value(&v.show), ..v.clone() };
                out.git.push((name.to_owned(), val));
            }
            if w.name == "env" && v.text.is_none() && sets(&v.show) {
                out.guard_env |= v.show.split('=').next().is_some_and(guard_reads);
                rest = rest.get(1..).unwrap_or_default();
                continue;
            }
            let Some(t) = v.text.as_deref() else { break };
            if w.name == "env" && t.contains('=') && !t.starts_with('-') {
                out.guard_env |= t.split('=').next().is_some_and(guard_reads);
            } else if ended || !t.starts_with('-') || (t == "-" && w.name != "env") {
                break;
            } else if t == "--" {
                ended = true;
            } else if t == "--help" || t == "--version" || (w.name == "command" && matches!(t, "-v" | "-V")) {
                return Ok(Unwrapped { rest: &[], ..out });
            } else if w.name == "env"
                && (t.starts_with("-S") || t.starts_with("--split") || t.starts_with("-C") || t.starts_with("--chdir"))
            {
                return Err(("ls-env-string", format!("env {t}: a command line in one string, or another directory")));
            } else if w.valued.contains(&t) {
                if t.starts_with("-o") && w.name.ends_with("time") {
                    out.writes.extend(rest.get(1));
                }
                rest = rest.get(1..).unwrap_or_default();
            } else if !(w.flags.contains(&t)
                || w.valued.iter().any(|f| {
                    f.starts_with("--") && t.strip_prefix(f).is_some_and(|r| r.starts_with('=')) || f.len() == 2 && t.starts_with(f)
                })
                || w.name == "nice" && t.get(1..).is_some_and(|n| n.parse::<i32>().is_ok()))
            {
                return Err(("ls-wrap-opt", format!("{} {t}: an option the hook does not know", w.name)));
            }
            // `env -i` and `env -u NAME`.
            out.guard_env |= w.name == "env" && !t.contains('=') && !matches!(t, "--" | "-v" | "-0");
            rest = rest.get(1..).unwrap_or_default();
        }
        out.rest = rest.get(w.operands..).unwrap_or_default();
    }
}

/// The options of `rsync` whose value can be the next word.
pub(super) const RSYNC_VALUES: &[&str] = &[
    "--address",
    "--backup-dir",
    "--block-size",
    "--bwlimit",
    "--checksum-choice",
    "--checksum-seed",
    "--chmod",
    "--chown",
    "--compare-dest",
    "--compress-choice",
    "--compress-level",
    "--contimeout",
    "--copy-as",
    "--copy-dest",
    "--debug",
    "--early-input",
    "--exclude",
    "--exclude-from",
    "--files-from",
    "--filter",
    "--groupmap",
    "--iconv",
    "--include",
    "--include-from",
    "--info",
    "--link-dest",
    "--log-file",
    "--log-file-format",
    "--max-alloc",
    "--max-delete",
    "--max-size",
    "--min-size",
    "--modify-window",
    "--only-write-batch",
    "--out-format",
    "--outbuf",
    "--partial-dir",
    "--password-file",
    "--port",
    "--protocol",
    "--read-batch",
    "--remote-option",
    "--rsh",
    "--rsync-path",
    "--skip-compress",
    "--sockopts",
    "--stop-after",
    "--stop-at",
    "--suffix",
    "--temp-dir",
    "--timeout",
    "--usermap",
    "--write-batch",
    "-@",
    "-B",
    "-M",
    "-T",
    "-e",
    "-f",
];

/// The operands of a command: its options left out, with the values of `valued` ones.
pub(super) fn operands<'v>(args: &'v [Val], valued: &[&str]) -> Vec<&'v Val> {
    let mut out = Vec::new();
    let mut i = 0;
    let mut ended = false;
    while let Some(v) = args.get(i) {
        i = i.saturating_add(1);
        match v.text.as_deref() {
            Some("--") if !ended => ended = true,
            Some(t) if !ended && t.starts_with('-') && t.len() > 1 => {
                // The first letter that takes a value takes the rest of the cluster, or the next word
                // when it is the last: `-ft DIR`, `-lh`.
                let takes = |c: char| valued.contains(&format!("-{c}").as_str());
                let next = !t.starts_with("--") && t.find(takes).is_some_and(|at| t.get(at..).is_some_and(|r| r.chars().count() == 1));
                if valued.contains(&t) || next {
                    i = i.saturating_add(1);
                }
            }
            _ => out.push(v),
        }
    }
    out
}

/// The value of `-t DIR`, `-tDIR`, `--target-directory=DIR`.
pub(super) fn target_dir(args: &[Val]) -> Option<Val> {
    args.iter().enumerate().find_map(|(i, v)| {
        let t = v.text.as_deref()?;
        let next = || args.get(i.saturating_add(1)).cloned();
        if let Some(long) = t.strip_prefix("--t") {
            return match long.split_once('=') {
                Some((_, d)) => Some(Val::known(d)),
                None => next(),
            };
        }
        let short = t.strip_prefix('-').filter(|s| !s.starts_with('-'))?;
        let (_, dir) = short.split_once('t')?;
        if dir.is_empty() { next() } else { Some(Val::known(dir)) }
    })
}

impl Judge<'_> {
    /// Judges one command, its wrappers first.
    #[expect(clippy::too_many_lines, reason = "one arm per command the rules name")]
    pub(crate) fn command(&mut self, vals: &[Val], at: &At) {
        let un = match unwrap(vals) {
            Ok(u) => u,
            Err((rule, why)) => {
                self.find(rule, Weight::Unread, why);
                return;
            }
        };
        for w in &un.writes {
            self.write(w, at, "time -o");
        }
        self.guard_env |= un.guard_env;
        let vals = un.rest;
        // Root's environment is not the one the guard reads.
        self.guard_env |= un.sudo && vals.first().is_some_and(|v| name(v).as_deref() == Some("waaagh"));
        // What another user deletes is nobody's to lose quietly.
        let mut own = at.clone();
        own.errors_only &= !un.sudo;
        for (name, val) in un.git {
            own.git.add(&name, val);
        }
        let at = &own;
        let Some(first) = vals.first() else { return };
        let Some(cmd) = name(first) else {
            self.find(
                "ls-cmd-expansion",
                Weight::Unread,
                format!("{}: the command is named by an expansion, so what runs is not known; name the command", first.show),
            );
            return;
        };
        let args = vals.get(1..).unwrap_or_default();
        let has = |t: &str| args.iter().any(|v| v.is(t));
        // A script this command holds inherits them.
        let gives =
            Outer { git: at.git.clone(), fed: at.piped_in, stdin: at.stdin.clone(), silent: at.silent, errors_only: at.errors_only };
        let outer = std::mem::replace(&mut self.outer, gives);
        match cmd.as_str() {
            "pkill" => self.find("ls-kill-name", Weight::Deny, "pkill: kill only the PIDs you recorded, by number"),
            "killall" if args.iter().any(|v| v.starts("Simulator")) => {
                self.find("ls-sim-quit", Weight::Deny, "killall Simulator: never quit Simulator.app");
            }
            "killall" => self.find("ls-kill-name", Weight::Deny, "killall: kill only the PIDs you recorded, by number"),
            "kill" => self.kill(args, at),
            "adb" => {
                if has("kill-server") {
                    self.find("ls-adb-kill-server", Weight::Deny, "adb kill-server: it stops every lane's devices");
                } else if args.windows(2).any(|w| matches!(w, [a, b] if a.is("emu") && b.is("kill")))
                    && !args.iter().any(|v| v.starts("-s"))
                {
                    self.find("ls-adb-emu-kill", Weight::Deny, "adb emu kill without -s SERIAL");
                }
            }
            "gradle" | "gradlew" if has("--stop") && self.places.lane.is_some() => {
                self.find("ls-gradle-stop", Weight::Lane, "gradle --stop: it stops every lane's daemons");
            }
            "open" => {
                let app = args.iter().any(|v| {
                    v.text.as_deref().is_some_and(|t| {
                        t.eq_ignore_ascii_case("com.apple.iphonesimulator") || t.split('/').any(|p| p.eq_ignore_ascii_case("Simulator.app"))
                    })
                });
                let named = args.windows(2).any(|w| matches!(w, [a, b] if a.starts("-") && a.text.as_deref().is_some_and(|t| t.ends_with('a')) && b.text.as_deref().is_some_and(|t| t.eq_ignore_ascii_case("simulator"))));
                if app || named || args.iter().any(|v| v.is("-aSimulator")) {
                    self.find("ls-sim-open", Weight::Deny, "open Simulator.app: use xcrun simctl on your own device");
                }
            }
            "osascript" => {
                let text = args.iter().chain(&at.stdin).filter_map(|v| v.text.as_deref()).collect::<Vec<_>>().join(" ").to_lowercase();
                if ["\"simulator\"", "simulator.app", "com.apple.iphonesimulator"].iter().any(|n| text.contains(n))
                    && ["quit", "kill", "close"].iter().any(|w| text.contains(w))
                {
                    self.find("ls-sim-quit", Weight::Deny, "osascript: never quit Simulator.app");
                }
                for v in args.iter().chain(&at.stdin) {
                    for script in shell_scripts(v.text.as_deref().unwrap_or_default()) {
                        match script {
                            Some(s) => self.script(&s, at.cwds.clone()),
                            None => self.find("ls-unspelled", Weight::Unread, "osascript: a shell script it puts together from parts"),
                        }
                    }
                }
            }
            "xcrun" => {
                let skip = args.iter().position(|v| !v.starts("-")).unwrap_or(args.len());
                self.command(args.get(skip..).unwrap_or_default(), at);
            }
            "simctl" => {
                let sub = args.first().and_then(|v| v.text.as_deref()).unwrap_or_default();
                if matches!(sub, "shutdown" | "erase" | "delete") {
                    if args.iter().skip(1).any(|v| v.is("all")) {
                        self.find("ls-simctl-all", Weight::Deny, format!("simctl {sub} all: name your own device"));
                    } else {
                        self.quiet(at, &format!("simctl {sub}"), sub == "shutdown" && !has("booted"));
                    }
                }
            }
            "avdmanager" if has("delete") => self.quiet(at, "avdmanager delete", false),
            "rm" => {
                let rec = args.iter().take_while(|v| !v.is("--")).any(recursive_flag);
                let targets = operands(args, &[]);
                for t in &targets {
                    self.delete(t, at, rec, if rec { "rm -r" } else { "rm" });
                }
                let quiet = at.errors_only && at.top && !at.background && targets.iter().all(|t| self.quiet_target(t));
                self.quiet(at, "rm", quiet || targets.is_empty());
            }
            "rmdir" | "unlink" => {
                let targets = operands(args, &[]);
                for t in &targets {
                    self.delete(t, at, false, &cmd);
                }
                // An rmdir that fails left something there; an unlink is an rm.
                self.quiet(
                    at,
                    &cmd,
                    cmd == "rmdir" || at.errors_only && at.top && !at.background && targets.iter().all(|t| self.quiet_target(t)),
                );
            }
            "shred" => {
                let gone = args.iter().any(|v| {
                    v.starts("-") && !v.starts("--") && v.text.as_deref().is_some_and(|t| t.contains('u')) || v.starts("--remove")
                });
                for t in operands(args, &["-n", "-s", "--iterations", "--size"]) {
                    self.write(t, at, "shred");
                    if gone {
                        self.delete(t, at, false, "shred -u");
                    }
                }
            }
            "tee" => {
                for t in operands(args, &[]) {
                    self.write(t, at, "tee");
                }
            }
            "touch" => {
                for t in operands(args, &["-t", "-d", "-r", "-A"]) {
                    self.write(t, at, "touch");
                }
            }
            "truncate" => {
                for t in operands(args, &["-s", "-r", "--size", "--reference"]) {
                    self.write(t, at, "truncate");
                }
            }
            "dd" => {
                for v in args {
                    let file = |t: &String| t.strip_prefix("of=").map(str::to_owned);
                    if v.show.starts_with("of=") || v.starts("of=") {
                        let maybe = v.maybe.iter().filter_map(file).collect();
                        self.write(&Val { text: v.text.as_ref().and_then(file), maybe, ..v.clone() }, at, "dd");
                    }
                }
            }
            "cp" | "mv" | "install" | "ln" => self.copy(&cmd, args, at),
            "link" => self.copy("ln", args, at),
            "waaagh" => self.waaagh(args, at),
            "ditto" => {
                if let [.., last] = operands(args, &["--arch", "--bom"]).as_slice() {
                    self.write(last, at, "ditto");
                }
            }
            "rsync" => self.rsync(args, at),
            "sed" => self.in_place(&cmd, args, at),
            "find" | "bfs" => self.find_command(args, at),
            "fd" if args
                .iter()
                .position(|v| ["-x", "-X", "--exec"].iter().any(|f| v.starts(f)))
                .is_some_and(|p| !reads(args.get(p.saturating_add(1)..).unwrap_or_default())) =>
            {
                self.find("ls-find-sh", Weight::Unread, "fd -x: what it runs on each match is not followed");
            }
            "xargs" => self.xargs(args, at),
            "git" => self.git(args, at),
            "eval" => self.eval(args, at),
            "trap" => {
                if let Some(t) = args.first().and_then(|v| v.text.clone()).filter(|t| t.contains(' ')) {
                    // What `trap` prints is not what the handler does.
                    self.outer.silent = false;
                    self.script(&t, at.cwds.clone());
                }
            }
            "source" | "." => match args.first() {
                Some(v) if v.is("/dev/stdin") || v.starts("/dev/fd/") => self.stdin_script(&cmd, at),
                Some(v) if v.text.is_none() && v.output => {
                    self.find("ls-stdin-procsub", Weight::Code, format!("{cmd} {}: it runs a command's output as code", v.show));
                }
                _ => {}
            },
            "parallel" | "gparallel" => self.find("ls-parallel-opt", Weight::Unread, "parallel: what it runs is not followed; use a loop"),
            "watch" | "gwatch" => self.watch(args, at),
            "direnv" if has("exec") => {
                self.find("ls-direnv", Weight::Unread, "direnv exec: what it runs is not followed; run the command itself");
            }
            "mise" | "rtx" if has("exec") || has("x") => match args.iter().position(|v| v.is("--")) {
                Some(p) if !args.iter().take(p).any(|v| v.starts("-C") || v.starts("--cd") || v.starts("-c")) => {
                    self.command(args.get(p.saturating_add(1)..).unwrap_or_default(), at);
                }
                _ => self.find("ls-mise-opt", Weight::Unread, "mise exec: write -- before the command"),
            },
            "fish" => self.find("ls-unspelled", Weight::Unread, "fish: its script is not read; use sh"),
            n if is_shell(n) => self.shell(n, args, at),
            n if interprets(n) => {
                if n == "perl" {
                    self.in_place(n, args, at);
                }
                if reads_code(n, args) && at.stdin.as_ref().is_none_or(|s| s.output) && (at.piped_in || at.stdin.is_some()) {
                    self.find("ls-stdin-pipe", Weight::Code, format!("{cmd} runs what it reads from another command as code"));
                }
                if let Some(v) = args.iter().find(|v| !v.starts("-")).filter(|v| v.show.starts_with("<(")) {
                    self.find("ls-stdin-procsub", Weight::Code, format!("{cmd} {}: it runs a command's output as code", v.show));
                }
            }
            _ => {}
        }
        self.outer = outer;
    }

    /// This program: its guard runs a command, its scheduler too, and its records are the owner's.
    fn waaagh(&mut self, args: &[Val], at: &At) {
        let texts: Vec<Option<&str>> = args.iter().map(|v| v.text.as_deref()).collect();
        match texts.as_slice() {
            [Some("lane"), Some("guard"), Some("--profile")] => {}
            [Some("lane"), Some("guard"), Some(inner)] => {
                let before = self.findings.len();
                self.script(inner, at.cwds.clone());
                let in_lane = |c: &String| self.places.lane.as_deref().is_some_and(|l| path::inside(c, l));
                let same = !self.guard_env && !at.cwds.is_empty() && at.cwds.iter().all(|c| *c == self.start || in_lane(c));
                let unread = self.findings.iter().skip(before).any(|f| f.weight == Weight::Unread);
                if unread && !same {
                    let text = "waaagh lane guard: a cd or a variable before it changes what it lets through; run it alone".to_owned();
                    self.findings.insert(before, Finding { rule: "ls-guard-changed", weight: Weight::Code, text, path: None });
                } else if unread && guardable(inner) && !self.places.agent && !self.places.known_lane {
                    // It runs under the guard, as the hook would have it.
                    let mut i = 0_usize;
                    self.findings.retain(|f| {
                        i = i.saturating_add(1);
                        i <= before || f.weight != Weight::Unread
                    });
                }
            }
            [Some("lane"), Some("guard"), ..] => {
                self.find("ls-guard-changed", Weight::Code, "waaagh lane guard: write its command out, as one quoted word");
            }
            [Some("lane"), Some("alerts"), Some("mark"), ..] => {
                self.find("ls-alert-mark", Weight::Code, "waaagh lane alerts mark: it records an answer in the owner's name");
            }
            [Some("build"), Some("run"), rest @ ..] => {
                if let Some(p) = rest.iter().position(|t| *t == Some("--")) {
                    self.command(args.get(p.saturating_add(3)..).unwrap_or_default(), at);
                }
            }
            _ => {}
        }
    }

    /// A destructive command run where nobody sees it fail. `fine`: a form that loses nothing by it.
    pub(super) fn quiet(&mut self, at: &At, what: &str, fine: bool) {
        if fine {
            return;
        }
        if at.background {
            self.find("ls-backgrounded", Weight::Ask, format!("backgrounded destructive command ({what} ... &): run it in the foreground"));
        }
        if at.silent {
            self.find("ls-silenced", Weight::Ask, format!("silenced destructive command ({what} ... >/dev/null): let its output show"));
        }
    }

    /// `rm PATH 2>/dev/null`: PATH, written out, is strictly below a temp dir, the state root or the
    /// worktree, or a level or more below the worktree of a live lane, and not in its `.git`.
    fn quiet_target(&self, v: &Val) -> bool {
        let Some(t) = v.text.as_deref().filter(|t| v.literal && t.starts_with('/')) else { return false };
        let dir = if v.glob { t.rfind('/').and_then(|s| t.get(..s)).unwrap_or_default() } else { t };
        let home = path::real(&self.places.home).unwrap_or_default();
        let lanes = |p: &str| {
            ["worktrees.noindex", "worktrees"].iter().any(|d| {
                let Some(rest) = p.strip_prefix(&format!("{home}/{d}/")) else { return false };
                let parts: Vec<&str> = rest.split('/').collect();
                matches!(parts.as_slice(), [repo, name, first, ..] if *first != ".git" && self.places.lanes.contains(&format!("{home}/{d}/{repo}/{name}")))
            })
        };
        let users = |r: &str| matches!(r, "/var/folders" | "/private/var/folders");
        // A user's temp dir there is X/Y/T.
        let temp = |p: &str| {
            let rest = p.strip_prefix("/private").unwrap_or(p).strip_prefix("/var/folders/")?;
            let parts: Vec<&str> = rest.split('/').collect();
            let [x, y, "T", _, ..] = parts.as_slice() else { return None };
            Some(format!("/private/var/folders/{x}/{y}/T"))
        };
        let temps = ["/tmp", "/private/tmp"].map(str::to_owned);
        !dir.contains(['*', '?', '['])
            && path::entry(&path::norm(dir, "/")).is_some_and(|p| {
                lanes(&p)
                    || temp(&p).is_some_and(|r| !path::inside(&home, &r))
                    || self
                        .places
                        .deletable()
                        .iter()
                        .chain(&temps)
                        .any(|r| !users(r) && path::below(&p, r) && (!path::inside(&home, r) || !path::inside(&p, &home)))
            })
    }

    fn kill(&mut self, args: &[Val], at: &At) {
        let mut i = 0;
        let mut zero = false;
        match args.first().and_then(|v| v.text.as_deref()) {
            Some("-l" | "-L" | "--list") => return,
            Some("-s" | "-n") => {
                zero = args.get(1).is_some_and(|v| v.is("0"));
                i = 2;
            }
            Some("-1") if args.len() == 1 => {
                self.find("ls-kill-all", Weight::Deny, "kill -1: every process you own");
                return;
            }
            Some(t) if t.starts_with('-') && t != "--" => {
                zero = t == "-0";
                i = 1;
            }
            _ => {}
        }
        if zero {
            return;
        }
        let pids: Vec<&Val> = args.iter().skip(i).filter(|v| !v.is("--")).collect();
        if pids.iter().any(|v| v.is("-1")) {
            self.find("ls-kill-all", Weight::Deny, "kill -1: every process you own");
        }
        if pids.iter().any(|v| v.search) {
            self.find("ls-kill-search", Weight::Deny, "kill of what a process search found: kill only the PIDs you recorded, by number");
        } else if self.listed && pids.iter().any(|v| v.text.is_none() && !v.own_pid && (!v.kept || self.listed_file)) {
            // By an array, a function's operand or a file, what the search found is not followed.
            self.find(
                "ls-kill-search",
                Weight::Deny,
                "kill of a PID that may be one a process search in this command found: kill only the PIDs you recorded, by number",
            );
        }
        // Silence hides only "already stopped" for a process this command started or a recorded PID.
        let recorded = |v: &&Val| {
            let number = |t: &str| t.parse::<u32>().is_ok_and(|n| n > 1);
            v.own_pid
                || v.text.as_deref().is_some_and(number)
                || (at.errors_only
                    && !at.background
                    && at.reads_before
                    && v.cat.as_deref().is_some_and(|f| {
                        let read = |c: &String| {
                            std::fs::read_to_string(path::norm(f, c))
                                .is_ok_and(|t| !t.trim().is_empty() && t.split_whitespace().all(number))
                        };
                        !at.cwds.is_empty() && at.cwds.iter().all(read)
                    }))
        };
        self.quiet(at, "kill", !at.background && pids.iter().all(recorded));
    }

    /// `cp`, `mv`, `install` and `ln`.
    fn copy(&mut self, cmd: &str, args: &[Val], at: &At) {
        let valued: &[&str] = match cmd {
            "install" => {
                &["-m", "-o", "-g", "-S", "-t", "-B", "-f", "-h", "-l", "-M", "-N", "-T", "-D", "--mode", "--owner", "--group", "--suffix"]
            }
            _ => &["-S", "-t", "--suffix", "--target-directory"],
        };
        let ops = operands(args, valued);
        let make_dirs = cmd == "install"
            && args.iter().any(|v| {
                v.is("--directory") || v.text.as_deref().is_some_and(|t| t.starts_with('-') && !t.starts_with("--") && t.contains('d'))
            });
        if make_dirs {
            for o in ops {
                self.write(o, at, "install -d");
            }
            return;
        }
        let dir = target_dir(args);
        let (sources, dest) = match (&dir, ops.as_slice()) {
            (Some(d), all) => (all.to_vec(), Some(d.clone())),
            (None, [one]) if cmd == "ln" => (vec![*one], Some(Val::known("."))),
            (None, [from @ .., last]) if !from.is_empty() => (from.to_vec(), Some((*last).clone())),
            // `cp -S a ~/x`, `install -D a ~/x`: the option takes a value in one of GNU's and the Mac's.
            (None, [last]) if args.iter().any(|v| v.starts("-S") || cmd == "install" && (v.starts("-D") || v.starts("-T"))) => {
                (Vec::new(), Some((*last).clone()))
            }
            _ => return,
        };
        let links = cmd == "ln"
            || cmd == "install" && args.iter().any(|v| v.starts("-l"))
            || cmd == "cp"
                && args.iter().any(|v| {
                    v.is("--link")
                        || v.is("--symbolic-link")
                        || v.text.as_deref().is_some_and(|t| t.starts_with('-') && !t.starts_with("--") && t.contains(['s', 'l']))
                });
        if let Some(d) = &dest {
            if self.setup_copy(cmd, &sources, d, at) {
                return;
            }
            let before = self.findings.len();
            self.write(d, at, cmd);
            if self.findings.len() > before
                && let Some(files) = self.copied(&sources, d, args, at)
            {
                self.findings.truncate(before);
                for f in files {
                    self.write(&f, at, cmd);
                    if self.findings.len() > before {
                        break;
                    }
                }
            }
        }
        for s in &sources {
            if cmd == "mv" {
                let rec = s
                    .text
                    .as_deref()
                    .is_none_or(|t| at.cwds.iter().any(|c| std::fs::symlink_metadata(path::norm(t, c)).is_ok_and(|m| m.is_dir())));
                self.delete(s, at, rec, "mv source");
            }
            if links && self.places.lane.is_some() {
                self.link_target(s, dest.as_ref(), args, at, cmd);
            }
        }
    }

    /// The files a copy of `sources` makes in the folder `dest`, in the owner's session, which is asked
    /// about a file and not the folder. None when one name is not known (`cp -R x/. d`, a glob).
    fn copied(&self, sources: &[&Val], dest: &Val, args: &[Val], at: &At) -> Option<Vec<Val>> {
        // Options that surely take no value and change no name, on a Mac and in GNU's.
        let plain = |v: &Val| {
            v.text.as_deref().is_some_and(|t| {
                matches!(t, "--" | "--recursive" | "--force" | "--verbose" | "--archive" | "--no-clobber" | "-t")
                    || t.starts_with('-') && t.chars().skip(1).all(|c| "RrapfvnicHLPX".contains(c))
            })
        };
        let dir = dest.text.as_deref()?;
        let is_dir = |c: &String| path::walk(dir, c).is_some_and(|p| std::path::Path::new(&p).is_dir());
        if self.places.known_lane
            || self.places.agent
            || sources.is_empty()
            || args.iter().any(|v| v.starts("-") && !plain(v))
            || at.cwds.is_empty()
            || !at.cwds.iter().all(is_dir)
        {
            return None;
        }
        let name = |s: &&Val| {
            let name = s.text.as_deref().map_or(s.tail.as_deref(), |t| t.rsplit('/').next())?;
            // `$X/a.md` with a blank in X is two names.
            let several = s.glob || s.text.is_none() && s.splits;
            let real = !matches!(name, "" | "." | "..");
            (real && !several).then(|| Val::known(&format!("{}/{name}", dir.trim_end_matches('/'))))
        };
        sources.iter().map(name).collect()
    }

    /// A link's target counts as written: what follows can write through the link.
    fn link_target(&mut self, target: &Val, dest: Option<&Val>, args: &[Val], at: &At, cmd: &str) {
        let symbolic = args.iter().any(|v| {
            v.is("--symbolic")
                || v.is("--symbolic-link")
                || v.text.as_deref().is_some_and(|t| t.starts_with('-') && !t.starts_with("--") && t.contains('s'))
        });
        let relative = target.text.as_deref().is_some_and(|t| !t.starts_with('/'));
        let mut from = at.clone();
        if symbolic
            && relative
            && let Some(d) = dest.and_then(|d| d.text.as_deref())
        {
            // A symlink's relative target starts at the link's own directory.
            from.cwds = at
                .cwds
                .iter()
                .filter_map(|c| path::walk(d, c))
                .map(|p| if std::path::Path::new(&p).is_dir() { p } else { path::norm("..", &p) })
                .collect();
        }
        if target.text.is_none() && target.maybe.is_empty() && !self.places.known_lane && !self.places.agent {
            self.find("ls-link-target", Weight::Unread, format!("{cmd} {}: a link to a path the hook cannot spell out", target.show));
        }
        self.write(target, &from, &format!("{cmd} (the link's target)"));
    }

    /// `cp <checkout>/android/local.properties <worktree>/android/`, a step of setting up a worktree
    /// of this repository, in the owner's session.
    fn setup_copy(&self, cmd: &str, sources: &[&Val], dest: &Val, at: &At) -> bool {
        const FILE: &str = "android/local.properties";
        let from = |v: &&Val| v.text.as_deref().is_some_and(|t| t == FILE || t.ends_with(&format!("/{FILE}")));
        if cmd != "cp" || self.places.known_lane || self.places.agent || !sources.iter().all(from) {
            return false;
        }
        let Some(common) = &self.places.common_dir else { return false };
        let to = |c: &String| dest.text.as_deref().and_then(|t| path::walk(t, c));
        !at.cwds.is_empty()
            && at.cwds.iter().all(|c| {
                to(c).and_then(|p| p.trim_end_matches("/local.properties").strip_suffix("/android").map(str::to_owned)).is_some_and(|top| {
                    std::fs::read_to_string(format!("{top}/.git"))
                        .ok()
                        .and_then(|t| t.lines().next().and_then(|l| l.strip_prefix("gitdir: ")).map(str::to_owned))
                        .is_some_and(|g| std::path::Path::new(&top).join(g).ancestors().any(|a| path::same_file(a, common)))
                })
            })
    }

    fn rsync(&mut self, args: &[Val], at: &At) {
        let ops = operands(args, RSYNC_VALUES);
        let [sources @ .., dest] = ops.as_slice() else { return };
        let remote = |v: &Val| v.text.as_deref().is_some_and(|t| t.split('/').next().is_some_and(|h| h.contains(':')));
        if args.iter().any(|v| v.is("-n") || v.is("--dry-run")) || sources.is_empty() {
            return;
        }
        if !remote(dest) {
            self.write(dest, at, "rsync");
            if args.iter().any(|v| v.starts("--del")) {
                self.delete_in(dest, "", at, true, "rsync --delete");
            }
        }
        if args.iter().any(|v| v.starts("--remove-s")) {
            for s in sources.iter().filter(|s| !remote(s)) {
                self.delete(s, at, true, "rsync --remove-source-files");
            }
        }
    }

    /// `sed -i` and `perl -i`.
    fn in_place(&mut self, cmd: &str, args: &[Val], at: &At) {
        let cluster = |v: &Val, c: char| v.text.as_deref().is_some_and(|t| t.starts_with('-') && !t.starts_with("--") && t.contains(c));
        let on = if cmd == "perl" {
            args.iter().any(|v| cluster(v, 'i') && !v.starts("-I") && !v.starts("-M"))
        } else {
            args.iter().any(|v| cluster(v, 'i') || v.starts("-I") || v.starts("--in-place"))
        };
        if !on {
            return;
        }
        let ops: Vec<&Val> =
            operands(args, &["-e", "-f", "-l", "-E", "--expression", "--file"]).into_iter().filter(|v| !v.is("")).collect();
        // sed's -E takes no value; perl's and sed's -e does.
        let ops = if cmd != "perl" && args.iter().any(|v| v.is("-E")) {
            operands(args, &["-e", "-f", "-l", "--expression", "--file"]).into_iter().filter(|v| !v.is("")).collect()
        } else {
            ops
        };
        let scripted = args.iter().any(|v| cluster(v, 'e') || v.is("-f") || v.starts("--expression") || v.starts("--file"));
        for f in ops.iter().skip(usize::from(!scripted)) {
            self.write(f, at, if cmd == "perl" { "perl -i" } else { "sed -i" });
        }
    }

    fn eval(&mut self, args: &[Val], at: &At) {
        if let Some(words) = args.iter().map(|v| v.text.as_deref()).collect::<Option<Vec<_>>>() {
            self.script(&words.join(" "), at.cwds.clone());
            return;
        }
        // `eval "$(brew shellenv)"`: its output is not seen, but it prints settings.
        let words = match args {
            [one] => one.runs.as_deref().and_then(|w| w.split_first()),
            _ => None,
        };
        if words.is_some_and(|(name, args)| input::prints_settings(&known(name), args)) {
            return;
        }
        if args.iter().any(|v| v.output) {
            self.find("ls-eval-subst", Weight::Code, "eval of a command's output: it runs code nobody has seen");
        } else {
            self.find("ls-unspelled", Weight::Unread, "eval of an expansion: write the command itself");
        }
    }

    fn shell(&mut self, sh: &str, args: &[Val], at: &At) {
        let mut i = 0;
        let mut script = false;
        while let Some(v) = args.get(i) {
            let Some(t) = v.text.as_deref() else { break };
            if !(t.starts_with('-') || t.starts_with('+')) || t.len() < 2 {
                break;
            }
            i = i.saturating_add(1);
            if t == "--" {
                break;
            }
            if t == "--help" || t == "--version" {
                return;
            }
            if matches!(t, "--rcfile" | "--init-file" | "--emulate") {
                i = i.saturating_add(1);
            }
            if !t.starts_with("--") {
                script |= t.contains('c');
                if t.ends_with('o') || t.ends_with('O') {
                    i = i.saturating_add(1);
                }
                if t == "-s" {
                    self.stdin_script(sh, at);
                    return;
                }
            }
        }
        let Some(v) = args.get(i) else {
            self.stdin_script(sh, at);
            return;
        };
        if script {
            if matches!(sh, "sh" | "dash") && v.text.as_deref().is_some_and(plain_shell_runs) {
                self.find("ls-cmd-expansion", Weight::Unread, format!("{sh} -c: in a plain shell (( and [[ run commands; use [ ] or bash"));
            }
            match &v.text {
                Some(t) => self.script(&t.clone(), at.cwds.clone()),
                None if v.output => self.find("ls-unspelled", Weight::Code, format!("{sh} -c: it runs a command's output as code")),
                None => self.find(
                    "ls-unspelled",
                    Weight::Unread,
                    format!("{sh} -c: its script holds an expansion; put the commands in the script itself"),
                ),
            }
        } else if v.is("-") || v.is("/dev/stdin") || v.starts("/dev/fd/") {
            self.stdin_script(sh, at);
        } else if v.text.is_none() && v.show.starts_with("<(") {
            self.find("ls-stdin-procsub", Weight::Code, format!("{sh} {}: it runs a command's output as code", v.show));
        }
    }

    /// `watch`, whose words a shell runs, joined.
    fn watch(&mut self, args: &[Val], at: &At) {
        let mut i = 0;
        while let Some(v) = args.get(i) {
            let t = v.text.as_deref().unwrap_or(&v.show);
            if !t.starts_with('-') || t.len() < 2 {
                break;
            }
            i = i.saturating_add(1);
            let next = args.get(i);
            match t.split('=').next().unwrap_or_default() {
                "--" => break,
                "--help" | "--version" => return,
                "--interval" | "--equexit" => i = i.saturating_add(usize::from(!t.contains('='))),
                "--shotsdir" => {
                    let glued = t.split_once('=').map(|(_, d)| Val { text: v.text.as_ref().map(|_| d.to_owned()), ..v.clone() });
                    i = i.saturating_add(usize::from(glued.is_none()));
                    if let Some(d) = glued.as_ref().or(next) {
                        self.write(d, at, "watch --shotsdir");
                    }
                }
                "--beep" | "--chgexit" | "--color" | "--differences" | "--errexit" | "--exec" | "--no-color" | "--no-linewrap"
                | "--no-rerun" | "--no-title" | "--no-wrap" | "--precise" => {}
                o if o.starts_with("--") => return self.watch_option(t),
                _ => {
                    // A letter with a value takes the rest of the cluster, or the next word.
                    let Some((at_value, c)) = t.char_indices().skip(1).find(|(_, c)| !"bcCegprtwx".contains(*c)) else { continue };
                    let glued = t.get(at_value.saturating_add(1)..).filter(|r| !r.is_empty());
                    match c {
                        'h' | 'v' => return,
                        'd' => {}
                        'n' | 'q' => i = i.saturating_add(usize::from(glued.is_none())),
                        's' => {
                            i = i.saturating_add(usize::from(glued.is_none()));
                            if let Some(d) = glued.map(Val::known).as_ref().or(next) {
                                self.write(d, at, "watch -s");
                            }
                        }
                        _ => return self.watch_option(t),
                    }
                }
            }
        }
        let words = args.get(i..).unwrap_or_default();
        match words.iter().map(|v| v.text.as_deref()).collect::<Option<Vec<_>>>() {
            Some(w) => self.script(&w.join(" "), at.cwds.clone()),
            None => self.find("ls-unspelled", Weight::Unread, "watch: its command holds an expansion"),
        }
    }

    fn watch_option(&mut self, t: &str) {
        self.find("ls-wrap-opt", Weight::Unread, format!("watch {t}: an option the hook does not know"));
    }

    /// A shell that reads its script from stdin.
    pub(super) fn stdin_script(&mut self, sh: &str, at: &At) {
        // The script has read it.
        self.outer.stdin = None;
        match &at.stdin {
            Some(Val { text: Some(t), .. }) => self.script(&t.clone(), at.cwds.clone()),
            Some(v) if v.output => self.find("ls-stdin-procsub", Weight::Code, format!("{sh}: it runs a command's output as code")),
            Some(_) => self.find("ls-stdin-expansion", Weight::Unread, format!("{sh}: the script on its stdin holds an expansion")),
            None if at.piped_in => self.find("ls-stdin-pipe", Weight::Code, format!("{sh}: it runs what is piped to it as code")),
            None => {}
        }
    }
}

/// `text` has a program named by a path with a glob where bash and zsh read arithmetic or a condition:
/// `((/bin/r? x))`. A plain shell runs it.
fn plain_shell_runs(text: &str) -> bool {
    let after = |mark: &str| text.match_indices(mark).filter_map(|(i, m)| text.get(i.saturating_add(m.len())..)).collect::<Vec<_>>();
    let program = |t: &&str| {
        let word = t.trim_start_matches([' ', '(']).split([' ', ')', ';', '&', '|']).next().unwrap_or_default();
        word.starts_with('/') && word.contains(['*', '?', '['])
    };
    let opens = after("((").iter().any(program);
    opens || text.contains("[[") && ["||", "&&"].iter().any(|m| after(m).iter().any(program))
}

/// The commands `AppleScript` gives to `do shell script`; `None` for one that is not a single literal.
fn shell_scripts(text: &str) -> Vec<Option<String>> {
    let lower = text.to_ascii_lowercase();
    let after = lower.match_indices("do shell script").filter_map(|(i, w)| text.get(i.saturating_add(w.len())..));
    after
        .map(|rest| {
            let mut chars = rest.trim_start().strip_prefix('"')?.chars();
            let mut out = String::new();
            loop {
                match chars.next()? {
                    '"' => break,
                    '\\' => out.push(match chars.next()? {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        c => c,
                    }),
                    c => out.push(c),
                }
            }
            (!chars.as_str().trim_start().starts_with('&')).then_some(out)
        })
        .collect()
}
