//! Paths as text and as the filesystem resolves them.

use std::path::{Path, PathBuf};

/// `path`, absolute or relative to `base`, with `.`, `..` and doubled slashes resolved as text.
pub fn norm(path: &str, base: &str) -> String {
    let joined = if path.starts_with('/') { path.to_owned() } else { format!("{base}/{path}") };
    let mut parts: Vec<&str> = Vec::new();
    for part in joined.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            p => parts.push(p),
        }
    }
    format!("/{}", parts.join("/"))
}

/// `path` is `root` or lies below it.
pub fn inside(path: &str, root: &str) -> bool {
    root == "/" || path.strip_prefix(root).is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
}

/// `path` lies strictly below `root`.
pub fn below(path: &str, root: &str) -> bool {
    path != root && inside(path, root)
}

/// [`inside`] without regard to case, for protected roots: macOS finds `~/.SSH` too.
pub fn inside_nocase(path: &str, root: &str) -> bool {
    inside(&path.to_lowercase(), &root.to_lowercase())
}

/// Where a write to `path` (absolute, normalized) lands: every symlink followed, the parts that do
/// not exist yet kept as text. `None` for a loop of links or a path that is not UTF-8.
pub fn real(path: &str) -> Option<String> {
    let mut at = PathBuf::from(path);
    for _ in 0..40 {
        if let Ok(p) = at.canonicalize() {
            return p.to_str().map(str::to_owned);
        }
        // A link to a missing file: a write creates its target.
        if let Ok(target) = at.read_link() {
            let base = real(at.parent()?.to_str()?)?;
            at = PathBuf::from(norm(target.to_str()?, &base));
            continue;
        }
        let parent = real(at.parent()?.to_str()?)?;
        return Some(norm(at.file_name()?.to_str()?, &parent));
    }
    None
}

/// The entry a deletion of `path` removes: its directory resolved, its own name kept, since removing
/// a link leaves the target.
pub fn entry(path: &str) -> Option<String> {
    if path == "/" {
        return Some("/".to_owned());
    }
    let p = Path::new(path);
    Some(norm(p.file_name()?.to_str()?, &real(p.parent()?.to_str()?)?))
}

/// `path` as the system reads it from the directory `base`: a `..` leaves the directory its left side
/// really is, so after a symlink it is not what the text says. Links elsewhere are kept.
pub fn walk(path: &str, base: &str) -> Option<String> {
    let mut at = if path.starts_with('/') { "/".to_owned() } else { real(base)? };
    for part in path.split('/') {
        match part {
            "" | "." => {}
            ".." => at = norm("..", &real(&at)?),
            p => at = norm(p, &at),
        }
    }
    Some(at)
}

/// `a` and `b` are the same file, however they are spelled.
pub fn same_file(a: &Path, b: &Path) -> bool {
    matches!((a.canonicalize(), b.canonicalize()), (Ok(x), Ok(y)) if x == y)
}

#[cfg(test)]
mod tests {
    use super::*;
    use waaagh_testkit::Scratch;

    #[test]
    fn dots_are_resolved_as_text() {
        assert_eq!(norm("a/./b/../c//d", "/x/y"), "/x/y/a/c/d");
        assert_eq!(norm("/../../a", "/x"), "/a");
        assert_eq!(norm("..", "/"), "/");
    }

    #[test]
    fn a_name_that_starts_alike_is_not_inside() {
        assert!(inside("/a/b", "/a/b") && inside("/a/b/c", "/a/b") && inside("/a", "/"));
        assert!(!inside("/a/bc", "/a/b") && !below("/a/b", "/a/b"));
        assert!(inside_nocase("/U/x/.SSH/k", "/u/x/.ssh"));
    }

    #[test]
    #[cfg(unix)]
    fn links_are_followed_to_what_a_write_reaches() {
        let s = Scratch::new("lane-real");
        let root = s.path().canonicalize().expect("scratch");
        let at = |p: &str| root.join(p).to_str().expect("utf-8").to_owned();
        std::fs::create_dir_all(root.join("keep")).expect("dir");
        std::os::unix::fs::symlink(root.join("keep"), root.join("dir-link")).expect("link");
        std::os::unix::fs::symlink("keep/new", root.join("dangling")).expect("link");
        std::os::unix::fs::symlink("loop", root.join("loop")).expect("link");
        assert_eq!(real(&at("dir-link/a/b")), Some(at("keep/a/b")));
        assert_eq!(real(&at("dangling")), Some(at("keep/new")));
        assert_eq!(real(&at("loop")), None);
        std::fs::create_dir_all(root.join("far/deep")).expect("dir");
        std::os::unix::fs::symlink(root.join("far/deep"), root.join("jump")).expect("link");
        assert_eq!(walk("jump/../x", &at("")), Some(at("far/x")));
        assert_eq!(walk("jump/x", &at("")), Some(at("jump/x")));
        assert_eq!(entry(&at("dir-link")), Some(at("dir-link")));
        assert_eq!(entry(&at("dir-link/x")), Some(at("keep/x")));
    }
}
