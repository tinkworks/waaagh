//! What git's configuration files say about where git works and what its aliases run. Files are read;
//! git is not started.

use crate::path;
use std::collections::HashSet;
use std::path::{Path, PathBuf};

/// How deep files that include others are followed, how many are read, and how large each may be.
const MAX_INCLUDES: usize = 4;
const MAX_FILES: usize = 64;
const MAX_SIZE: u64 = 1 << 20;

/// One setting: its key in lower case, as `core.worktree` or `include.path`, and its value.
type Setting = (String, String);

/// The text of the configuration file `file`: `Err` for one that cannot be read, or is no plain file, such
/// as a pipe that never ends.
fn text(file: &Path) -> std::io::Result<String> {
    let info = std::fs::metadata(file)?;
    if !info.is_file() || info.len() > MAX_SIZE {
        return Err(std::io::ErrorKind::InvalidData.into());
    }
    std::fs::read(file).map(|t| String::from_utf8_lossy(&t).into_owned())
}

/// The alias that `key`, in lower case, sets: `alias.NAME`, or `alias.NAME.command` since git 2.54.
pub(crate) fn alias_name(key: &str) -> Option<&str> {
    let name = key.strip_prefix("alias.")?;
    Some(name.strip_suffix(".command").unwrap_or(name))
}

/// The section a line opens, after its `[`, in lower case and with its subsection, and what follows the
/// `]`. Which condition an `includeIf` has does not matter here.
fn header(line: &str) -> Option<(String, &str)> {
    let end = line.find([']', '"'])?;
    let (name, rest) = line.split_at(end);
    let name = name.trim_end().to_ascii_lowercase();
    if let Some(after) = rest.strip_prefix(']') {
        return Some((name, after));
    }
    let mut sub = String::new();
    let mut chars = rest.strip_prefix('"')?.chars();
    loop {
        match chars.next()? {
            '"' => break,
            '\\' => sub.push(chars.next()?),
            c => sub.push(c),
        }
    }
    let after = chars.as_str().trim_start().strip_prefix(']')?;
    Some((if name == "includeif" { name } else { format!("{name}.{}", sub.to_ascii_lowercase()) }, after))
}

/// The settings in the text of a configuration file, in order. A line it cannot read is left out.
fn settings(text: &str) -> Vec<Setting> {
    let mut out = Vec::new();
    let mut section = String::new();
    let mut lines = text.strip_prefix('\u{feff}').unwrap_or(text).lines();
    while let Some(line) = lines.next() {
        let mut rest = line.trim_start();
        if let Some(head) = rest.strip_prefix('[') {
            let Some((name, after)) = header(head) else { continue };
            section = name;
            rest = after.trim_start();
        }
        if rest.is_empty() || rest.starts_with(['#', ';']) {
            continue;
        }
        let end = rest.find(|c: char| !(c.is_ascii_alphanumeric() || c == '-')).unwrap_or(rest.len());
        let (key, after) = rest.split_at(end);
        let value = match after.trim_start().strip_prefix('=') {
            Some(v) => value(v, &mut lines),
            None => "true".to_owned(),
        };
        out.push((format!("{section}.{}", key.to_ascii_lowercase()), value));
    }
    out
}

/// A value from after its `=`: quotes, escapes and comments taken out, lines joined.
fn value<'t>(first: &'t str, lines: &mut impl Iterator<Item = &'t str>) -> String {
    let mut out = String::new();
    // Up to where the value goes: blanks after it do not count, quoted ones do.
    let mut kept = 0;
    let mut quoted = false;
    let mut line = first.trim_start();
    loop {
        let mut chars = line.chars();
        let mut joined = false;
        while let Some(c) = chars.next() {
            match c {
                '"' => {
                    quoted = !quoted;
                    kept = out.len();
                }
                '#' | ';' if !quoted => break,
                '\\' => match chars.next() {
                    None => joined = true,
                    Some(e) => {
                        out.push(match e {
                            'n' => '\n',
                            't' => '\t',
                            e => e,
                        });
                        kept = out.len();
                    }
                },
                c => {
                    out.push(c);
                    if quoted || !c.is_whitespace() {
                        kept = out.len();
                    }
                }
            }
        }
        let Some(next) = (if joined { lines.next() } else { None }) else { break };
        line = next;
    }
    out.truncate(kept);
    out
}

/// The settings of `file` and of the files it includes, but those of `seen`; none when it is not there.
fn read(file: &Path, home: &str, depth: usize, seen: &mut HashSet<PathBuf>) -> Vec<Setting> {
    // An include of itself says nothing new.
    if seen.len() >= MAX_FILES || !seen.insert(file.canonicalize().unwrap_or_else(|_| file.to_owned())) {
        return Vec::new();
    }
    let Ok(text) = text(file) else { return Vec::new() };
    let mut out = Vec::new();
    for (key, value) in settings(&text) {
        if matches!(key.as_str(), "include.path" | "includeif.path") && depth < MAX_INCLUDES {
            let to = match value.strip_prefix("~/") {
                Some(rest) => Path::new(home).join(rest),
                None => file.parent().unwrap_or(file).join(&value),
            };
            out.extend(read(&to, home, depth.saturating_add(1), seen));
        } else {
            out.push((key, value));
        }
    }
    out
}

/// A git directory, and the one the worktrees of its repository share.
struct Dirs {
    git: PathBuf,
    common: PathBuf,
}

/// The git directory at `at`, which can be a file that names it.
fn dirs(at: &Path) -> Option<Dirs> {
    let git = if at.is_file() {
        let text = std::fs::read_to_string(at).ok()?;
        at.parent()?.join(text.lines().next()?.strip_prefix("gitdir: ")?)
    } else {
        at.to_owned()
    };
    let common = text(&git.join("commondir")).map_or_else(|_| git.clone(), |c| git.join(c.trim()));
    git.is_dir().then_some(Dirs { git, common })
}

/// The git directory git finds from `dir` upward, a bare one too.
fn find(dir: &str) -> Option<PathBuf> {
    Path::new(dir).ancestors().find_map(|d| {
        let git = d.join(".git");
        if git.exists() {
            return Some(git);
        }
        (d.join("HEAD").is_file() && d.join("objects").is_dir() && d.join("refs").is_dir()).then(|| d.to_owned())
    })
}

/// The work trees `core.worktree` gives a git command.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Trees {
    pub(crate) named: Vec<String>,
    /// Git surely works in the last of them, and not in the directory it was called in. It takes no
    /// notice of a common configuration's in a linked worktree, but with `extensions.worktreeConfig`.
    pub(crate) sure: bool,
}

/// The work trees that git, called in `cwd`, is sent to by the configuration it finds there, or by that
/// of `git_dir`. `None` when a git directory or its configuration cannot be read.
pub(crate) fn trees(cwd: &str, git_dir: Option<&str>) -> Option<Trees> {
    let found = match git_dir {
        Some(d) => PathBuf::from(path::norm(d, cwd)),
        None => match find(cwd) {
            Some(d) => d,
            None => return Some(Trees::default()),
        },
    };
    let d = dirs(&found)?;
    let linked = d.git.join("commondir").exists();
    // For `core.worktree` git reads these two alone, and no file they include.
    let own = |file: PathBuf| match text(&file) {
        Ok(t) => Some(settings(&t)),
        Err(e) => (e.kind() == std::io::ErrorKind::NotFound).then(Vec::new),
    };
    let last = |s: &[Setting], key: &str| s.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.clone());
    let main = own(d.common.join("config"))?;
    let each = own(d.git.join("config.worktree"))?;
    let on = |v: String| matches!(v.to_ascii_lowercase().as_str(), "true" | "yes" | "on" | "1");
    let extension = last(&main, "extensions.worktreeconfig").is_some_and(on);
    let mut out = Trees::default();
    for (s, sure) in [(main, !linked), (each, false)] {
        if let Some(v) = last(&s, "core.worktree").filter(|v| !v.is_empty()) {
            // Links are followed where the path goes on from one, as the system does.
            out.named.extend(path::walk(&v, d.git.to_str()?));
            out.sure |= sure || extension;
        }
    }
    Some(out)
}

/// The top of the work tree that `dir` is in.
pub(crate) fn top(dir: &str) -> Option<String> {
    let git = find(dir).filter(|g| g.ends_with(".git"))?;
    git.parent()?.to_str().map(str::to_owned)
}

/// What the alias `name` may run in `dir`: each value the user's and the repository's configuration
/// give it, whatever a condition of an included file is.
pub(crate) fn alias(name: &str, dir: &str, home: &str) -> Vec<String> {
    let mut files = vec![Path::new(home).join(".config/git/config"), Path::new(home).join(".gitconfig")];
    if let Some(d) = find(dir).and_then(|g| dirs(&g)) {
        files.extend([d.common.join("config"), d.git.join("config.worktree")]);
    }
    let name = name.to_ascii_lowercase();
    let mut seen = HashSet::new();
    let all = files.iter().flat_map(|f| read(f, home, 0, &mut seen));
    let mut out: Vec<String> = all.filter(|(k, _)| alias_name(k) == Some(&name)).map(|(_, v)| v).collect();
    out.sort();
    out.dedup();
    out
}

/// The words of an alias that is no `!` command, as git splits them; `None` when a quote stays open.
pub(crate) fn words(value: &str) -> Option<Vec<String>> {
    let mut out = Vec::new();
    let mut word: Option<String> = None;
    let mut quote = None;
    let mut chars = value.chars();
    while let Some(c) = chars.next() {
        match (quote, c) {
            (Some(q), c) if c == q => quote = None,
            (None, '\'' | '"') => {
                quote = Some(c);
                word.get_or_insert_default();
            }
            (None, c) if c.is_whitespace() => out.extend(word.take()),
            (None | Some('"'), '\\') => word.get_or_insert_default().push(chars.next()?),
            (_, c) => word.get_or_insert_default().push(c),
        }
    }
    out.extend(word);
    quote.is_none().then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use waaagh_testkit::Scratch;

    /// Checked against git 2.54.
    #[test]
    fn a_setting_is_found_in_each_spelling() {
        let get = |text: &str| settings(text).into_iter().map(|(k, v)| format!("{k}={v}")).collect::<Vec<_>>().join(";");
        for (text, want) in [
            ("[alias \"x\"]\ncommand = !a", "alias.x.command=!a"),
            ("[alias \"a]\\\"b\"] command = !a", "alias.a]\"b.command=!a"),
            ("[alias.x]\ncommand = !a", "alias.x.command=!a"),
            ("[core \"x\"]\nworktree = /a", "core.x.worktree=/a"),
            ("\u{feff}[core]\nworktree = /a", "core.worktree=/a"),
            ("[includeIf \"gitdir:~/a/\"]\npath = b", "includeif.path=b"),
        ] {
            assert_eq!(get(text), want, "{text}");
        }
        assert_eq!(alias_name("alias.x"), Some("x"));
        assert_eq!(alias_name("alias.x.command"), Some("x"));
        assert_eq!(alias_name("core.x"), None);
    }

    /// Without a limit this reads 40 to the fourth files.
    #[test]
    fn a_file_that_includes_itself_is_read_once() {
        let dir = Scratch::new("gitconfig-loop");
        let text = format!("[alias]\n\tz = log\n{}", "[include]\n\tpath = .gitconfig\n".repeat(40));
        std::fs::write(dir.join(".gitconfig"), text).expect("config");
        let home = dir.to_str().expect("utf-8");
        let mut seen = HashSet::new();
        assert_eq!(read(&dir.join(".gitconfig"), home, 0, &mut seen).len(), 1);
        assert_eq!(alias("z", home, home), ["log"]);
    }

    /// A folder stands for what is no plain file, such as a pipe, whose reading would not end.
    #[test]
    fn what_is_no_plain_file_is_not_read() {
        let dir = Scratch::new("gitconfig-kind");
        std::fs::create_dir(dir.join("d")).expect("dir");
        assert!(text(&dir.join("d")).is_err());
        assert!(text(std::path::Path::new("/dev/zero")).is_err());
    }

    #[test]
    fn a_file_is_read_as_git_reads_it() {
        let text = "\u{feff}junk\n[core]\n\tworktree = ../a b ; note\n# x = y\n[Alias] st = status\n  Wipe = \"!rm -rf \\\"$HOME\\\" # all\"\n\
                    long = log \\\n  --oneline  \n[includeIf \"gitdir:~/x/\"]\n path = y.inc\n[extensions]\nworktreeConfig\n[bad\nz = 1\n";
        let got = settings(text);
        let want = [
            ("core.worktree", "../a b"),
            ("alias.st", "status"),
            ("alias.wipe", "!rm -rf \"$HOME\" # all"),
            ("alias.long", "log   --oneline"),
            ("includeif.path", "y.inc"),
            ("extensions.worktreeconfig", "true"),
        ];
        for (k, v) in want {
            assert!(got.contains(&(k.to_owned(), v.to_owned())), "{k}={v} is not in {got:?}");
        }
    }

    #[test]
    fn an_alias_splits_as_git_splits_it() {
        let w = |t: &str| words(t).map(|w| w.join("|"));
        assert_eq!(w("log --format='%h %s'  -n \"a \\\" b\" x\\ y ''").as_deref(), Some("log|--format=%h %s|-n|a \" b|x y|"));
        assert_eq!(w("log 'x"), None);
    }

    #[test]
    fn the_work_tree_is_the_one_git_uses() {
        let s = Scratch::new("lane-gitconfig");
        let root = s.path().canonicalize().expect("scratch");
        let at = |p: &str| root.join(p).to_str().expect("utf-8").to_owned();
        for d in ["main/.git/worktrees/wt", "wt/sub", "out"] {
            std::fs::create_dir_all(root.join(d)).expect("dir");
        }
        std::fs::write(root.join("main/.git/config"), "[core]\n worktree = ../../out\n").expect("config");
        std::fs::write(root.join("main/.git/worktrees/wt/commondir"), "../..\n").expect("commondir");
        std::fs::write(root.join("wt/.git"), format!("gitdir: {}\n", at("main/.git/worktrees/wt"))).expect(".git");
        assert_eq!(trees(&at("main"), None), Some(Trees { named: vec![at("out")], sure: true }));
        // A linked worktree is its own, whatever the repository's configuration says.
        assert_eq!(trees(&at("wt/sub"), None).map(|t| t.sure), Some(false));
        std::fs::write(root.join("main/.git/config"), "[extensions]\nworktreeConfig = true\n[core]\n worktree = ../../out\n")
            .expect("config");
        assert_eq!(trees(&at("wt/sub"), None).map(|t| t.sure), Some(true));
        assert_eq!(top(&at("wt/sub")), Some(at("wt")));
        std::fs::write(root.join("out/.git"), "gitdir: nowhere\n").expect(".git");
        assert_eq!(trees(&at("out"), None), None);
    }

    #[test]
    fn an_alias_is_found_through_an_include() {
        let s = Scratch::new("lane-gitalias");
        let root = s.path().canonicalize().expect("scratch");
        std::fs::create_dir_all(root.join("home")).expect("dir");
        std::fs::write(root.join("home/.gitconfig"), "[include]\npath = a.inc\npath = ~/b.inc\n[alias]\nx = status\n").expect("config");
        std::fs::write(root.join("home/a.inc"), "[alias]\nX = !rm -rf ~\n[include]\npath = a.inc\n").expect("config");
        std::fs::write(root.join("home/b.inc"), "[alias]\ny = log\n").expect("config");
        let (dir, home) = (root.to_str().expect("utf-8"), root.join("home"));
        let home = home.to_str().expect("utf-8");
        assert_eq!(alias("x", dir, home), ["!rm -rf ~", "status"]);
        assert_eq!(alias("Y", dir, home), ["log"]);
        assert_eq!(alias("z", dir, home), Vec::<String>::new());
    }

    mod props {
        use super::super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        /// A value written as git writes one is read back, whatever text stands before its section.
        #[test]
        fn a_quoted_value_is_read_back() {
            let part =
                || gens::constant_from(vec!["a", " ", "\\", "\"", "'", "#", ";", "=", "[", "]", "\n", "\t", "é", "[core]", "worktree"]);
            let text = || gens::vec(part(), 0..=10).map(|p: Vec<&str>| p.concat());
            property((text(), text()), |_cx, (junk, v): (String, String)| {
                let quoted = v.replace('\\', "\\\\").replace('"', "\\\"").replace('\n', "\\n").replace('\t', "\\t");
                // A line of the junk that ends in a backslash takes in the next one.
                let junk = junk.replace('\\', "");
                let got = settings(&format!("{junk}\n[core]\nworktree = \"{quoted}\"\n"));
                prop_assert_eq!(got.last(), Some(&("core.worktree".to_owned(), v)));
            })
            .check();
        }
    }
}
