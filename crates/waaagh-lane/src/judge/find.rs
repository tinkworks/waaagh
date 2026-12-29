//! `find` and `xargs`, which run other commands on paths they come up with.

use super::{At, Judge, Val, Weight, input, tools};
use crate::code;

/// A name below a start that stands for any match.
const MATCH: &str = ".match";

impl Judge<'_> {
    #[expect(clippy::too_many_lines, reason = "find's arguments in the order it reads them: starts, tests, actions")]
    pub(crate) fn find_command(&mut self, args: &[Val], at: &At) {
        let mut i = 0;
        let mut follow = false;
        while let Some(v) = args.get(i) {
            match v.text.as_deref() {
                Some("-L" | "-H") => follow = true,
                Some("-P") => follow = false,
                Some("-E" | "-X" | "-d" | "-s" | "-x") => {}
                Some("-f") => i = i.saturating_add(1),
                _ => break,
            }
            i = i.saturating_add(1);
        }
        let is_expr =
            |v: &Val| v.text.as_deref().is_some_and(|t| (t.starts_with('-') && t.len() > 1) || matches!(t, "(" | ")" | "!" | ","));
        let mut starts: Vec<Val> = args.iter().skip(i).take_while(|v| !is_expr(v)).cloned().collect();
        let expr: Vec<Val> = args.iter().skip(i.saturating_add(starts.len())).cloned().collect();
        if starts.is_empty() {
            starts.push(Val::known("."));
        }
        // What an -exec runs holds no test of this find.
        let mut inside = false;
        let tests: Vec<Option<&str>> = expr
            .iter()
            .enumerate()
            .map(|(i, v)| {
                let t = v.text.as_deref();
                if inside {
                    let batch = v.is("+") && i.checked_sub(1).and_then(|p| expr.get(p)).is_some_and(|p| p.is("{}"));
                    inside = !(v.is(";") || batch);
                    return None;
                }
                inside = matches!(t, Some("-exec" | "-execdir" | "-ok" | "-okdir"));
                t
            })
            .collect();
        let has = |names: &[&str]| tests.iter().flatten().any(|t| names.contains(t));
        let acts = has(&["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprintf", "-fls", "-fprint0"]);
        // An unknown word among the tests can be an action; one among the starts, an option.
        let loose = expr.iter().any(|v| v.text.is_none() && !v.quoted) || starts.iter().skip(1).any(|v| v.text.is_none());
        if loose && self.places.lane.is_some() {
            self.find("ls-cmd-expansion", Weight::Unread, "find: a word the hook cannot spell out may be an action");
        }
        if !acts {
            return;
        }
        follow |= has(&["-follow"]);
        let word = |i: usize| tests.get(i).copied().flatten();
        // The start itself is no match when a test before the first action excludes it and nothing
        // offers a second branch.
        let first = expr
            .iter()
            .position(|v| matches!(v.text.as_deref(), Some("-delete" | "-exec" | "-execdir" | "-ok" | "-okdir")))
            .unwrap_or(expr.len());
        let branches = has(&["-o", "-or", "!", "-not", ",", "(", ")"]);
        let deep = (0..expr.len())
            .any(|i| word(i) == Some("-mindepth") && word(i.saturating_add(1)).is_some_and(|n| n.parse::<u32>().is_ok_and(|n| n > 0)));
        let named = (0..first).any(|i| {
            let value = word(i.saturating_add(1));
            match word(i) {
                Some("-name" | "-iname") => value.is_some_and(|p| {
                    let known = p.trim_matches('*');
                    !known.is_empty()
                        && !known.contains(['*', '?', '[', '\\'])
                        && starts.iter().all(|s| {
                            // It looks at the start's last part as written: `.` for `.`, `..` for `a/..`.
                            let last = s.text.as_deref().filter(|_| !s.glob).and_then(|t| t.trim_end_matches('/').rsplit('/').next());
                            last.is_some_and(|l| !l.is_empty() && !l.to_lowercase().contains(&known.to_lowercase()))
                        })
                }),
                Some("-type") => {
                    value.is_some_and(|t| t != "d" && !t.contains(','))
                        && starts.iter().all(|s| {
                            s.text.as_deref().is_some_and(|t| {
                                at.cwds.iter().all(|c| crate::path::walk(t, c).is_some_and(|p| std::path::Path::new(&p).is_dir()))
                            })
                        })
                }
                _ => false,
            }
        });
        let itself = !deep && (branches || !named);
        let mut i = 0;
        while i < expr.len() {
            let here = word(i).unwrap_or_default().to_owned();
            i = i.saturating_add(1);
            match here.as_str() {
                "-delete" => {
                    for s in &starts {
                        if follow {
                            self.find(
                                "ls-find-links",
                                Weight::Unread,
                                format!("find -delete {}: it follows links; drop -L, -H or -follow", s.show),
                            );
                        }
                        // -delete of the start leaves `.` alone, but not the start by name.
                        if itself { self.delete(s, at, true, "find -delete") } else { self.delete_in(s, "", at, true, "find -delete") }
                    }
                    self.quiet(at, "find -delete", false);
                }
                "-fprint" | "-fprintf" | "-fls" | "-fprint0" => {
                    if let Some(v) = expr.get(i) {
                        self.write(v, at, "find -fprint");
                    }
                }
                "-exec" | "-execdir" | "-ok" | "-okdir" => {
                    let rest = expr.get(i..).unwrap_or_default();
                    let len = rest
                        .iter()
                        .enumerate()
                        .position(|(k, v)| v.is(";") || (v.is("+") && k > 0 && rest.get(k.saturating_sub(1)).is_some_and(|p| p.is("{}"))))
                        .unwrap_or(rest.len());
                    let cmd: Vec<Val> = rest.iter().take(len).cloned().collect();
                    i = i.saturating_add(len);
                    self.on_match(&cmd, &starts, at, &Match { itself, follow, dir: here.ends_with("dir") });
                }
                _ => {}
            }
        }
    }

    /// A command `find` runs on each match.
    fn on_match(&mut self, cmd: &[Val], starts: &[Val], at: &At, m: &Match) {
        let name = cmd.first().and_then(tools::name).unwrap_or_default();
        if tools::reads(cmd) {
            return;
        }
        // Forms whose path is not the match alone, or a script of its own: not followed here.
        // `{}.bak` is beside the match, and so is `./{}` in the match's own folder.
        let beside = |v: &Val| {
            v.text.as_deref().and_then(|t| t.strip_prefix("./").or(Some(t))).and_then(|t| t.strip_prefix("{}")).map(str::to_owned)
        };
        let joined = cmd.iter().any(|v| v.show.contains("{}") && beside(v).is_none_or(|t| t.contains('/') || t.contains("{}")));
        let elsewhere = m.dir && cmd.iter().skip(1).any(|v| !v.starts("-") && beside(v).is_none());
        if elsewhere || m.follow || joined || tools::is_shell(&name) || cmd.iter().any(|v| v.text.is_none()) {
            let script = cmd.iter().rev().take_while(|v| !v.is("-c")).last();
            if tools::is_shell(&name)
                && script
                    .and_then(|v| v.text.as_deref())
                    .is_some_and(|t| script.is_some_and(|v| tools::name(v).as_deref() != Some(name.as_str())) && tools::script_reads(t))
            {
                return;
            }
            self.find(
                "ls-find-sh",
                Weight::Unread,
                format!("find -exec {name}: what it does to each match is not followed; name the paths"),
            );
            return;
        }
        for s in starts {
            let below = Val {
                text: s.text.as_ref().map(|t| format!("{t}/{MATCH}")),
                glob: s.glob,
                show: format!("{}/...", s.show),
                deep: true,
                ..Val::default()
            };
            for (stand, used) in [(below, true), (s.clone(), m.itself)] {
                if used {
                    let words: Vec<Val> = cmd
                        .iter()
                        .map(|v| match beside(v).filter(|_| v.show.contains("{}")) {
                            Some(end) => Val { text: stand.text.as_ref().map(|t| format!("{t}{end}")), ..stand.clone() },
                            None => v.clone(),
                        })
                        .collect();
                    self.command(&words, at);
                }
            }
        }
    }

    #[expect(clippy::too_many_lines, reason = "xargs's options, then one arm per command it may run")]
    pub(crate) fn xargs(&mut self, args: &[Val], at: &At) {
        let mut i = 0;
        let mut replace: Option<String> = None;
        while let Some(v) = args.get(i) {
            let Some(t) = v.text.as_deref() else { break };
            if !t.starts_with('-') || t == "-" {
                break;
            }
            i = i.saturating_add(1);
            match t {
                "--help" | "--version" => return,
                "-I" | "-J" => {
                    replace = args.get(i).and_then(|v| v.text.clone());
                    i = i.saturating_add(1);
                }
                "-n" | "-P" | "-L" | "-R" | "-S" | "-s" | "-E" | "-d" | "-a" | "--max-args" | "--max-procs" | "--delimiter"
                | "--arg-file" => i = i.saturating_add(1),
                "-0" | "-r" | "-t" | "-p" | "-o" | "-x" | "--null" | "--no-run-if-empty" | "--verbose" => {}
                t if t.starts_with("-I") => replace = t.get(2..).map(str::to_owned),
                t if ["-n", "-P", "-L", "-s", "-d", "-0", "-r", "-t", "--max-", "--delimiter="].iter().any(|p| t.starts_with(p)) => {
                    // A cluster such as `-0n1`, or `-0I{}`.
                    if let Some((_, r)) = t.split_once('I') {
                        replace = if r.is_empty() { args.get(i).and_then(|v| v.text.clone()) } else { Some(r.to_owned()) };
                        if r.is_empty() {
                            i = i.saturating_add(1);
                        }
                    } else if t.len() == t.trim_end_matches(['n', 'P', 'L', 's', 'd']).len().saturating_add(1) && !t.starts_with("--") {
                        i = i.saturating_add(1);
                    }
                }
                _ => {
                    self.find("ls-wrap-opt", Weight::Unread, format!("xargs {t}: an option the hook does not know"));
                    return;
                }
            }
        }
        let holds = |v: &Val| replace.as_deref().is_some_and(|r| v.show.contains(r));
        let inner: Vec<Val> = args
            .get(i..)
            .unwrap_or_default()
            .iter()
            .map(|v| Val { input: holds(v), leads: replace.as_deref().is_some_and(|r| v.show.starts_with(r)), ..v.clone() })
            .collect();
        let whole = inner.as_slice();
        let inner = tools::unwrap_simple(whole);
        let Some(first) = inner.first() else {
            // `xargs sudo`: the input is the command. `xargs command -v` only looks one up.
            if whole.last().is_some_and(|v| !["-v", "-V", "--help", "--version"].iter().any(|f| v.is(f))) {
                self.find("ls-xargs-code", Weight::Code, "xargs runs its input as a command");
            }
            return;
        };
        let input = |v: &Val| v.input;
        let Some(name) = Some(first).filter(|v| v.text.is_some() && !input(v)).and_then(tools::name) else {
            self.find("ls-xargs-code", Weight::Code, "xargs runs its input as a command");
            return;
        };
        let args = inner.get(1..).unwrap_or_default();
        let rec = args.iter().any(tools::recursive_flag);
        let bound = self.places.known_lane || self.places.agent;
        match name.as_str() {
            "kill" | "pkill" | "killall" => {
                self.find("ls-xargs-kill", Weight::Deny, "xargs kill: kill only the PIDs you recorded, by number");
            }
            "rm" if rec => {
                self.find("ls-xargs-rm-r", Weight::Deny, "xargs rm -r: the paths come from its input; list them and delete literal paths");
            }
            "mv" => self.find("ls-xargs-move", Weight::Unread, "xargs mv: the paths come from its input"),
            "rm" | "unlink" | "rmdir" | "shred" => {
                self.find(
                    "ls-xargs-delete",
                    Weight::Unread,
                    format!("xargs {name}: it deletes the paths read from its input; list them and delete literal paths"),
                );
            }
            // Into a folder that is named, and nothing deleted, it is judged as any `rsync`.
            "rsync" | "find" | "fd" if !(tools::reads(inner) || name == "rsync" && replace.is_some() && copies_to_a_name(args)) => {
                self.find("ls-xargs-delete", Weight::Unread, format!("xargs {name}: it may delete the paths read from its input"));
            }
            "tee" | "truncate" | "dd" | "touch" if self.places.lane.is_none() => {}
            "tee" | "truncate" | "dd" | "touch" => {
                self.find("ls-xargs-write", Weight::Lane, format!("xargs {name}: it writes the paths read from its input"));
            }
            "chmod" | "chown" | "chgrp" | "chflags" if inner.iter().skip(1).any(|v| v.is("-R") || v.starts("-R")) => {
                self.find("ls-xargs-recursive", Weight::Lane, format!("xargs {name} -R: the paths come from its input"));
            }
            n if tools::is_shell(n) => {
                let script =
                    inner.iter().skip(1).skip_while(|v| !v.starts("-") || !v.text.as_deref().is_some_and(|t| t.ends_with('c'))).nth(1);
                match script {
                    None => self.find("ls-xargs-code", Weight::Code, format!("xargs {n}: it runs its input as code")),
                    Some(s) if input(s) && s.text.as_deref() == replace.as_deref() => {
                        self.find("ls-xargs-code", Weight::Code, format!("xargs {n} -c: it runs its input as code"));
                    }
                    Some(s) if s.text.as_deref().is_some_and(tools::script_reads) => {}
                    Some(_) => self.find(
                        "ls-xargs-sh-pass",
                        Weight::Unread,
                        format!("xargs {n} -c: the script may write or delete what it reads from the input"),
                    ),
                }
            }
            _ if tools::reads(inner) => {}
            "tar" | "bsdtar" | "gtar" if input::names_tar_dir(args, replace.as_deref()) => {
                self.find("ls-xargs-tar", Weight::Lane, "xargs tar: it unpacks into the folders its input names");
            }
            // The input is the last path, where it writes, and `..` in it leads out of a folder that is named.
            "cp" | "install" | "ln" | "ditto" if !bound && (replace.is_none() || inner.last().is_some_and(input)) => {
                self.find("ls-xargs-write", Weight::Unread, format!("xargs {name}: it writes the paths read from its input"));
            }
            "cp" | "install" | "ln" | "ditto" | "curl" | "wget" | "sort" | "unzip"
                if bound && input::names_output(&name, args, replace.as_deref()) =>
            {
                self.find("ls-xargs-write", Weight::Unread, format!("xargs {name}: it writes the paths read from its input"));
            }
            n if tools::interprets(n) && runs_input(n, args, replace.as_deref()) => {
                self.find("ls-xargs-code", Weight::Code, format!("xargs {n}: code made with its input may write, delete or run something"));
            }
            _ => {
                // The input is one more operand, or stands where the replace string is.
                let mut words: Vec<Val> = whole
                    .iter()
                    .map(|v| if input(v) { Val { show: v.show.clone(), input: true, leads: v.leads, ..Val::default() } } else { v.clone() })
                    .collect();
                if replace.is_none() {
                    words.push(Val { show: "(its input)".to_owned(), input: true, leads: true, ..Val::default() });
                }
                self.command(&words, at);
            }
        }
    }
}

/// `rsync ARGS` under `xargs` deletes nothing, writes only to its last operand, and has its input only
/// as what is copied.
fn copies_to_a_name(args: &[Val]) -> bool {
    let also = ["--backup-dir", "--del", "--log-file", "--only-write", "--partial-dir", "--remove", "--temp-dir", "--write-batch", "-T"];
    let ops = tools::operands(args, tools::RSYNC_VALUES);
    let given = args.iter().filter(|v| v.input).count();
    ops.last().is_some_and(|v| v.text.is_some() && !v.input)
        && given == ops.iter().filter(|v| v.input).count()
        && !args.iter().any(|v| also.iter().any(|o| v.starts(o)))
}

/// Under `xargs` the interpreter `name` runs code that is its input, or that its input is put into and
/// that may do more than read.
fn runs_input(name: &str, args: &[Val], replace: Option<&str>) -> bool {
    match (input::code(name, args), replace) {
        (input::Code::Missing, None) => true,
        (input::Code::Is(c), Some(r)) => c.starts_with(r) || c.contains(r) && code::writes(name, c),
        _ => false,
    }
}

struct Match {
    /// `find` also yields the start itself.
    itself: bool,
    follow: bool,
    dir: bool,
}
