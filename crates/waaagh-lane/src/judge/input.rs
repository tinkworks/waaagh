//! What a command does with a word it was given from a list: the input of `xargs`.

use super::{Val, tools};

/// The options of a command that name an output, those with another value, and the long ones that name
/// an output.
fn output_options(name: &str) -> Option<(&'static str, &'static str, &'static [&'static str])> {
    Some(match name {
        "curl" => ("oDc", "AbCdeEFHKmPQrtTuUwxXyYz", &["--output", "--output-dir", "--dump-header", "--cookie-jar"]),
        "wget" => ("OPoa", "eUTtQlARDIXwBi", &["--output-document", "--directory-prefix", "--output-file", "--append-output"]),
        "sort" => ("o", "ktST", &["--output"]),
        "unzip" => ("d", "xP", &[]),
        _ => return None,
    })
}

/// The value of a short option in the cluster `t` that is one of `letters`: glued on, or the next word.
enum Value<'t> {
    Glued(&'t str),
    Next,
}

fn cluster<'t>(t: &'t str, letters: &str) -> Option<(char, Value<'t>)> {
    let (at, c) = t.char_indices().skip(1).find(|(_, c)| letters.contains(*c))?;
    let rest = t.get(at.saturating_add(c.len_utf8())..).unwrap_or_default();
    Some((c, if rest.is_empty() { Value::Next } else { Value::Glued(rest) }))
}

fn text(v: &Val) -> &str {
    v.text.as_deref().unwrap_or(&v.show)
}

/// `NAME ARGS` writes to the path the input gives: an output that starts with it. One that starts with
/// a folder written out stays there. `replace` is what stands for the input; without one it is the
/// last word.
pub(super) fn names_output(name: &str, args: &[Val], replace: Option<&str>) -> bool {
    let leads = |t: &str| replace.is_some_and(|r| t.starts_with(r));
    let given = |v: Option<&Val>| v.map_or(replace.is_none(), |v| leads(text(v)));
    if let Some((outputs, others, long)) = output_options(name) {
        let letters = format!("{outputs}{others}");
        let mut i = 0;
        while let Some(v) = args.get(i) {
            let t = text(v);
            i = i.saturating_add(1);
            if t == "--" {
                return false;
            }
            if t.starts_with("--") {
                let (option, value) = t.split_once('=').map_or((t, None), |(o, v)| (o, Some(v)));
                if long.contains(&option) {
                    if value.map_or_else(|| given(args.get(i)), leads) {
                        return true;
                    }
                    i = i.saturating_add(usize::from(value.is_none()));
                }
            } else if t.starts_with('-') {
                match cluster(t, &letters) {
                    Some((c, Value::Glued(value))) if outputs.contains(c) && leads(value) => return true,
                    Some((c, Value::Next)) => {
                        if outputs.contains(c) && given(args.get(i)) {
                            return true;
                        }
                        i = i.saturating_add(1);
                    }
                    _ => {}
                }
            }
        }
        return false;
    }
    let ops = tools::operands(args, &["-S", "-t", "--suffix", "--target-directory"]);
    if let Some(d) = tools::target_dir(args) {
        return leads(text(&d));
    }
    if args.last().is_some_and(|v| text(v) == "-t" || v.is("--target-directory")) {
        return replace.is_none();
    }
    // `ln -s {}` makes a link here, by the name of what it leads to.
    replace.is_none() || ops.len() > 1 && ops.last().is_some_and(|v| leads(text(v)))
}

/// `tar ARGS` works in a folder the input names.
pub(super) fn names_tar_dir(args: &[Val], replace: Option<&str>) -> bool {
    let holds = |t: &str| replace.is_some_and(|r| t.contains(r));
    let given = |v: Option<&Val>| v.map_or(replace.is_none(), |v| holds(text(v)));
    let mut args = args;
    // `tar xfC a.tar DIR`: the values follow in the order of the letters.
    if let [first, rest @ ..] = args
        && let Some(before) = text(first).split_once('C').map(|(b, _)| b).filter(|b| b.chars().all(|c| c.is_ascii_alphabetic()))
    {
        let values = before.chars().filter(|c| "bfFgHIKLNTVX".contains(*c)).count();
        if given(rest.get(values)) {
            return true;
        }
        args = rest;
    }
    args.iter().enumerate().any(|(i, v)| {
        let t = text(v);
        let next = || given(args.get(i.saturating_add(1)));
        if let Some(long) = t.strip_prefix("--directory") {
            return long.strip_prefix('=').map_or_else(|| long.is_empty() && next(), holds);
        }
        if let Some(top) = t.strip_prefix("--one-top-level=") {
            return holds(top);
        }
        let short = t.starts_with('-') && !t.starts_with("--");
        short && (t.ends_with('C') && next() || t.strip_prefix("-C").is_some_and(|d| !d.is_empty() && holds(d)))
    })
}

/// The code an interpreter is given as a word.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Code<'v> {
    /// None: a script file, a module, or its stdin.
    Absent,
    /// The option is there and its code is not: what is added at the end.
    Missing,
    Is(&'v str),
}

/// The code in `args` of the interpreter `name`.
pub(super) fn code<'v>(name: &str, args: &'v [Val]) -> Code<'v> {
    let (letters, valued) = tools::code_flags(name);
    let mut i = 0;
    while let Some(v) = args.get(i) {
        let t = text(v);
        i = i.saturating_add(1);
        let next = || args.get(i).map_or(Code::Missing, |v| Code::Is(text(v)));
        if !t.starts_with('-') || t == "-" || t == "--" {
            break;
        }
        if valued.contains(&t) {
            i = i.saturating_add(1);
        } else if name == "node" {
            // `-e`, `-pe`, `--eval=CODE`.
            match t {
                "-e" | "-p" | "-pe" | "--eval" | "--print" => return next(),
                t => {
                    if let Some(c) = ["--eval=", "--print="].iter().find_map(|o| t.strip_prefix(o)) {
                        return Code::Is(c);
                    }
                }
            }
        } else if !t.starts_with("--") && !valued.iter().any(|o| t.starts_with(o)) {
            let all: String = letters.iter().collect();
            match cluster(t, &all) {
                // A module.
                Some(('m', _)) => break,
                Some((_, Value::Glued(c))) => return Code::Is(c),
                Some((_, Value::Next)) => return next(),
                None => {}
            }
        }
    }
    Code::Absent
}

/// `NAME ARGS`, given to `eval`, prints the settings of an environment and runs nothing else: `ssh-agent
/// -s`, and not `ssh-agent CMD`.
pub(super) fn prints_settings(name: &str, args: &[String]) -> bool {
    /// Options with a value in the next word.
    fn valued(name: &str, t: &str) -> bool {
        match name {
            // A cluster (`-st 3600`) whose last letter is the first that takes one.
            "ssh-agent" => matches!(cluster(t, "atEOP"), Some((_, Value::Next))) && !t.starts_with("--"),
            "gpg-agent" => {
                let named = [
                    "--browser-socket",
                    "--debug",
                    "--debug-level",
                    "--debug-wait",
                    "--display",
                    "--extra-socket",
                    "--faked-system-time",
                    "--homedir",
                    "--lc-ctype",
                    "--lc-messages",
                    "--listen-backlog",
                    "--log-file",
                    "--max-passphrase-days",
                    "--options",
                    "--pinentry-timeout",
                    "--ssh-fingerprint-digest",
                    "--ttyname",
                    "--ttytype",
                    "--xauthority",
                ];
                named.contains(&t)
                    || t.ends_with("-ttl")
                    || t.ends_with("-ttl-ssh")
                    || t.starts_with("--min-passphrase-")
                    || t.ends_with("passphrase-pattern")
            }
            "luarocks" => [
                "--from",
                "--lua-dir",
                "--lua-version",
                "--namespace",
                "--only-from",
                "--only-server",
                "--only-sources",
                "--only-sources-from",
                "--project-tree",
                "--server",
                "--timeout",
                "--to",
                "--tree",
            ]
            .contains(&t),
            "fnm" => {
                ["--arch", "--fnm-dir", "--log-level", "--multishell-path", "--node-dist-mirror", "--version-file-strategy"].contains(&t)
            }
            "opam" => ["--cli", "--color", "--confirm-level", "--root", "--switch"].contains(&t),
            "mise" | "rtx" => ["--cd", "--env", "--jobs", "--profile", "-C", "-E", "-P", "-j"].contains(&t),
            _ => false,
        }
    }
    let mut i = 0;
    let mut sub = "";
    while let Some(t) = args.get(i) {
        i = i.saturating_add(1);
        if !t.starts_with('-') || t.len() < 2 {
            sub = t;
            break;
        }
        if name == "gpg-agent" && t.starts_with("--") && t.contains("-program") {
            return false;
        }
        // Its value may be left out.
        let own = name == "fnm" && t == "--resolve-engines" && args.get(i).is_some_and(|v| v == "true" || v == "false");
        if own || valued(name, t) {
            i = i.saturating_add(1);
        }
    }
    match name {
        "ssh-agent" | "gpg-agent" => sub.is_empty(),
        "brew" => sub == "shellenv",
        "direnv" => matches!(sub, "hook" | "export"),
        "goenv" | "jenv" | "nodenv" | "plenv" | "pyenv" | "rbenv" => matches!(sub, "init" | "virtualenv-init"),
        "fnm" => matches!(sub, "env" | "completions"),
        "mise" | "rtx" => matches!(sub, "activate" | "deactivate" | "env" | "hook-env" | "completion"),
        "zoxide" => sub == "init",
        "starship" => matches!(sub, "init" | "completions"),
        "opam" => sub == "env" || sub == "config" && args.get(i).is_some_and(|t| t == "env"),
        "conda" => sub.starts_with("shell."),
        "luarocks" => sub == "path",
        "dircolors" | "keychain" | "path_helper" => true,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn vals(line: &str) -> Vec<Val> {
        line.split(' ').filter(|w| !w.is_empty()).map(Val::known).collect()
    }

    #[test]
    fn the_code_of_an_interpreter_is_found() {
        let c = |name, line: &str| match code(name, &vals(line)) {
            Code::Is(t) => t.to_owned(),
            other => format!("{other:?}"),
        };
        for (name, line, want) in [
            ("python3", "-c x", "x"),
            ("python3", "-Ic x", "x"),
            ("python3", "-cx", "x"),
            ("python3", "-W c -c x", "x"),
            ("python3", "-c", "Missing"),
            ("python3", "-m c x", "Absent"),
            ("python3", "a.py -c x", "Absent"),
            ("python3", "- -c x", "Absent"),
            ("perl", "-lane x", "x"),
            ("perl", "-Mstrict -E x", "x"),
            ("ruby", "-rjson -e x", "x"),
            ("ruby", "-r e -e x", "x"),
            ("node", "-pe x", "x"),
            ("node", "--eval=x", "x"),
            ("node", "-r e x", "Absent"),
            ("php", "-r x", "x"),
        ] {
            assert_eq!(c(name, line), want, "{name} {line}");
        }
    }

    #[test]
    fn an_output_the_input_names_is_found() {
        for (name, line, replace, want) in [
            ("curl", "-o", None, true),
            ("curl", "-fsSLo {} u", Some("{}"), true),
            ("curl", "-o{} u", Some("{}"), true),
            ("curl", "-o build/{} u", Some("{}"), false),
            ("curl", "-H -o {}", Some("{}"), false),
            ("curl", "{}", Some("{}"), false),
            ("curl", "-- -o {}", Some("{}"), false),
            ("curl", "--output={}", Some("{}"), true),
            ("curl", "--output x {}", Some("{}"), false),
            ("sort", "-u", None, false),
            ("cp", "a", None, true),
            ("cp", "-t build", None, false),
            ("cp", "-t", None, true),
            ("cp", "{} build", Some("{}"), false),
            ("ln", "-s {}", Some("{}"), false),
            ("ln", "-st {} x", Some("{}"), true),
        ] {
            assert_eq!(names_output(name, &vals(line), replace), want, "{name} {line} {replace:?}");
        }
        for (line, replace, want) in [
            ("xfC a.tar", None, true),
            ("xfC {} build", Some("{}"), false),
            ("xCf {} a.tar", Some("{}"), true),
            ("xf {}", Some("{}"), false),
            ("-xf a -C", None, true),
            ("-xf a -C out/{}", Some("{}"), true),
            ("--directory={} -xf a", Some("{}"), true),
            ("-xf", None, false),
            ("xf a.tar --one-top-level={}", Some("{}"), true),
        ] {
            assert_eq!(names_tar_dir(&vals(line), replace), want, "tar {line} {replace:?}");
        }
    }
}
