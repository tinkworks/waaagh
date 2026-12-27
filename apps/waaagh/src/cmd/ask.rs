//! What the owner sees in Claude Code's box: one sentence first, and a long command as one short line.
//!
//! The hook answers `ask` with another input, and Claude Code shows that one. A long command waits in a
//! private file outside every worktree; `take` prints it once, for the calling shell to run, so `cd` and
//! variables work as if the command stood there. Its name is the hash of what it holds: a file changed
//! while the question was open is not run.

use super::lane::{env, folder, private_dir};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

/// A command this short is shown as it is.
const PLAIN: usize = 60;
/// How much of a long command the details show.
const PEEK: usize = 160;
/// Characters of a hash that name a file: 64 bits.
const NAME: usize = 16;
const KEEP: std::time::Duration = std::time::Duration::from_secs(7 * 86_400);

/// The input to show and the text under it, for a question about `input`'s command. None when the
/// command could not be put aside: it is shown whole then.
pub(super) fn shape(input: &Value, id: &str, sentence: &str, home: &str) -> Option<(Value, String)> {
    let command = input.get("command")?.as_str()?;
    let mut out = input.clone();
    let fields = out.as_object_mut()?;
    let (line, details) = if command.chars().count() <= PLAIN && !command.contains(char::is_control) {
        (command.to_owned(), sentence.to_owned())
    } else {
        let name = put(&stash(home), id, command)?;
        let words: Vec<&str> = command.split_whitespace().collect();
        let words = words.join(" ");
        let peek: String = words.chars().take(PEEK).map(|c| if hides(c) { '?' } else { c }).collect();
        let dots = if peek.chars().count() < words.chars().count() { "…" } else { "" };
        (format!("eval \"$({} lane take {name})\"", me()?), format!("The command: {peek}{dots}"))
    };
    fields.insert("command".to_owned(), json!(format!("# {sentence}\n{line}")));
    fields.insert("description".to_owned(), json!(sentence));
    Some((out, details))
}

/// A character that changes how the text around it looks.
fn hides(c: char) -> bool {
    c.is_control() || matches!(c, '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
}

/// How the shell finds this program: by its name when that is the same file.
fn me() -> Option<String> {
    let me = std::env::current_exe().ok()?;
    let real = me.canonicalize().ok()?;
    let found = env("PATH").unwrap_or_default().split(':').map(|d| Path::new(d).join("waaagh")).find(|p| p.is_file());
    if found.and_then(|p| p.canonicalize().ok()).is_some_and(|p| p == real) {
        return Some("waaagh".to_owned());
    }
    me.to_str().map(waaagh_lane::guard::quote)
}

fn stash(home: &str) -> PathBuf {
    Path::new(&folder(home)).join("asked")
}

fn name_of(bytes: &[u8]) -> String {
    let hash = ring::digest::digest(&ring::digest::SHA256, bytes);
    hash.as_ref().iter().map(|b| format!("{b:02x}")).collect::<String>().chars().take(NAME).collect()
}

/// Keeps `command` in `dir` under its hash. The call's id is hashed with it, so that two calls with
/// the same command don't take each other's.
fn put(dir: &Path, id: &str, command: &str) -> Option<String> {
    private_dir(dir).ok()?;
    // Questions nobody answered; a command can hold a secret, so it doesn't stay.
    for e in std::fs::read_dir(dir).ok()?.flatten() {
        if e.metadata().and_then(|m| m.modified()).is_ok_and(|t| t.elapsed().is_ok_and(|a| a > KEEP)) {
            let _ = std::fs::remove_file(e.path());
        }
    }
    let id: String = id.chars().filter(|c| !c.is_control()).collect();
    let text = format!("{id}\n{command}");
    let name = name_of(text.as_bytes());
    waaagh_alerts::dataset::private(&dir.join(&name), text.as_bytes()).ok()?;
    Some(name)
}

/// The command put aside as `name`; `once`: nobody can take it again.
fn get(dir: &Path, name: &str, once: bool) -> Result<String, &'static str> {
    if name.len() != NAME || !name.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err("that is not the name of a command");
    }
    let mut file = dir.join(name);
    if once {
        let mine = dir.join(format!("{name}.{}", std::process::id()));
        std::fs::rename(&file, &mine).map_err(|_| "the approved command is gone: it ran already, or is over a week old")?;
        file = mine;
    }
    let bytes = std::fs::read(&file);
    if once {
        let _ = std::fs::remove_file(&file);
    }
    let bytes = bytes.map_err(|_| "there is no such command")?;
    if name_of(&bytes) != name {
        return Err("the command was changed after the question");
    }
    let text = String::from_utf8(bytes).map_err(|_| "the command is not text")?;
    text.split_once('\n').map(|(_, c)| c.to_owned()).ok_or("the command is empty")
}

/// Prints the approved command for `eval`. What `eval` runs instead of a missing one fails and says so.
pub(super) fn take(home: &str, name: &str) -> String {
    get(&stash(home), name, true).unwrap_or_else(|why| format!("echo 'waaagh: {why}; nothing was run' >&2; false"))
}

/// The whole command, to read before answering.
pub(super) fn show(home: &str, name: &str) -> anyhow::Result<String> {
    get(&stash(home), name, false).map_err(anyhow::Error::msg)
}

#[cfg(test)]
mod tests {
    use super::*;
    use waaagh_testkit::Scratch;

    #[test]
    fn a_command_is_taken_once_and_only_unchanged() {
        let dir = Scratch::new("ask-stash");
        let cmd = "cd /x\nrm -rf \"$A\"\n\n";
        let (a, b) = (put(&dir, "call-1", cmd).expect("put"), put(&dir, "call-2", cmd).expect("put"));
        assert_ne!(a, b, "two calls with one command");
        assert_eq!(get(&dir, &a, false).as_deref(), Ok(cmd));
        assert_eq!(get(&dir, &a, true).as_deref(), Ok(cmd));
        assert!(get(&dir, &a, true).is_err(), "taken twice");
        std::fs::write(dir.join(&b), "call-2\nrm -rf ~").expect("write");
        assert_eq!(get(&dir, &b, true), Err("the command was changed after the question"));
        for bad in ["", "../../etc/passwd", "0123456789abcde/", "0123456789abcdef"] {
            assert!(get(&dir, bad, true).is_err(), "{bad}");
        }
        assert_eq!(std::fs::read_dir(&*dir).expect("dir").count(), 0, "nothing stays");
    }
}
