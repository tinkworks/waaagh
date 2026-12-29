//! git, which works in a tree of its own choosing: the one it is called in, or another that an option,
//! a variable or its configuration names.

use super::{At, Judge, MAX_SCRIPTS, Val, Weight, tools};
use crate::{gitconfig, path};

/// git subcommands that change a work tree or a branch.
const MUTATES: &[&str] = &[
    "add",
    "am",
    "apply",
    "checkout",
    "cherry-pick",
    "clean",
    "commit",
    "merge",
    "mv",
    "pull",
    "rebase",
    "reset",
    "restore",
    "revert",
    "rm",
    "stash",
    "switch",
];

/// Subcommands that change the files or the index of the tree they work in, but in the forms of
/// [`reads`].
const CHANGES_TREE: &[&str] = &[
    "am",
    "apply",
    "checkout",
    "checkout-index",
    "cherry-pick",
    "clean",
    "merge",
    "mv",
    "pull",
    "read-tree",
    "rebase",
    "reset",
    "restore",
    "revert",
    "rm",
    "sparse-checkout",
    "stash",
    "submodule",
    "switch",
    "update-index",
    "worktree",
];

/// git's own commands, whose names no alias takes.
const OWN: &[&str] = &[
    "add",
    "am",
    "annotate",
    "apply",
    "archive",
    "bisect",
    "blame",
    "branch",
    "bundle",
    "cat-file",
    "check-ignore",
    "checkout",
    "checkout-index",
    "cherry",
    "cherry-pick",
    "clean",
    "clone",
    "commit",
    "commit-tree",
    "config",
    "count-objects",
    "describe",
    "diff",
    "diff-files",
    "diff-index",
    "diff-tree",
    "fetch",
    "for-each-ref",
    "format-patch",
    "fsck",
    "gc",
    "grep",
    "hash-object",
    "help",
    "init",
    "log",
    "ls-files",
    "ls-remote",
    "ls-tree",
    "maintenance",
    "merge",
    "merge-base",
    "merge-tree",
    "mv",
    "name-rev",
    "notes",
    "prune",
    "pull",
    "push",
    "range-diff",
    "read-tree",
    "rebase",
    "reflog",
    "remote",
    "repack",
    "replace",
    "rerere",
    "reset",
    "restore",
    "rev-list",
    "rev-parse",
    "revert",
    "rm",
    "shortlog",
    "show",
    "show-ref",
    "sparse-checkout",
    "stash",
    "status",
    "submodule",
    "switch",
    "symbolic-ref",
    "tag",
    "update-index",
    "update-ref",
    "var",
    "verify-commit",
    "version",
    "worktree",
    "write-tree",
];

/// The `GIT_*` variables a command has, as far as the line sets them.
#[derive(Debug, Clone, Default)]
pub(crate) struct Env {
    /// One is set, or may be.
    pub(super) set: bool,
    vars: Vec<(String, Val)>,
}

impl Env {
    pub(super) fn add(&mut self, name: &str, val: Val) {
        self.set = true;
        self.vars.push((name.to_owned(), val));
    }
    fn get(&self, name: &str) -> Option<&Val> {
        self.vars.iter().rev().find(|(n, _)| n == name).map(|(_, v)| v)
    }
    /// A variable that carries configuration has a key that `named` knows.
    fn config(&self, named: fn(&str) -> bool) -> bool {
        self.vars
            .iter()
            .any(|(n, v)| (n.starts_with("GIT_CONFIG_KEY_") || n == "GIT_CONFIG_PARAMETERS") && named(v.text.as_deref().unwrap_or(&v.show)))
    }
}

/// `text` names a setting that moves the work tree, or a file that can hold one.
fn names_tree(text: &str) -> bool {
    let t = text.to_ascii_lowercase();
    ["core.worktree", "include.", "includeif.", "extensions.worktreeconfig"].iter().any(|k| t.contains(k))
}

fn names_alias(text: &str) -> bool {
    let t = text.to_ascii_lowercase();
    ["alias.", "include.", "includeif."].iter().any(|k| t.contains(k))
}

/// A git command taken apart.
struct Call<'v> {
    /// Where it is called.
    called: &'v At,
    /// Where it runs, past each `-C`.
    at: At,
    /// The options before the subcommand.
    options: &'v [Val],
    sub: String,
    rest: &'v [Val],
    work_tree: Option<Val>,
    git_dir: Option<Val>,
    namespace: bool,
    /// Each `-c core.worktree`.
    trees: Vec<Val>,
    /// `--config-env` names a setting that moves the work tree.
    moved_by_env: bool,
    /// A `-c` includes a file, which can hold any setting.
    includes: bool,
    /// Each `-c alias.NAME=VALUE`.
    aliases: Vec<(String, Val)>,
    /// The input of a loop or of `xargs` says which tree it works in.
    from_input: bool,
}

/// `git SUB REST` can lose work that is in no commit. A `switch`, a `rebase` or `worktree add` stops
/// instead, and the owner's own loops over their repositories are full of those.
fn loses_work(sub: &str, rest: &[Val]) -> bool {
    let forced = || {
        rest.iter().any(|v| {
            let t = v.text.as_deref().unwrap_or(&v.show);
            t == "--"
                || t == "."
                || t == "--force"
                || t == "--discard-changes"
                || t.starts_with('-') && !t.starts_with("--") && t.contains('f')
        })
    };
    match sub {
        "reset" => rewrites(sub, rest),
        "rm" => !rest.iter().any(|v| v.is("--cached")),
        "checkout" | "switch" | "submodule" => forced() || rest.iter().any(|v| v.is("-B") || v.is("-C") || v.is("--force-create")),
        "worktree" => rest.iter().any(|v| v.is("remove")),
        "stash" => rest.iter().any(|v| v.is("drop") || v.is("clear")),
        "am" | "cherry-pick" | "merge" | "rebase" | "revert" => rest.iter().any(|v| v.is("--abort") || v.is("--skip")),
        "pull" | "sparse-checkout" | "update-index" => false,
        _ => true,
    }
}

/// `git SUB REST` drops commits, here or at the remote, that no branch may hold after it.
fn drops_commits(sub: &str, rest: &[Val]) -> bool {
    let has = |names: &[&str]| rest.iter().any(|v| names.iter().any(|n| v.is(n)));
    // Alone or in a cluster: `-uf`.
    let short = |letters: &[char]| {
        rest.iter().filter_map(|v| v.text.as_deref()).any(|t| t.starts_with('-') && !t.starts_with("--") && t.contains(letters))
    };
    match sub {
        "branch" => short(&['D', 'M', 'C', 'f']) || has(&["--force"]),
        "push" => {
            short(&['f', 'd'])
                || has(&["--delete", "--mirror", "--prune"])
                || rest.iter().any(|v| v.starts("--force"))
                || rest.iter().any(|v| v.starts("+") || v.starts(":"))
        }
        "gc" => rest.iter().any(|v| v.starts("--prune")),
        "update-ref" => short(&['d']) || has(&["--stdin"]),
        "reflog" => has(&["expire", "delete"]),
        "filter-branch" | "filter-repo" => true,
        _ => false,
    }
}

/// `v` without the `head` it starts with.
fn after(v: &Val, head: &str) -> Val {
    let cut = |t: &str| t.strip_prefix(head).unwrap_or(t).to_owned();
    Val { text: v.text.as_deref().map(cut), show: cut(&v.show), maybe: Vec::new(), ..v.clone() }
}

impl Judge<'_> {
    pub(super) fn git(&mut self, args: &[Val], at: &At) {
        let Some(call) = self.git_call(args, at) else { return };
        if self.git_alias(&call) {
            return;
        }
        self.git_config(&call);
        let (sub, rest) = (call.sub.as_str(), call.rest);
        let in_lane = self.places.lane.is_some();
        let soft = sub == "reset" && rest.iter().any(|v| v.is("--soft"));
        let bound = self.places.known_lane || self.places.agent;
        let changes = CHANGES_TREE.contains(&sub) && !soft && !reads(sub, rest) && (bound || loses_work(sub, rest));
        // The owner's push that checks the remote first needs no question.
        let drops = drops_commits(sub, rest) && (bound || !rest.iter().any(|v| v.starts("--force-with-lease")));
        if in_lane && call.from_input && (changes || drops) {
            let text = format!("git {sub}: it changes the repositories read from the input; name each literal path");
            self.find("ls-xargs-git", Weight::Lane, text);
            return;
        }
        self.git_forbidden(&call);
        if sub == "worktree" && rest.iter().any(|v| v.is("remove")) {
            self.quiet(at, "git worktree remove", false);
        }
        if sub == "clean" {
            if !clean_is_dry(rest) {
                self.git_clean(&call);
            }
        } else if in_lane && rewrites(sub, rest) {
            self.git_moved(&call);
        }
    }

    /// The options, the subcommand and its words; none without a subcommand that is known.
    fn git_call<'v>(&mut self, args: &'v [Val], at: &'v At) -> Option<Call<'v>> {
        let mut dir_from_input = at.lost_to_input;
        let mut c = Call {
            called: at,
            at: at.clone(),
            options: &[],
            sub: String::new(),
            rest: &[],
            work_tree: None,
            git_dir: None,
            namespace: false,
            trees: Vec::new(),
            moved_by_env: false,
            includes: false,
            aliases: Vec::new(),
            from_input: ["GIT_WORK_TREE", "GIT_DIR"].iter().any(|n| at.git.get(n).is_some_and(|v| v.input)),
        };
        let mut i = 0;
        while let Some(v) = args.get(i) {
            // `--work-tree="$D"`: the option is known, its value is not.
            let t = v.text.as_deref().unwrap_or(&v.show);
            let next = args.get(i.saturating_add(1));
            let long = ["--git-dir", "--work-tree", "--namespace", "--config-env"].iter().find(|o| t.split('=').next() == Some(**o));
            if v.text.is_none() && !t.starts_with('-') {
                return None;
            }
            i = i.saturating_add(1);
            if let Some(o) = long {
                let val = if t.contains('=') {
                    Some(after(v, &format!("{o}=")))
                } else {
                    i = i.saturating_add(1);
                    next.cloned()
                }?;
                match *o {
                    "--namespace" => c.namespace = true,
                    "--config-env" => {
                        let names = val.text.as_deref().unwrap_or(&val.show);
                        c.moved_by_env |= names_tree(names);
                        if names_alias(names) {
                            self.find(
                                "ls-git-alias-env",
                                Weight::Unread,
                                "git --config-env: an alias from the environment is not followed",
                            );
                        }
                    }
                    o => {
                        c.from_input |= val.input;
                        *(if o == "--git-dir" { &mut c.git_dir } else { &mut c.work_tree }) = Some(val);
                    }
                }
                continue;
            }
            match t {
                "-C" => {
                    let dir = next?;
                    if dir.input || dir.starts("/") {
                        dir_from_input = dir.input;
                    }
                    c.at.cwds = match dir.text.as_deref() {
                        Some(d) if d.starts_with('/') => vec![path::norm(d, "/")],
                        Some(d) => c.at.cwds.iter().filter_map(|c| path::walk(d, c)).collect(),
                        None => Vec::new(),
                    };
                    i = i.saturating_add(1);
                }
                "-c" => {
                    let set = next?;
                    let text = set.text.as_deref().unwrap_or(&set.show);
                    let key = text.split('=').next().unwrap_or_default();
                    let value = || after(set, &format!("{key}="));
                    if set.text.is_none() && (key.contains('$') || !text.contains('=')) {
                        self.find("ls-unspelled", Weight::Unread, "git -c: a setting the hook cannot spell out, which can be an alias");
                    } else if let Some(name) = gitconfig::alias_name(&key.to_ascii_lowercase()) {
                        c.aliases.push((name.to_owned(), value()));
                    } else if key.to_ascii_lowercase().starts_with("include") {
                        c.includes = true;
                    } else if key.eq_ignore_ascii_case("core.worktree") {
                        c.from_input |= set.input;
                        c.trees.push(value());
                    }
                    i = i.saturating_add(1);
                }
                t if t.starts_with('-') => {}
                t => {
                    t.clone_into(&mut c.sub);
                    c.options = args.get(..i.saturating_sub(1)).unwrap_or_default();
                    c.rest = args.get(i..).unwrap_or_default();
                    c.from_input |= dir_from_input;
                    return Some(c);
                }
            }
        }
        None
    }

    /// `git config` that gives a setting a value: an alias, or one that moves the work tree.
    fn git_config(&mut self, c: &Call<'_>) {
        let looks =
            |v: &Val| v.starts("--get") || ["--list", "-l", "--unset", "--unset-all", "get", "list", "unset"].iter().any(|f| v.is(f));
        if c.sub != "config" || c.rest.iter().any(looks) {
            return;
        }
        for (key, value) in c.rest.iter().zip(c.rest.iter().skip(1)) {
            let Some(key) = key.text.as_deref().map(str::to_ascii_lowercase) else { continue };
            if let Some(name) = gitconfig::alias_name(&key) {
                self.aliases.push((name.to_owned(), value.clone()));
                return;
            }
            if names_tree(&key) {
                self.git_made = Some(format!("git config {key}"));
                return;
            }
        }
    }

    /// The orchestrator's checkouts, which no other session changes.
    fn git_forbidden(&mut self, c: &Call<'_>) {
        let (sub, rest) = (c.sub.as_str(), c.rest);
        let has = |names: &[&str]| rest.iter().any(|v| names.iter().any(|n| v.is(n)));
        let mutates = MUTATES.contains(&sub)
            || sub == "branch" && has(&["-d", "-D", "-m", "-M", "-c", "-C", "-f", "--delete", "--move", "--copy", "--force"])
            || sub == "worktree" && has(&["remove", "move"]);
        if !mutates || sub == "stash" && has(&["list", "show"]) || self.places.forbidden.is_empty() {
            return;
        }
        let outer = ["GIT_WORK_TREE", "GIT_DIR"].iter().filter_map(|n| c.at.git.get(n));
        let named = [&c.git_dir, &c.work_tree].into_iter().flatten().chain(&c.trees).chain(outer).filter_map(|v| v.text.as_deref());
        let mut all = c.at.cwds.clone();
        all.extend(named.flat_map(|n| c.at.cwds.iter().filter_map(|c| path::walk(n, c))));
        if c.work_tree.is_none() {
            all.extend(trees(c).into_iter().flatten());
        }
        for t in all {
            if let Some(f) = self.places.forbidden(&t) {
                let text = format!("git {sub}: {t} is in the orchestrator's checkout {f}; work in your own worktree");
                self.find("ls-forbidden", Weight::Deny, text);
            }
        }
    }

    /// `git reset --hard` and its like in a tree that is not the one it is called in: a write there.
    fn git_moved(&mut self, c: &Call<'_>) {
        if c.work_tree.is_some() || c.at.git.get("GIT_WORK_TREE").is_some() {
            return;
        }
        let sub = &c.sub;
        if c.at.git.get("GIT_COMMON_DIR").is_some() {
            let text = format!("git {sub}: GIT_COMMON_DIR moves the settings that name the work tree it changes; unset it");
            self.find("ls-git-common-dir", Weight::Lane, text);
            return;
        }
        if let Some(made) = self.git_unread_settings(c) {
            let text = format!("git {sub}: {made} may set the work tree it changes; run that step on its own first");
            self.find("ls-git-clean-tree", Weight::Lane, text);
            return;
        }
        let Some(mut moved) = trees(c) else { return };
        moved.extend(c.trees.iter().filter_map(|v| v.text.clone()).filter(|t| t.starts_with('/')));
        let tops: Vec<String> = c.at.cwds.iter().filter_map(|c| path::real(&gitconfig::top(c)?)).collect();
        for t in moved {
            if !path::real(&t).is_some_and(|t| tops.contains(&t)) {
                self.write(&Val::known(&t), &c.at, &format!("git {sub} (its core.worktree)"));
            }
        }
    }

    /// What sets the work tree where the hook cannot read it yet: a step before this one on the line,
    /// or a variable.
    fn git_unread_settings(&self, c: &Call<'_>) -> Option<String> {
        if c.moved_by_env {
            return Some("--config-env".to_owned());
        }
        if c.at.git.config(names_tree) {
            return Some("a GIT_CONFIG variable".to_owned());
        }
        self.git_made.clone()
    }

    fn git_clean(&mut self, c: &Call<'_>) {
        let mut at = c.at.clone();
        let mut known = !at.cwds.is_empty();
        if let Some(w) = &c.work_tree {
            // Given outright, it decides.
            let tree = |d: &str| {
                if d.starts_with('/') { path::walk(d, "/").map(|p| vec![p]) } else { at.cwds.iter().map(|c| path::walk(d, c)).collect() }
            };
            at.cwds = w.text.as_deref().and_then(tree).unwrap_or_default();
            known = !at.cwds.is_empty();
        } else if at.git.set || c.git_dir.is_some() || c.namespace || !c.trees.is_empty() || self.git_unread_settings(c).is_some() {
            known = false;
        } else {
            let mut trees = Vec::new();
            for dir in &at.cwds {
                match gitconfig::trees(dir, None) {
                    Some(t) => {
                        trees.extend((!t.sure).then(|| dir.clone()));
                        trees.extend(t.named);
                    }
                    None => known = false,
                }
            }
            at.cwds = trees;
        }
        if !known {
            let text = "git clean: which work tree it cleans is not known; run it with -C DIR alone";
            self.find("ls-git-clean-tree", Weight::Unread, text);
            return;
        }
        let paths = tools::operands(c.rest, &["-e", "--exclude"]);
        if paths.is_empty() {
            self.delete_in(&Val::known("."), "", &at, true, "git clean");
        }
        for p in paths {
            // The top of the tree itself stays.
            if ["./", ":/"].iter().any(|t| p.text.as_deref().is_some_and(|p| p.trim_end_matches('/') == t.trim_end_matches('/'))) {
                self.delete_in(&Val::known("."), "", &at, true, "git clean");
            } else {
                self.delete(p, &at, true, "git clean");
            }
        }
    }

    /// Judges what an alias runs, when the subcommand is one: from `-c`, from a `git config` before it on
    /// the line, or as saved.
    fn git_alias(&mut self, c: &Call<'_>) -> bool {
        if OWN.contains(&c.sub.as_str()) {
            return false;
        }
        if c.includes || c.at.git.config(names_alias) {
            let text = format!("git {}: an alias set in the environment or an included file is not followed", c.sub);
            self.find("ls-git-alias-env", Weight::Unread, text);
            return true;
        }
        let name = c.sub.to_ascii_lowercase();
        let set = c.aliases.iter().rev().chain(self.aliases.iter().rev()).find(|(n, _)| *n == name).map(|(_, v)| v.clone());
        let values = if let Some(v) = set {
            vec![v]
        } else {
            let start = std::slice::from_ref(&self.start);
            let dirs = if c.at.cwds.is_empty() { start } else { c.at.cwds.as_slice() };
            let mut all: Vec<String> = dirs.iter().flat_map(|d| gitconfig::alias(&name, d, &self.places.home)).collect();
            all.sort();
            all.dedup();
            all.iter().map(|t| Val::known(t)).collect()
        };
        for v in &values {
            let words = v.text.as_deref().and_then(|t| if t.starts_with('!') { Some(Vec::new()) } else { gitconfig::words(t) });
            let (Some(text), Some(words)) = (v.text.as_deref(), words) else {
                self.find(
                    "ls-unspelled",
                    Weight::Unread,
                    format!("git {name}: an alias the hook cannot spell out; run the command itself"),
                );
                continue;
            };
            if let Some(script) = text.strip_prefix('!') {
                self.git_shell_alias(c, script);
            } else if self.scripts >= MAX_SCRIPTS {
                self.find("ls-nest-deep", Weight::Unread, format!("git {name}: an alias of aliases too deep to follow"));
            } else {
                // Where a `-C` leads is judged again, from the start.
                let mut all = c.options.to_vec();
                all.extend(words.iter().map(|w| Val::known(w)));
                all.extend_from_slice(c.rest);
                self.scripts = self.scripts.saturating_add(1);
                self.git(&all, c.called);
                self.scripts = self.scripts.saturating_sub(1);
            }
        }
        !values.is_empty()
    }

    /// `!SCRIPT`, which a shell runs at the top of the work tree, the words after the alias as its last
    /// ones.
    fn git_shell_alias(&mut self, c: &Call<'_>, script: &str) {
        let elsewhere = ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR"].iter().any(|n| c.at.git.get(n).is_some());
        let elsewhere = elsewhere || c.git_dir.is_some() || c.work_tree.is_some() || !c.trees.is_empty();
        let mut tops = Vec::new();
        let mut moved = self.git_unread_settings(c).is_some();
        for dir in &c.at.cwds {
            let top = gitconfig::top(dir).unwrap_or_else(|| dir.clone());
            // A submodule's configuration names the folder it is in.
            let same = |t: &String| path::real(t).is_some_and(|t| Some(t) == path::real(&top));
            moved |= gitconfig::trees(dir, None).is_none_or(|t| !t.named.iter().all(same));
            tops.push(top);
        }
        if elsewhere || moved {
            let text = format!("git {}: which folder its alias runs in is not known; run the command itself", c.sub);
            self.find("ls-git-alias-dir", Weight::Unread, text);
            return;
        }
        let words: String = c.rest.iter().map(|v| format!(" {}", shell_word(v))).collect();
        // git hands each `-c` on to what the script runs.
        let before = self.aliases.len();
        self.aliases.extend(c.aliases.iter().cloned());
        self.script(&format!("{script}{words}"), tops);
        self.aliases.truncate(before);
    }
}

/// The work trees git's configuration surely sends the command to, for each folder it may run in.
fn trees(c: &Call<'_>) -> Option<Vec<String>> {
    let dir = c.git_dir.as_ref().or_else(|| c.at.git.get("GIT_DIR"));
    let dir = match dir {
        Some(v) => Some(v.text.as_deref()?),
        None => None,
    };
    let all = c.at.cwds.iter().map(|c| gitconfig::trees(c, dir)).collect::<Option<Vec<_>>>()?;
    Some(all.into_iter().filter(|t| t.sure).flat_map(|t| t.named).collect())
}

/// `v` as a shell reads it back: the same word, or one it does not know either.
fn shell_word(v: &Val) -> String {
    let Some(t) = &v.text else {
        // A command's output and a list stay what they are: more than one name.
        let unknown = if v.output || v.many { "$(true)" } else { "$git_alias_word" };
        return if v.splits { unknown.to_owned() } else { format!("\"{unknown}\"") };
    };
    if !v.glob {
        return format!("'{}'", t.replace('\'', "'\\''"));
    }
    t.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || "*?[]/._-".contains(c) {
                c.to_string()
            } else {
                format!("'{}'", if c == '\'' { "'\\''".to_owned() } else { c.to_string() })
            }
        })
        .collect()
}

/// The subcommand overwrites or deletes files of its work tree.
fn rewrites(sub: &str, rest: &[Val]) -> bool {
    let has = |names: &[&str]| rest.iter().any(|v| names.iter().any(|n| v.is(n)));
    match sub {
        "reset" => has(&["--hard", "--merge", "--keep"]),
        "restore" => !has(&["--staged", "-S"]) || has(&["--worktree", "-W", "-SW", "-WS"]),
        "stash" => !rest.first().is_some_and(|v| ["list", "show", "create", "store", "drop", "clear", "branch"].iter().any(|n| v.is(n))),
        "checkout" | "switch" => true,
        _ => false,
    }
}

/// `git clean ARGS` only says what it would delete.
fn clean_is_dry(rest: &[Val]) -> bool {
    let mut dry = false;
    let mut value = false;
    for v in rest {
        if std::mem::take(&mut value) {
            continue;
        }
        match v.text.as_deref() {
            Some("--") => break,
            Some("--dry-run") => dry = true,
            Some("--no-dry-run") => dry = false,
            Some("--exclude") => value = true,
            Some(t) if t.starts_with('-') && !t.starts_with("--") => {
                // What follows an `e` is its pattern.
                let flags = t.split('e').next().unwrap_or_default();
                dry |= flags.contains('n');
                value = t.len() == flags.len().saturating_add(1);
            }
            _ => {}
        }
    }
    dry
}

/// A form of a subcommand in [`CHANGES_TREE`] that changes nothing: a listing, or a dry run. An option
/// that is not known to be harmless counts, and so does a word that the input can make an option.
pub(super) fn reads(sub: &str, rest: &[Val]) -> bool {
    let texts: Vec<Option<&str>> = rest.iter().map(|v| v.text.as_deref()).collect();
    let first = texts.first().copied().flatten();
    let mut dry = false;
    let mut words = rest.iter();
    match (sub, first) {
        ("worktree" | "sparse-checkout", _) => return first == Some("list"),
        ("rebase" | "am", _) => {
            return rest.len() == 1
                && first.is_some_and(|t| t == "--show-current-patch" || sub == "am" && t.starts_with("--show-current-patch="));
        }
        // Alone it is `submodule status`.
        ("submodule", _) => {
            let mut past = texts.iter().skip_while(|t| matches!(t, Some("--quiet" | "-q" | "--cached")));
            return matches!(past.next(), None | Some(Some("status" | "summary")));
        }
        ("stash", Some("list" | "show")) => {
            dry = true;
            words.next();
        }
        ("clean" | "rm" | "mv" | "apply", _) => {}
        _ => return false,
    }
    while let Some(v) = words.next() {
        if v.is("--") {
            break;
        }
        if v.leads {
            return false;
        }
        let t = v.text.as_deref().unwrap_or(&v.show);
        if !t.starts_with('-') || t.len() < 2 {
            continue;
        }
        let number = |t: &str| !t.is_empty() && t.chars().all(|c| c.is_ascii_digit());
        match (sub, t) {
            // git log's and git diff's options: `--output=F` writes F, and any start of the name will do.
            ("stash", t) if t.starts_with("--o") => return false,
            ("apply", "--check" | "--stat" | "--numstat" | "--summary") | ("clean" | "rm" | "mv", "--dry-run") => dry = true,
            ("stash", _)
            | (
                "apply",
                "--index"
                | "--cached"
                | "--reverse"
                | "--verbose"
                | "--3way"
                | "--quiet"
                | "--recount"
                | "--unidiff-zero"
                | "--allow-empty"
                | "--ignore-whitespace"
                | "--ignore-space-change"
                | "-R"
                | "-v"
                | "-q"
                | "-z"
                | "-3",
            )
            | ("clean", "--force" | "--quiet")
            | ("rm", "--force" | "--quiet" | "--cached" | "--ignore-unmatch")
            | ("mv", "--force" | "--verbose") => {}
            ("apply", "-p" | "-C") => {
                if !words.next().and_then(|v| v.text.as_deref()).is_some_and(number) {
                    return false;
                }
            }
            ("apply", t) => {
                let count = ["-p", "-C"].iter().any(|o| t.strip_prefix(o).is_some_and(number));
                let shaped = ["--whitespace=", "--directory=", "--include=", "--exclude="].iter().any(|o| t.starts_with(o));
                if !(count || shaped && v.text.is_some() && !v.input) {
                    return false;
                }
            }
            ("clean", "--exclude") => {
                words.next();
            }
            ("clean", t) if t.starts_with("--exclude=") => {}
            (_, t) if t.starts_with("--") => return false,
            (_, t) => {
                let flags = if sub == "clean" { t.split('e').next().unwrap_or_default() } else { t };
                dry |= flags.contains('n');
                if sub == "clean" && t.len() == flags.len().saturating_add(1) {
                    words.next();
                }
            }
        }
    }
    dry
}
