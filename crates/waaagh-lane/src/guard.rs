//! The sandbox profile (macOS Seatbelt) a command runs under when the reader could not follow it.
//!
//! It lets everything through but what the lane rules would refuse if they could see it:
//! - a deletion tool (`rm`, `mv`, `find`, a shell) removes nothing outside the worktree, the temp
//!   dirs and the state root. Other programs may still replace their own files;
//! - nothing renames or removes a protected root, a folder on the way to one, or the worktree;
//! - a shell and its writing tools write no configuration, secret, protected root or other checkout
//!   of this repository;
//! - none of them changes the hook's own records;
//! - `pkill` and `killall` reach only what the command itself started.
//!
//! The kernel applies it to the file really reached, whatever the command called it, and to every
//! program the command starts.

use crate::judge::{CLAUDE_OWN, PLAIN_BELOW_HOME, Places};
use crate::path;
use std::collections::BTreeSet;
use std::path::Path;

/// Programs that delete what their operands name. Shells have a built-in `rm` (zsh).
pub const DELETERS: &[&str] = &["rm", "mv", "rmdir", "unlink", "find", "shred", "rsync", "trash", "sh", "bash", "zsh", "dash", "ksh"];
/// Programs that write what their operands or redirects name.
pub const WRITERS: &[&str] =
    &["cp", "mv", "tee", "sed", "dd", "ln", "touch", "install", "truncate", "rsync", "ditto", "perl", "sh", "bash", "zsh", "dash", "ksh"];
const SYSTEM_DIRS: &[&str] = &["/bin", "/usr/bin", "/sbin", "/usr/sbin"];

/// Every program file `names` can be: in the system's folders, and in `search` (the folders of
/// `$PATH`) under the name or with GNU's `g` before it, links resolved.
pub fn programs(names: &[&str], search: &[String]) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    for dir in SYSTEM_DIRS.iter().copied().chain(search.iter().map(String::as_str)) {
        for n in names {
            for file in [format!("{dir}/{n}"), format!("{dir}/g{n}")] {
                if let Some(p) = Path::new(&file).canonicalize().ok().filter(|p| p.is_file()).and_then(|p| p.to_str().map(str::to_owned)) {
                    out.insert(p);
                }
            }
        }
    }
    out
}

fn string(s: &str) -> String {
    format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""))
}
fn list(of: &str, paths: impl IntoIterator<Item = String>) -> String {
    paths.into_iter().map(|p| format!(" ({of} {})", string(&p))).collect()
}

/// The profile for `places`, or why there is none.
pub fn profile(places: &Places, search: &[String]) -> Result<String, String> {
    let home = path::real(&places.home).filter(|h| h.matches('/').count() > 1).ok_or("the home directory is not known")?;
    if home.contains(['"', '\\', '\n']) {
        return Err(format!("the home directory's name cannot be written in a profile: {home}"));
    }
    let deletable = places.deletable();
    let real = |of: &[String]| of.iter().filter_map(|p| path::real(p)).chain(of.iter().cloned()).collect::<BTreeSet<_>>();
    let trees = real(&places.trees);

    // Renaming or removing one of these takes a protected folder with it.
    let mut fixed: BTreeSet<String> = real(&places.exacts);
    for root in trees.iter().chain(places.lane.iter().filter_map(|l| path::real(l)).collect::<Vec<_>>().iter()) {
        fixed.extend(Path::new(root).ancestors().filter_map(|a| a.to_str().map(str::to_owned)));
    }

    let mut out = String::from("(version 1)\n(allow default)\n");
    // Set-uid programs that only look: a sandboxed process may not start them otherwise.
    out += "(allow process-exec (with no-sandbox) (literal \"/bin/ps\") (literal \"/usr/bin/top\"))\n";

    let tools = |names: &[&str]| programs(names, search).iter().map(|p| format!(" {}", string(p))).collect::<String>();
    out += &format!(
        "(deny file-write-unlink (require-all (process-path{}) (require-not (require-any (literal \"/dev/null\"){}))))\n",
        tools(DELETERS),
        list("subpath", deletable.iter().cloned())
    );
    out += &format!("(deny file-write-unlink{})\n", list("literal", fixed));

    // What the owner's session is asked about before it writes (`judge::places`).
    let hidden = regex(&home);
    let library = format!("{home}/Library");
    let kept = list("subpath", trees.iter().filter(|t| **t != library).cloned());
    let own = list(
        "subpath",
        CLAUDE_OWN.iter().filter(|d| !matches!(**d, "skills" | "commands" | "agents")).map(|d| format!("{home}/.claude/{d}")),
    );
    let plain = list("subpath", PLAIN_BELOW_HOME.iter().map(|p| format!("{home}/{p}")).chain(deletable.iter().cloned()));
    out += &format!(
        "(deny file-write* (require-all (process-path{}) (require-any{kept}{own}{} (regex #\"^{hidden}/\\.[^/]*$\") (require-all (regex #\"^{hidden}/\\.\") (require-not (regex #\"^{hidden}/\\.claude/[^/]+/\"))) (regex #\"/\\.git/(hooks/|config)\")) (require-not (require-any{plain} (regex #\"^{hidden}/\\.claude/projects/[^/]+/memory/\")))))\n",
        tools(WRITERS),
        list("subpath", [library]) + &list("subpath", main_checkout(places)),
    );

    // The questions, the owner's answers and the model.
    if let Some(records) = places.records.as_deref().and_then(path::real) {
        out += &format!(
            "(deny file-write* (require-all (process-path{}{}){}))\n",
            tools(DELETERS),
            tools(WRITERS),
            list("subpath", [records])
        );
    }

    let kill = tools(&["pkill", "killall"]);
    out += &format!("(deny signal (process-path{kill}))\n(allow signal (require-all (process-path{kill}) (target same-sandbox)))\n");
    Ok(out)
}

/// The main checkout, when the session is in a linked worktree of it.
fn main_checkout(places: &Places) -> Option<String> {
    let common = places.common_dir.as_ref().filter(|_| places.lane.is_some())?.canonicalize().ok()?;
    (common.file_name()? == ".git").then(|| common.parent()?.to_str().map(str::to_owned)).flatten()
}

/// `s` as a regular expression that matches it alone.
fn regex(s: &str) -> String {
    s.chars().flat_map(|c| if c.is_alphanumeric() || c == '/' || c == '_' { vec![c] } else { vec!['\\', c] }).collect()
}

/// `text` as one single-quoted shell word.
pub fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_quoted_word_is_read_back_whole() {
        for t in ["a b", "it's", "'", "$X `y` \"z\"\n;", ""] {
            let s = crate::shell::read(&format!("x {}", quote(t)));
            let word: String = s.cmds[0].words.get(1).and_then(crate::shell::Word::literal).unwrap_or_default();
            assert_eq!(word, t);
        }
    }
}
