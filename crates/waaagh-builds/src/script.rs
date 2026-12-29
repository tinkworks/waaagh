//! What a shell's or an interpreter's command runs, for its history key (docs/build-scheduler.md,
//! section 4, History; waaagh#871): `bash -c` and `bash` alone say nothing of what a command needs.
//!
//! `timeout 600` and `env` say as little, so a command they start is keyed as if it ran alone.
//!
//! A command misread here only learns under another key: the key names it, nothing runs from it.

/// A program whose arguments name what it runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Lang {
    Node,
    /// Perl and Ruby: `-e CODE`.
    Perl,
    Python,
    Shell,
}

impl Lang {
    fn of(prog: &str) -> Option<Lang> {
        Some(match prog {
            "bash" | "dash" | "fish" | "ksh" | "sh" | "zsh" => Lang::Shell,
            "node" => Lang::Node,
            "perl" | "ruby" => Lang::Perl,
            p if p.strip_prefix("python").is_some_and(|v| v.bytes().all(|b| b.is_ascii_digit() || b == b'.')) => Lang::Python,
            _ => return None,
        })
    }

    /// Whether `a` says that code follows, as `-c` does and `-lc`.
    fn code(self, a: &str) -> bool {
        let cluster = a.starts_with('-') && !a.starts_with("--");
        match self {
            Lang::Node => ["-e", "-p", "-pe", "--eval", "--print"].contains(&a),
            Lang::Perl => cluster && (a.ends_with('e') || a.ends_with('E')),
            Lang::Python => cluster && a.ends_with('c'),
            Lang::Shell => cluster && a.contains('c'),
        }
    }

    /// Whether the option `a` takes the next word.
    fn value(self, a: &str) -> bool {
        match self {
            Lang::Node => ["-r", "--require", "--import"].contains(&a),
            Lang::Perl => ["-I", "-r"].contains(&a),
            Lang::Python => ["-W", "-X"].contains(&a),
            Lang::Shell => ["--init-file", "--rcfile"].contains(&a) || (!a.starts_with("--") && (a.ends_with('o') || a.ends_with('O'))),
        }
    }

    fn option(self, a: &str) -> bool {
        a.len() > 1 && (a.starts_with('-') || (self == Lang::Shell && a.starts_with('+')))
    }
}

/// The options of `prog` that take the next word, if it is a program that only starts another.
fn launcher(prog: &str) -> Option<&'static [&'static str]> {
    Some(match prog {
        "caffeinate" => &["-t", "-w"],
        "env" => &["--chdir", "--unset", "-C", "-P", "-u"],
        "gtime" | "time" => &["--format", "--output", "-f", "-o"],
        "gtimeout" | "timeout" => &["--kill-after", "--signal", "-k", "-s"],
        "nice" => &["--adjustment", "-n"],
        "nohup" | "setsid" => &[],
        "stdbuf" => &["--error", "--input", "--output", "-e", "-i", "-o"],
        _ => return None,
    })
}

/// The command `argv` runs in the end: without the launchers before it, their options, a time limit
/// and `NAME=VALUE` words. All of `argv` where that leaves nothing, or where `env -S` holds the
/// command in one word.
pub(crate) fn launched(argv: &[String]) -> &[String] {
    let mut cmd = argv;
    while let Some((first, mut rest)) = cmd.split_first() {
        let prog = first.rsplit('/').next().unwrap_or(first);
        let Some(values) = launcher(prog) else { return cmd };
        while let Some((a, after)) = rest.split_first().filter(|(a, _)| a.len() > 1 && a.starts_with('-')) {
            if prog == "env" && (a.starts_with("-S") || a.starts_with("--split-string")) {
                return argv;
            }
            rest = if values.contains(&a.as_str()) { after.get(1..).unwrap_or(&[]) } else { after };
            if a == "--" {
                break;
            }
        }
        let own = match prog {
            "env" => rest.iter().take_while(|a| a.contains('=')).count(),
            "gtimeout" | "timeout" => 1,
            _ => 0,
        };
        cmd = rest.get(own..).unwrap_or(&[]);
    }
    argv
}

/// FNV-1a, 64 bits: a short name for a long text, the same in every version of the daemon.
pub(crate) fn hash(text: &str) -> String {
    let h = text.bytes().fold(0xcbf2_9ce4_8422_2325u64, |h, b| (h ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3));
    format!("#{h:016x}")
}

/// Of a command run by a shell or an interpreter, the start of its key and how many words of `argv`
/// that covers: the program, its options, and the script's file name or its code's hash. `None` for
/// any other program.
pub(crate) fn named(prog: &str, argv: &[String]) -> Option<(Vec<String>, usize)> {
    let lang = Lang::of(prog)?;
    let mut out = vec![prog.to_owned()];
    let mut code = false;
    let mut i = 1;
    while let Some(a) = argv.get(i) {
        i += 1;
        if a == "--" {
            continue;
        }
        if !lang.option(a) {
            if code {
                out.push(hash(a));
                // What follows are the code's own arguments.
                return Some((out, argv.len()));
            }
            out.push(a.rsplit('/').next().unwrap_or(a).to_owned());
            break;
        }
        if !a.contains('/') {
            out.push(a.clone());
        }
        code |= lang.code(a);
        if lang.value(a) {
            i += 1;
        }
    }
    Some((out, i))
}

/// The wider key a command of a shell or an interpreter belongs to: the program and its options. A
/// line of a daemon before waaagh#871 starts with the same words. `None` for any other program.
pub(crate) fn wide(argv: &[String]) -> Option<Vec<String>> {
    let lang = Lang::of(argv.first()?)?;
    let options = argv.iter().skip(1).take_while(|a| lang.option(a)).count();
    argv.get(..=options).map(<[String]>::to_vec)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::adapter::key_argv;

    fn key(argv: &[&str]) -> String {
        key_argv(&argv.iter().map(|a| (*a).to_owned()).collect::<Vec<_>>()).join(" ")
    }

    #[test]
    fn the_hash_is_fnv_1a() {
        assert_eq!(hash(""), "#cbf29ce484222325");
        assert_eq!(hash("foobar"), "#85944171f73967e8");
    }

    #[test]
    fn code_is_named_by_its_hash_and_a_script_by_its_file() {
        let (one, two) = (hash("cargo test"), hash("ls /tmp"));
        assert_ne!(one, two);
        for (argv, want) in [
            (&["bash", "-c", "cargo test"][..], format!("bash -c {one}")),
            (&["/bin/bash", "-c", "ls /tmp"], format!("bash -c {two}")),
            (&["bash", "-lc", "cargo test", "name", "x"], format!("bash -lc {one}")),
            (&["bash", "-e", "-o", "pipefail", "-c", "cargo test"], format!("bash -e -o -c {one}")),
            (&["sh", "-c", "-e", "--", "cargo test"], format!("sh -c -e {one}")),
            (&["python3", "-c", "cargo test"], format!("python3 -c {one}")),
            (&["python3.11", "-W", "ignore", "/x/run.py", "-v", "all"], "python3.11 -W run.py -v".into()),
            (&["python3", "-m", "pytest", "/x/tests"], "python3 -m pytest".into()),
            (&["perl", "-ne", "cargo test"], format!("perl -ne {one}")),
            (&["node", "--eval", "cargo test"], format!("node --eval {one}")),
            (&["bash", "/w/a/scripts/all.sh", "/w/a", "quick", "more"], "bash all.sh quick".into()),
            (&["bash", "all.sh", "--fast"], "bash all.sh --fast".into()),
            (&["python3", "up.py", "--token", "t0ken"], "python3 up.py --token".into()),
            (&["bash"], "bash".into()),
            (&["bash", "-c"], "bash -c".into()),
            (&["python3", "-"], "python3 -".into()),
            (&["pythonic", "x"], "pythonic x".into()),
        ] {
            assert_eq!(key(argv), want, "{argv:?}");
        }
    }

    #[test]
    fn a_launched_command_is_keyed_as_if_it_ran_alone() {
        for (argv, alone) in [
            (&["timeout", "600", "bash", "-c", "cargo test"][..], &["bash", "-c", "cargo test"][..]),
            (&["/usr/bin/timeout", "-k", "5", "--signal=KILL", "60", "/w/a/all.sh", "quick"], &["all.sh", "quick"]),
            (&["gtimeout", "--foreground", "--signal", "INT", "2m", "cargo", "test", "-p", "x"], &["cargo", "test", "-p", "x"]),
            (&["env", "-i", "-u", "HOME", "TOKEN=t0ken", "A=b/c", "python3", "/x/run.py"], &["python3", "run.py"]),
            (&["env", "--", "A=1", "just", "test"], &["just", "test"]),
            (&["nice", "-n", "10", "make", "all"], &["make", "all"]),
            (&["nice", "-10", "make", "all"], &["make", "all"]),
            (&["nohup", "nice", "timeout", "9", "env", "A=1", "just", "test"], &["just", "test"]),
            (&["time", "-o", "/tmp/t", "-p", "just", "test"], &["just", "test"]),
            (&["stdbuf", "-oL", "-e", "0", "just", "test"], &["just", "test"]),
            (&["caffeinate", "-is", "-t", "60", "just", "test"], &["just", "test"]),
            (&["setsid", "-w", "just", "test"], &["just", "test"]),
        ] {
            assert_eq!(key(argv), key(alone), "{argv:?}");
        }
        assert_ne!(key(&["timeout", "600", "just", "a"]), key(&["timeout", "600", "just", "b"]));
    }

    #[test]
    fn a_launcher_without_a_command_to_read_keeps_its_own_key() {
        for (argv, want) in [
            (&["env"][..], "env"),
            (&["timeout", "5"], "timeout 5"),
            (&["timeout", "-k"], "timeout -k"),
            (&["nice", "-n"], "nice -n"),
            (&["env", "-S", "just test"], "env -S just test"),
        ] {
            assert_eq!(key(argv), want, "{argv:?}");
        }
    }

    #[test]
    fn the_wide_key_is_the_program_and_its_options() {
        let w = |s: &str| wide(&s.split(' ').map(str::to_owned).collect::<Vec<_>>()).map(|v| v.join(" "));
        for (key, want) in [
            ("bash -c #0123456789abcdef", Some("bash -c")),
            ("bash -c", Some("bash -c")),
            ("bash all.sh quick", Some("bash")),
            ("bash", Some("bash")),
            ("python3 -m pytest", Some("python3 -m")),
            ("cargo test", None),
        ] {
            assert_eq!(w(key).as_deref(), want, "{key}");
        }
    }
}
