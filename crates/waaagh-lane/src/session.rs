//! What is around a call: its worktree, whether that is a lane, and the paths that matter there.
//! Read from files and the environment; no process is started.

use crate::judge::Places;
use crate::path;
use std::path::{Path, PathBuf};

/// The environment, as a lookup so that a test can give its own.
pub type Env<'a> = &'a dyn Fn(&str) -> Option<String>;

/// The checkout holding `dir`: its top and git directory, and the repository's common one.
struct Checkout {
    top: PathBuf,
    git_dir: PathBuf,
    common: PathBuf,
}

fn checkout(dir: &str) -> Option<Checkout> {
    for d in Path::new(dir).ancestors() {
        let git = d.join(".git");
        if git.is_dir() {
            return Some(Checkout { top: d.to_owned(), common: git.clone(), git_dir: git });
        }
        if let Ok(text) = std::fs::read_to_string(&git) {
            let git_dir = d.join(text.lines().next()?.strip_prefix("gitdir: ")?);
            let common = match std::fs::read_to_string(git_dir.join("commondir")) {
                // Resolved: git writes `../..`, and the parent of such a path is no folder of the repository.
                Ok(c) => {
                    let p = git_dir.join(c.trim());
                    p.canonicalize().unwrap_or(p)
                }
                Err(_) => git_dir.clone(),
            };
            return Some(Checkout { top: d.to_owned(), git_dir, common });
        }
    }
    None
}

/// The top of the linked worktree of the repository `common` that holds `dir`.
pub(crate) fn linked_worktree(dir: &str, common: &Path) -> Option<String> {
    let c = checkout(dir).filter(|c| !path::same_file(&c.git_dir, &c.common) && path::same_file(&c.common, common))?;
    c.top.to_str().map(str::to_owned)
}

/// The places of a call made in `cwd`, by a subagent when `agent`.
pub fn places(cwd: &str, agent: bool, env: Env<'_>) -> Places {
    let set = |name: &str| env(name).filter(|v| !v.is_empty());
    let home = set("HOME").unwrap_or_else(|| "/nonexistent".to_owned());
    let home = path::norm(&home, "/");
    let state = set("ORCHESTRATE_STATE_DIR").unwrap_or_else(|| format!("{home}/.claude/orchestrate"));
    let split =
        |v: Option<String>| v.map_or_else(Vec::new, |v| v.split(':').filter(|p| !p.is_empty()).map(str::to_owned).collect::<Vec<_>>());
    let below_home = |p: String| match p.strip_prefix('~') {
        Some(rest) if rest.is_empty() || rest.starts_with('/') => format!("{home}{rest}"),
        _ => p,
    };

    let here = checkout(cwd);
    let linked = here.as_ref().filter(|c| !path::same_file(&c.git_dir, &c.common));
    let root = set("WAAAGH_LANE_ROOT").map(|r| path::norm(&r, cwd));
    let lane = root.clone().or_else(|| linked.and_then(|c| c.top.to_str().map(str::to_owned)));

    let mut allowed = vec![path::norm(&state, cwd)];
    let temps = env("WAAAGH_LANE_TEMP").unwrap_or_else(|| format!("/tmp:/private/tmp:/var/folders:{}", set("TMPDIR").unwrap_or_default()));
    allowed.extend(split(Some(temps)).into_iter().chain(split(set("WAAAGH_LANE_ALLOW"))).map(|p| path::norm(&below_home(p), cwd)));

    let mut forbidden = split(set("WAAAGH_LANE_FORBID"));
    forbidden.extend(std::fs::read_to_string(format!("{state}/lane-forbidden")).unwrap_or_default().lines().map(str::to_owned));
    let mut forbidden: Vec<String> =
        forbidden.into_iter().map(below_home).filter(|p| p.starts_with('/')).map(|p| path::norm(&p, "/")).filter(|p| p != "/").collect();
    // The orchestrator's own call is bound by none of them.
    let on_forbidden =
        lane.as_ref().and_then(|l| path::real(l)).is_some_and(|l| forbidden.iter().filter_map(|f| path::real(f)).any(|f| f == l));
    if !agent && (lane.is_none() || on_forbidden) {
        forbidden.clear();
    }

    let common_dir = here.as_ref().map(|c| c.common.clone());
    let main = common_dir.as_deref().and_then(Path::parent).and_then(Path::to_str).map(str::to_owned);
    let (lanes, all_read) = live_lanes(main.as_deref(), &state, &home);
    // One that cannot be read counts.
    let row = |l: &String| {
        let l = [Some(l.clone()), path::real(l)];
        !all_read || lanes.iter().any(|r| l.iter().flatten().any(|l| path::inside(l, r) || path::inside(r, l)))
    };
    let known_lane = lane.as_ref().is_some_and(|l| agent || root.is_some() || row(l));
    let mut p = Places {
        tmpdir: set("TMPDIR"),
        lane,
        common_dir,
        known_lane,
        agent,
        lanes,
        forbidden,
        allowed,
        records: Some(format!("{}/lane-safety", path::norm(&state, cwd))),
        cdpath: set("CDPATH").is_some(),
        siblings: set("WAAAGH_OWNER_SIBLING_WORKTREES").as_deref() == Some("allow"),
        home,
        ..Places::default()
    };
    p.protect([set("ANDROID_HOME"), set("ANDROID_SDK_ROOT")].into_iter().flatten().chain(split(set("WAAAGH_PROTECTED_PATHS"))));
    p
}

/// The worktrees with a live row in a `lanes.tsv` under the state root, as written and resolved, and
/// whether every such file could be read.
fn live_lanes(main: Option<&str>, state: &str, home: &str) -> (Vec<String>, bool) {
    let mut files = vec![PathBuf::from(state).join("lanes.tsv")];
    if let Ok(dirs) = std::fs::read_dir(state) {
        files.extend(dirs.flatten().map(|d| d.path().join("lanes.tsv")));
    }
    let live = |row: &str| {
        let cols: Vec<&str> = row.trim_end_matches('\r').split('\t').collect();
        if row.starts_with('#') || cols.len() < 2 || cols.get(5).is_some_and(|s| matches!(*s, "done" | "merged" | "closed" | "abandoned")) {
            return None;
        }
        let at = cols.first().copied().unwrap_or_default();
        let at = match (at.strip_prefix('~'), main) {
            (Some(rest), _) if rest.is_empty() || rest.starts_with('/') => format!("{home}{rest}"),
            _ if at.starts_with('/') => at.to_owned(),
            (_, Some(m)) => format!("{m}/{at}"),
            _ => return None,
        };
        Some(path::norm(&at, "/"))
    };
    let mut out = Vec::new();
    let mut all_read = true;
    for f in &files {
        match std::fs::read(f) {
            Ok(text) => {
                for at in String::from_utf8_lossy(&text).lines().filter_map(live) {
                    out.extend(path::real(&at).filter(|r| *r != at));
                    out.push(at);
                }
            }
            Err(e) => all_read &= !f.exists() || e.kind() == std::io::ErrorKind::NotFound,
        }
    }
    (out, all_read)
}
