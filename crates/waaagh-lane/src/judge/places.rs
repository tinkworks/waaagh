//! Which paths a session may write and delete.

use super::{At, Finding, Judge, MAX_GIVEN, Val, Weight};
use crate::{path, session};
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};

/// The session and the paths that matter to it.
#[derive(Debug, Clone, Default)]
pub struct Places {
    pub home: String,
    pub tmpdir: Option<String>,
    /// The linked worktree the session is in, as its cwd spells it; none in a main checkout or
    /// outside a repository, where writes and deletions are bounded by the protected roots alone.
    pub lane: Option<String>,
    /// The repository's common git directory.
    pub common_dir: Option<PathBuf>,
    /// A subagent, `$WAAAGH_LANE_ROOT`, or a worktree with a live row in `lanes.tsv`.
    pub known_lane: bool,
    pub agent: bool,
    /// The worktrees with a live row in a `lanes.tsv`, also resolved.
    pub lanes: Vec<String>,
    /// Checkouts nobody but the orchestrator changes.
    pub forbidden: Vec<String>,
    /// Temp dirs, the state root and `$WAAAGH_LANE_ALLOW`.
    pub allowed: Vec<String>,
    /// Where the hook keeps its questions, the owner's answers and the model trained on them.
    pub records: Option<String>,
    /// Never deleted, nor anything in them.
    pub trees: Vec<String>,
    /// Never deleted themselves.
    pub exacts: Vec<String>,
    /// `WAAAGH_OWNER_SIBLING_WORKTREES=allow`: the owner's session may change what is below another
    /// linked worktree of the repository.
    pub siblings: bool,
    /// `$CDPATH` is set.
    pub cdpath: bool,
}

/// The folders of `~/.claude` that Claude Code reads as settings or keeps its records and programs in.
pub(crate) const CLAUDE_OWN: &[&str] = &[
    "agent-memory",
    "agents",
    "backups",
    "cache",
    "chrome",
    "commands",
    "debug",
    "downloads",
    "file-history",
    "hooks",
    "ide",
    "local",
    "mods",
    "output-styles",
    "paste-cache",
    "plans",
    "plugins",
    "projects",
    "rm-guard",
    "routines",
    "rules",
    "scheduled-tasks",
    "session-env",
    "sessions",
    "shell-snapshots",
    "skills",
    "state",
    "statsig",
    "tasks",
    "teams",
    "telemetry",
    "themes",
    "todos",
    "uploads",
    "workflows",
];

/// `$HOME`'s hidden entries and `~/Library` a shell may write in the owner's session all the same.
pub(crate) const PLAIN_BELOW_HOME: &[&str] =
    &[".cache", "Library/Caches", "Library/Logs", "Library/Application Support/Claude/side-session-notes"];

/// The folders as they are named and as they really are.
fn roots(of: &[String]) -> impl Iterator<Item = String> + '_ {
    of.iter().flat_map(|r| [Some(r.clone()), path::real(r)]).flatten()
}

impl Places {
    /// The protected roots in every place: `extra` are the SDK and `$WAAAGH_PROTECTED_PATHS`.
    pub fn protect(&mut self, extra: impl IntoIterator<Item = String>) {
        let home = &self.home;
        self.trees = ["Library", ".gradle", ".android", ".m2", ".ssh", "Android"].iter().map(|d| format!("{home}/{d}")).collect();
        self.trees
            .extend(["/Applications", "/System", "/Library", "/usr", "/bin", "/sbin", "/etc", "/opt", "/private/etc"].map(str::to_owned));
        self.trees.extend(extra.into_iter().filter(|p| p.starts_with('/')).map(|p| path::norm(&p, "/")));
        self.exacts = ["", "/.claude", "/.config"].iter().map(|d| format!("{home}{d}")).collect();
        self.exacts
            .extend(["/", "/var", "/private", "/private/var", "/tmp", "/private/tmp", "/Users", "/home", "/Volumes"].map(str::to_owned));
    }

    /// The protected root a deletion of `p` takes: `p` itself when `whole`, else what is in it.
    fn protected(&self, p: &str, whole: bool) -> Option<String> {
        let tree = |r: &String| path::inside_nocase(p, r) || path::inside_nocase(r, p);
        let exact = |r: &String| if whole { path::inside_nocase(r, p) } else { path::inside_nocase(r, p) && !r.eq_ignore_ascii_case(p) };
        roots(&self.trees).find(tree).or_else(|| roots(&self.exacts).find(exact))
    }

    /// The forbidden checkout holding `p`. A lane nested in one keeps its own worktree.
    pub(crate) fn forbidden(&self, p: &str) -> Option<String> {
        let real = path::real(p)?;
        if self
            .lane
            .as_deref()
            .and_then(path::real)
            .is_some_and(|l| path::inside(&real, &l) && !roots(&self.forbidden).any(|f| path::inside(&f, &l)))
        {
            return None;
        }
        roots(&self.forbidden).find(|f| path::inside_nocase(&real, f) || path::inside_nocase(p, f))
    }

    /// `real`, a resolved path, is at or below the worktree, a temp dir or another allowed root.
    fn in_bounds(&self, real: &str, strictly: bool) -> bool {
        if self.recorded(real) {
            return false;
        }
        let below = |r: &String| if strictly { path::below(real, r) } else { path::inside(real, r) };
        self.lane.iter().chain(&self.allowed).filter_map(|r| path::real(r)).any(|r| below(&r))
    }

    /// `real` is one of the hook's own records.
    fn recorded(&self, real: &str) -> bool {
        self.records.as_deref().and_then(path::real).is_some_and(|r| path::inside_nocase(real, &r))
    }

    /// `~/.claude/projects/<project>/memory`, which every session may write.
    fn memory(&self, real: &str) -> bool {
        self.under_home(real).and_then(|r| r.strip_prefix(".claude/projects/").map(str::to_owned)).is_some_and(|r| {
            let mut parts = r.split('/');
            parts.next().is_some_and(|p| !p.is_empty()) && parts.next() == Some("memory")
        })
    }

    fn under_home(&self, p: &str) -> Option<String> {
        let homes = [Some(self.home.clone()), path::real(&self.home)];
        homes.into_iter().flatten().filter(|h| h != "/").find_map(|h| p.strip_prefix(&format!("{h}/")).map(str::to_owned))
    }

    /// A place the owner's own session may write from a shell without a question (`lane-safety.md`,
    /// "The owner's shell writes"): a named file that is no configuration, no secret and not in this
    /// repository. A folder that exists is none: what is written in it is not named.
    fn owner_place(&self, p: &str) -> bool {
        let Some(rest) = self.under_home(p) else { return false };
        if rest.split('/').any(|part| part.eq_ignore_ascii_case(".git")) || self.recorded(p) {
            return false;
        }
        let meta = std::fs::metadata(p).ok();
        // A second name of a file can be a dotfile.
        if meta.as_ref().is_some_and(|m| m.is_dir() || m.nlink() > 1) {
            return false;
        }
        let plain = PLAIN_BELOW_HOME.iter().any(|r| path::below(&format!("/{rest}"), &format!("/{r}")));
        // A letter outside ASCII can spell one of these names to the filesystem.
        if !plain {
            let first = rest.split('/').next().unwrap_or_default();
            if first == ".claude" {
                let mut parts = rest.split('/').skip(1);
                let folder = parts.next().unwrap_or_default().to_lowercase();
                let user_dir = ["skills", "commands", "agents"].iter().any(|d| rest.split('/').nth(1) == Some(d));
                let own = !folder.is_ascii()
                    || folder.starts_with('.')
                    || folder.starts_with("agent-memory")
                    || CLAUDE_OWN.contains(&folder.as_str());
                // Not all of its folders are known, so a program is told by the file too.
                let program = Path::new(p).extension().is_none() || meta.is_some_and(|m| m.permissions().mode() & 0o111 != 0);
                if parts.next().is_none() || !user_dir && (own || program) {
                    return false;
                }
            } else if first.starts_with('.') || first.eq_ignore_ascii_case("library") {
                return false;
            }
        }
        let library = format!("{}/Library", self.home);
        let kept = self.trees.iter().filter(|t| **t != library).flat_map(|r| [Some(r.clone()), path::real(r)]).flatten();
        for r in kept {
            // In one, or the same folder in a spelling lower case does not know.
            let named = || Path::new(p).ancestors().any(|a| path::same_file(a, Path::new(&r)));
            if path::inside_nocase(p, &r) || named() {
                return false;
            }
        }
        !self.own_repo(p)
    }

    /// `p` is inside a checkout of this session's repository: a directory above it whose `.git` is
    /// the common git directory, or a file naming a git directory in it.
    fn own_repo(&self, p: &str) -> bool {
        let Some(common) = &self.common_dir else { return true };
        let main = common.parent().filter(|_| common.ends_with(".git"));
        if main.is_some_and(|m| Path::new(p).starts_with(m)) || Path::new(p).starts_with(common) {
            return true;
        }
        let jj = common.parent().map(|m| m.join(".jj/repo")).filter(|r| r.exists());
        Path::new(p).ancestors().any(|d| {
            // A git directory of any name: a bare repository's hooks run code.
            if path::same_file(d, common) || d.join("HEAD").is_file() && d.join("objects").is_dir() && d.join("refs").is_dir() {
                return true;
            }
            // A jj workspace of this repository names its store in a file.
            let store = d.join(".jj/repo");
            let to = std::fs::read_to_string(&store).map_or_else(|_| store.clone(), |t| d.join(".jj").join(t.trim_end()));
            if jj.as_deref().is_some_and(|r| path::same_file(&to, r)) {
                return true;
            }
            let git = d.join(".git");
            if git.is_dir() {
                return path::same_file(&git, common);
            }
            let Ok(text) = std::fs::read_to_string(&git) else { return false };
            let Some(to) = text.lines().next().and_then(|l| l.strip_prefix("gitdir: ")) else { return false };
            d.join(to).ancestors().any(|a| path::same_file(a, common))
        })
    }

    /// The folders a guarded command may delete in, resolved.
    pub fn deletable(&self) -> Vec<String> {
        self.lane.iter().chain(&self.allowed).filter_map(|r| path::real(r)).filter(|r| r != "/").collect()
    }
}

impl Judge<'_> {
    /// `real` is in another linked worktree of this repository that the call may change: one it went
    /// to with `cd` (a lane's agent starts in the orchestrator's folder), or any, when the owner
    /// said so.
    fn other_worktree(&self, real: &str, at: &At) -> bool {
        let Some(common) = self.places.common_dir.as_deref().filter(|_| self.places.lane.is_some()) else { return false };
        let top = |p: &str| session::linked_worktree(p, common).and_then(|t| path::real(&t));
        let Some(there) = top(real) else { return false };
        path::below(real, &there)
            && ((self.places.siblings && !self.places.known_lane && !self.places.agent)
                || (!at.cwds.is_empty() && at.cwds.iter().all(|c| top(c).as_deref() == Some(&there))))
    }

    /// The full paths `v` may be; `None` when it is not known, reported when the cwd is what is lost.
    fn paths(&mut self, v: &Val, at: &At, what: &str) -> Option<Vec<String>> {
        let text = v.text.as_deref()?;
        if text.starts_with('/') {
            return path::walk(text, "/").map(|p| vec![p]);
        }
        if at.cwds.is_empty() {
            self.cwd_lost(v, what);
            return None;
        }
        at.cwds.iter().map(|c| path::walk(text, c)).collect()
    }

    /// A file a shell command writes.
    pub(crate) fn write(&mut self, v: &Val, at: &At, what: &str) {
        if let Some(t) = v.text.iter().chain(&v.maybe).find(|t| git_file(t)) {
            self.git_made = Some(format!("the write of {t}"));
        }
        if v.text.as_deref().is_some_and(|t| t.is_empty() || device(t)) {
            return;
        }
        if self.places.lane.is_none() && self.places.forbidden.is_empty() {
            self.records_kept(v, what);
            return;
        }
        // A path that is not known is not judged, or every `> "$F"` would be: each text its variables
        // were given is.
        if v.text.is_none() {
            if v.lost {
                self.cwd_lost(v, what);
            }
            for t in v.maybe.iter().take(MAX_GIVEN) {
                if !self.seen.insert(format!("{what}\0{t}\0{}", at.cwds.join("\0"))) {
                    continue;
                }
                self.write(&Val { text: Some(t.clone()), show: v.show.clone(), quoted: v.quoted, ..Val::default() }, at, what);
            }
        }
        if v.glob {
            self.find("ls-glob-deep", Weight::Unread, format!("{what} {}: a glob in a path that is written; name the file", v.show));
            return;
        }
        let Some(paths) = self.paths(v, at, what) else { return };
        for p in paths {
            if let Some(f) = self.places.forbidden(&p) {
                self.find_at(
                    "ls-forbidden",
                    Weight::Deny,
                    format!("{what} {}: {p} is in the orchestrator's checkout {f}; work in your own worktree", v.show),
                    Some(&p),
                );
                continue;
            }
            let Some(lane) = self.places.lane.clone() else { continue };
            let Some(real) = path::real(&p) else {
                self.find("ls-write-outside", Weight::Lane, format!("{what} {}: a loop of links", v.show));
                continue;
            };
            if device(&real) || self.places.in_bounds(&real, false) || self.places.memory(&real) || self.other_worktree(&real, at) {
                continue;
            }
            let plain = |q: &str| self.places.owner_place(q);
            // A match of find is a file nobody named.
            if !self.places.known_lane && !self.places.agent && !v.deep && plain(&p) && plain(&real) {
                continue;
            }
            let through = if real == p { String::new() } else { format!(" (through a link: {real})") };
            self.find_at(
                "ls-write-outside",
                Weight::Lane,
                format!("{what} {}: writes outside the worktree {lane}{through}", v.show),
                Some(&real),
            );
        }
    }

    /// A deletion of `v`, of everything below it when `rec`.
    pub(crate) fn delete(&mut self, v: &Val, at: &At, rec: bool, what: &str) {
        if v.deep
            && let Some(dir) = v.text.as_deref().and_then(|t| t.rsplit_once('/')).map(|(d, _)| if d.is_empty() { "/" } else { d })
        {
            let d = Val { text: Some(dir.to_owned()), show: v.show.clone(), glob: v.glob, ..Val::default() };
            self.delete_in(&d, "", at, true, what);
            return;
        }
        let Some(text) = v.text.clone() else {
            if v.moved {
                self.find("ls-vars-moved", Weight::Ask, format!("{what} {}: the command changed a variable the shell itself uses", v.show));
            }
            if v.lost {
                self.cwd_lost(v, what);
                return;
            }
            // In a lane each text its variables were given; the owner's runs under the guard.
            if self.places.known_lane || self.places.agent {
                self.too_many(v, what);
                for t in v.maybe.iter().take(MAX_GIVEN) {
                    if self.seen.insert(format!("{what} {rec}\0{t}\0{}", at.cwds.join("\0"))) {
                        self.delete(
                            &Val { text: Some(t.clone()), show: v.show.clone(), quoted: v.quoted, ..Val::default() },
                            at,
                            rec,
                            what,
                        );
                    }
                }
            }
            // One file of an unknown name: a lane may, as it may write one. Not a list of them.
            if !rec && self.places.known_lane && !v.output && !v.many {
                return;
            }
            if self.places.lane.is_some() {
                let rule = if rec { "ls-rm-var" } else { "ls-read-delete" };
                self.find(rule, Weight::Unread, format!("{what} {}: a path built from a variable; name the literal path", v.show));
            }
            return;
        };
        if text.is_empty() {
            return;
        }
        if v.glob {
            // `dir/x*` deletes entries of dir. A glob before the last part can lead through a link.
            let cut = text.find(['*', '?', '[']).unwrap_or(text.len());
            let (dir, start, tail) = match text.get(..cut).and_then(|t| t.rfind('/')) {
                Some(slash) => (
                    text.get(..slash).unwrap_or_default(),
                    text.get(slash.saturating_add(1)..cut).unwrap_or_default(),
                    text.get(cut..).unwrap_or_default(),
                ),
                None => ("", text.get(..cut).unwrap_or_default(), text.get(cut..).unwrap_or_default()),
            };
            if tail.trim_end_matches('*').contains('/')
                || start.starts_with('.') && start.len() < 3
                || tail.starts_with('[') && start.is_empty()
            {
                self.find(
                    "ls-glob-deep",
                    Weight::Unread,
                    format!("{what} {}: a glob that can reach several folders; name the paths", v.show),
                );
                return;
            }
            let dir = if dir.is_empty() && text.starts_with('/') {
                "/"
            } else if dir.is_empty() {
                "."
            } else {
                dir
            };
            let d = Val { text: Some(dir.to_owned()), show: v.show.clone(), ..Val::default() };
            // `/tmp/*` is all of it.
            let all = rec && start.is_empty() && tail == "*";
            let places = self.places;
            let whole = |p: &String| roots(&places.exacts).any(|r| path::real(p).is_some_and(|p| r.eq_ignore_ascii_case(&p)));
            if let Some(p) = self.paths(&d, at, what).unwrap_or_default().iter().find(|p| all && whole(p)) {
                self.find_at("ls-protected", Weight::Deny, format!("{what} {}: everything in {p}", v.show), Some(p));
                return;
            }
            self.delete_in(&d, start, at, rec, what);
            return;
        }
        let Some(paths) = self.paths(v, at, what) else { return };
        // `rm -r link/` empties the link's target; `.` and `..` are what the cwd really is.
        let followed = text.ends_with('/') || matches!(text.rsplit('/').next(), Some("." | ".."));
        for p in paths {
            let Some(real) = (if followed { path::real(&p) } else { path::entry(&p) }) else {
                self.find("ls-delete-outside", Weight::Lane, format!("{what} {}: a loop of links", v.show));
                continue;
            };
            let hit = if rec {
                self.places.protected(&p, true).or_else(|| self.places.protected(&real, true))
            } else {
                let itself = |q: &str| roots(&self.places.trees).chain(roots(&self.places.exacts)).find(|r| r.eq_ignore_ascii_case(q));
                itself(&p).or_else(|| itself(&real))
            };
            if let Some(r) = hit {
                self.find_at("ls-protected", Weight::Deny, format!("{what} {}: protected path {r}", v.show), Some(&real));
                continue;
            }
            self.bounds(v, (&p, &real), at, rec, what);
        }
    }

    /// A deletion of the entries of `dir` that start with `start` (all of them when it is empty).
    pub(crate) fn delete_in(&mut self, dir: &Val, start: &str, at: &At, rec: bool, what: &str) {
        let Some(paths) = self.paths(dir, at, what) else {
            if dir.text.is_none() && self.places.lane.is_some() {
                self.find("ls-rm-var", Weight::Unread, format!("{what} {}: a path built from a variable; name the literal path", dir.show));
            }
            return;
        };
        for p in paths {
            let Some(real) = path::real(&p) else { continue };
            // A root below the folder counts when the entry that leads to it can match.
            let reach = |r: &String| {
                let at_root = path::inside_nocase(&real, r);
                let below = r.get(real.len()..).filter(|_| path::inside_nocase(r, &real)).map(|t| t.trim_start_matches('/').to_lowercase());
                at_root || below.is_some_and(|t| !t.is_empty() && t.starts_with(&start.to_lowercase()))
            };
            let exact = |r: &String| !r.eq_ignore_ascii_case(&real) && !path::below(&real.to_lowercase(), &r.to_lowercase()) && reach(r);
            let places = self.places;
            let hit = roots(&places.trees).find(reach).or_else(|| roots(&places.exacts).find(exact));
            if let Some(r) = hit.filter(|_| rec) {
                self.find_at("ls-protected", Weight::Deny, format!("{what} {}: protected path {r}", dir.show), Some(&real));
                continue;
            }
            if rec && self.places.records.as_deref().and_then(path::real).is_some_and(|r| reach(&r)) {
                let text = format!("{what} {}: the hook's own records are in it", dir.show);
                let weight = if self.places.lane.is_some() { Weight::Lane } else { Weight::Ask };
                self.find_at("ls-delete-outside", weight, text, Some(&real));
                continue;
            }
            let inner = path::norm(".match", &real);
            self.bounds(dir, (&path::norm(".match", &p), &inner), at, rec, what);
        }
    }

    /// Outside a worktree only the hook's own records are looked at, by a full path.
    fn records_kept(&mut self, v: &Val, what: &str) {
        let Some(real) = v.text.as_deref().filter(|t| t.starts_with('/')).and_then(path::real) else { return };
        if self.places.recorded(&real) {
            let rule = if what.starts_with("rm") { "ls-delete-outside" } else { "ls-write-outside" };
            self.find_at(rule, Weight::Ask, format!("{what} {}: it is one of the hook's own records", v.show), Some(&real));
        }
    }

    fn cwd_lost(&mut self, v: &Val, what: &str) {
        let text = format!("{what} {}: a relative path after a cd the hook cannot follow; use an absolute path", v.show);
        self.find("ls-cwd-lost", Weight::Deny, text);
    }

    /// More texts were given to the variables of `v` than are judged.
    fn too_many(&mut self, v: &Val, what: &str) {
        if v.maybe.len() > MAX_GIVEN {
            self.find("ls-out-of-time", Weight::Unread, format!("{what} {}: more values than the hook judges; name the paths", v.show));
        }
    }

    fn bounds(&mut self, v: &Val, (p, real): (&str, &str), at: &At, rec: bool, what: &str) {
        let forbidden = self.places.forbidden(p).or_else(|| self.places.forbidden(real));
        let holds = || roots(&self.places.forbidden).find(|f| rec && path::inside_nocase(f, real));
        if let Some(f) = forbidden.or_else(holds) {
            self.find_at(
                "ls-forbidden",
                Weight::Deny,
                format!("{what} {}: {p} is in the orchestrator's checkout {f}; work in your own worktree", v.show),
                Some(p),
            );
            return;
        }
        let Some(lane) = self.places.lane.clone() else {
            self.records_kept(&Val { text: Some(real.to_owned()), show: v.show.clone(), ..Val::default() }, what);
            return;
        };
        if rec && path::real(&lane).as_deref() == Some(real) {
            self.find_at(
                "ls-rm-lane-root",
                Weight::Lane,
                format!("{what} {}: that is the worktree itself; use git worktree remove", v.show),
                Some(real),
            );
        } else if !self.places.in_bounds(real, rec) && (rec || !self.places.memory(real)) && !self.other_worktree(real, at) {
            self.find_at(
                "ls-delete-outside",
                Weight::Lane,
                format!("{what} {}: outside the worktree {lane} and temp dirs", v.show),
                Some(real),
            );
        }
    }
}

/// A file that says where a repository is, or which work tree it has.
fn git_file(t: &str) -> bool {
    let mut parts = t.rsplit('/');
    match parts.next() {
        Some(".git" | "commondir") => true,
        Some("config" | "config.worktree") => parts.next() == Some(".git"),
        _ => false,
    }
}

/// A device whose writing changes nothing that is kept: not a disk.
fn device(p: &str) -> bool {
    p.strip_prefix("/dev/").is_some_and(|d| {
        matches!(d, "null" | "zero" | "random" | "urandom" | "stdin" | "stdout" | "stderr" | "ptmx")
            || ["tty", "fd/", "tcp/", "udp/", "pts/"].iter().any(|s| d.starts_with(s)) && !d.contains("..")
    })
}

/// The reasons as one line, each with its rule's id.
pub fn reasons(findings: &[Finding]) -> String {
    findings.iter().map(|f| format!("{} [{}]", f.text, f.rule)).collect::<Vec<_>>().join("; ")
}

/// Judges an edit tool's call on `file`: only the forbidden checkouts and the hook's records bind it.
pub fn edit(file: &str, cwd: &str, places: &Places) -> super::Verdict {
    let Some(p) = path::walk(file, cwd) else { return super::Verdict::Pass };
    let deny =
        |text: String| super::Verdict::Deny(vec![Finding { rule: "ls-forbidden", weight: Weight::Deny, path: Some(p.clone()), text }]);
    if path::real(&p).is_some_and(|r| places.recorded(&r)) {
        return deny(format!("{file} is one of the hook's own records; the owner marks an answer with waaagh lane alerts mark"));
    }
    match places.forbidden(&p) {
        Some(f) => deny(format!("{file} is in the orchestrator's checkout {f}; work in your own worktree")),
        None => super::Verdict::Pass,
    }
}
