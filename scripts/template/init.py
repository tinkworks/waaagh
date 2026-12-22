#!/usr/bin/env python3
"""Rename this template to your project: crate prefix, binary, repository and owner.

    scripts/template/init.py --name acme [--bin acme] --repo you/acme-tools [--dry-run] [--strict]
        [--no-cargo] [--license fsl]
    scripts/template/init.py --filter --name acme [--bin acme] --repo you/acme-tools < in > out

--name is the crate prefix (rb-core -> acme-core, rb_core:: -> acme_core::, RB_* -> ACME_*).
--bin is the CLI binary and its package (rb -> acme; default: --name). --repo is owner/name on
GitHub (tinkworks/rust-build, the image, the Homebrew tap, CODEOWNERS, the advisory link).

Rewrites every tracked text file and renames tracked paths (crates/rb-core -> crates/acme-core,
apps/rb -> apps/acme), then lists anything that still names the template. Refuses a dirty tree, so
`git diff` shows exactly what it did; --dry-run only reports; --strict fails (exit 1) if anything
still names the template or a re-lock fails; --no-cargo skips the re-lock and rustfmt (no toolchain
or network: a rename check only). --license picks the project's license: `fsl`
(FSL-1.1-ALv2, the template's, and the only one); it sets the `license` of the manifests that had the
root's, removes the other license file at the root and the links to it, and rewrites the README's
License section and CONTRIBUTING's line (omitted: left as it is). It writes .template.toml (the
template, the names, the tree it copied) for update.sh; --filter only renames stdin to stdout,
which is how update.sh --patch maps a template diff onto the project. Then follow docs/template.md.

Someone else's code stays as it is, and is listed: a folder below the root with a license file of
its own (a file, not a link), and vendor/, third_party/, third-party/ and node_modules/.

Running it again changes nothing: once .template.toml is there, nothing is renamed. A run that
stopped halfway is repeated with the same command: it first takes back what that run wrote, and only
that; if you changed one of those files since, it refuses and undoes nothing. Every other file stays
as it is. If only the re-lock was left, it does only that.
"""
import argparse
import base64
import hashlib
import json
import os
import re
import secrets
import shutil
import subprocess
import sys

OLD_OWNER, OLD_REPO, OLD_PREFIX, OLD_BIN = "kaeawc", "rust-build", "rb", "rb"
# Lockfiles get the crate-prefix rule only: hashes in them can hold a bare "rb".
LOCKFILES = ("Cargo.lock", "bun.lock")
# The template machinery itself: it names the template on purpose and is never rewritten.
TEMPLATE_FILE = ".template.toml"
# strip.py and its tests are not among them: they name the tree's paths and get renamed with it.
OWN = (
    "scripts/template/init.py",
    "scripts/template/check.sh",
    "scripts/template/update.sh",
    "docs/template.md",
    ".github/workflows/template.yml",
    ".claude/skills/dogfood/",
    ".claude/skills/new-tool/",
    "scripts/template/new-tool-check.sh",
    TEMPLATE_FILE,
)
# Text that names the template's owner on purpose and stays: links to outside evidence, the
# repo-rules tool and the waaagh App broker action (docs/template.md says when to delete its workflow).
KEEP = re.compile(r"kaeawc/(golang-build|simee|auto-mobile|waaagh|repo-rules)\b|~/kaeawc/")


# --license: the SPDX expression, the license files it keeps, and the README's License section.
LICENSES = {
    "fsl": (
        "FSL-1.1-ALv2",
        ("LICENSE-FSL.md",),
        "Licensed under the [Functional Source License, Version 1.1, ALv2 Future License](LICENSE-FSL.md) "
        "(FSL-1.1-ALv2): the source is available, you may use it for anything except a competing service, and "
        "each version becomes Apache-2.0 two years after its release. Unless you explicitly state otherwise, any "
        "contribution intentionally submitted for inclusion in this project by you is licensed the same way.",
    ),
}
LICENSE_FILES = ("LICENSE", "LICENSE-MIT", "LICENSE-APACHE", "LICENSE-FSL.md")
MANIFEST_LICENSE = re.compile(r'(?m)^license = "([^"]*)"(?=\r?$)')
# Up to the next heading: a subsection (fonts, vendored code) is the project's own text.
README_LICENSE = re.compile(r"(?ms)^## License\n\n.*?(?=^#+ |\Z)")
CONTRIBUTING_LICENSE = re.compile(
    r"By contributing you agree that your contribution is (?:dual )?licensed under [^,]+,\s+as in\s+"
    r"the \[README\]\(README\.md#license\)\."
)


# Whose code a folder holds: see "Someone else's code" above. A name in capitals marks the folder; one
# in small letters can be a page about licenses, so only the file itself is left alone.
VENDOR_DIRS = ("vendor", "third_party", "third-party", "node_modules")
LICENSE_NAME = re.compile(r"(?:LICEN[CS]E|COPYING|UNLICENSE)(?:[-._].*)?")
LICENSE_NAME_ANY_CASE = re.compile(rf"{LICENSE_NAME.pattern}|(?i:licen[cs]e|copying|unlicense)(?:\.(?:md|txt))?")
LINK = "120000"  # git's mode for a symbolic link


def git(*args, capture=True, stdin=None):
    return subprocess.run(["git", *args], check=True, text=True, capture_output=capture, input=stdin).stdout


def tracked():
    """{path: git's mode} of every tracked file."""
    out = {}
    for entry in git("ls-files", "-sz").split("\0"):
        info, _, path = entry.partition("\t")
        if path:
            out[path] = info.split()[0]
    return out


def others_folders(files):
    """The outermost folders that hold someone else's code, each with a "/" at the end."""
    found = set()
    for f, mode in files.items():
        *dirs, name = f.split("/")
        for i, d in enumerate(dirs):
            if d in VENDOR_DIRS:
                found.add("/".join(dirs[: i + 1]) + "/")
        if dirs and mode != LINK and LICENSE_NAME.fullmatch(name):
            found.add("/".join(dirs) + "/")
    return tuple(sorted(d for d in found if not any(d != o and d.startswith(o) for o in found)))


def link_target(path, files):
    """The path a tracked link ends at, also when nothing is there (any more)."""
    for _ in range(40):
        if files.get(path) != LINK or not os.path.lexists(path):
            break
        if os.path.islink(path):
            to = os.readlink(path)
        else:  # a checkout with core.symlinks=false
            with open(path, encoding="utf-8") as fh:
                to = fh.read()
        path = os.path.normpath(os.path.join(os.path.dirname(path), to))
        if os.path.isabs(path):
            real = os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path))
            path = os.path.relpath(real) if real.startswith(os.getcwd() + os.sep) else real
    return path


def digest(path):
    """What is at `path`, for comparing; None if nothing is."""
    if not os.path.lexists(path):
        return None
    if os.path.islink(path):
        raw = b"link " + os.fsencode(os.readlink(path))
    elif os.path.isfile(path):
        with open(path, "rb") as fh:
            raw = b"file " + fh.read()
    else:
        raw = b"other"
    return hashlib.sha256(raw).hexdigest()


def write_file(path, raw, tmp, mode=None):
    """Replace `path` in one step, so a stopped run leaves the old content or the new."""
    with open(tmp, "wb") as fh:
        fh.write(raw)
    if mode is not None:
        os.chmod(tmp, mode)
    elif os.path.exists(path):
        shutil.copymode(path, tmp)
    os.replace(tmp, path)


def save(path):
    """What `restore` needs to make the file or link at `path` again."""
    if os.path.islink(path):
        return {"link": os.readlink(path)}
    with open(path, "rb") as fh:
        return {"raw": base64.b64encode(fh.read()).decode(), "mode": os.stat(path).st_mode & 0o7777}


def restore(path, saved, tmp):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    if "link" in saved:
        os.symlink(saved["link"], tmp)
        os.replace(tmp, path)
    else:
        write_file(path, base64.b64decode(saved["raw"]), tmp, saved["mode"])


def remove_empty(d):
    while d and os.path.isdir(d) and not os.listdir(d):
        os.rmdir(d)
        d = os.path.dirname(d)


def move(moves):
    """`git mv` for every {old: new}, with one git call for the index instead of one per file."""
    index = []
    for entry in git("ls-files", "-sz").split("\0"):
        info, _, path = entry.partition("\t")
        if path in moves:
            none = "0" * len(info.split()[1])
            index += [f"0 {none}\t{path}", f"{info}\t{moves[path]}"]
    for old, new in moves.items():
        os.makedirs(os.path.dirname(new) or ".", exist_ok=True)
        os.rename(old, new)
    git("update-index", "-z", "--index-info", stdin="".join(f"{e}\0" for e in index))
    # Directories the moves emptied (symlinked license files leave none behind).
    for old in moves:
        remove_empty(os.path.dirname(old))


def head_entries(paths):
    """{path: "mode sha", or None where HEAD has no such file}, for `paths`."""
    found = {}
    for entry in git("ls-tree", "-rz", "HEAD").split("\0"):
        info, _, path = entry.partition("\t")
        if path in paths:
            mode, _kind, sha = info.split()
            found[path] = f"{mode} {sha}"
    return {p: found.get(p) for p in paths}


class Journal:
    """A file in git's own folder that lasts as long as a run does. For each path the run touches it
    holds what was there and the digests the run may leave there, so the next run can tell a stopped
    run's work from yours, and take back that and nothing else."""

    def __init__(self):
        self.path = git("rev-parse", "--git-path", "template-init.json").strip()
        # Beside the files, to replace them in one step; no file of yours has this name.
        self.tmp = f".template-init-{secrets.token_hex(8)}.tmp"

    def write(self, states, before):
        """`states`: {path: digests the run may leave}, `before`: {path: save()} of those that exist."""
        data = {"tmp": self.tmp, "states": states, "before": before, "head": head_entries(states)}
        self._write(data)

    def only_cargo_left(self):
        self._write({"head": git("rev-parse", "HEAD").strip()})

    def _write(self, data):
        write_file(self.path, json.dumps(data).encode(), f"{self.path}.tmp")

    def remove(self):
        if os.path.exists(self.path):
            os.remove(self.path)

    def undo(self):
        """Take back what a stopped run wrote. Exits, with nothing undone, if one of its files changed.
        True: that run had only cargo's part left, so there is nothing to undo."""
        if not os.path.exists(self.path):
            return False
        with open(self.path, encoding="utf-8") as fh:
            data = json.load(fh)
        if "states" not in data:
            if data["head"] == git("rev-parse", "HEAD").strip() and set(dirty()) - {TEMPLATE_FILE}:
                return True
            self.remove()
            return False
        states, before = data["states"], data["before"]
        if head_entries(states) != data["head"]:
            # What the run wrote was committed, or another commit checked out: not ours to take back.
            if dirty():
                sys.exit(
                    "init: an earlier run stopped halfway, and HEAD has other versions of its files since.\n"
                    "Go back to the commit it ran on, or commit what is there, then run this again."
                )
            self.remove()
            return False
        yours = sorted({p for p in states if digest(p) not in (None, *states[p])} | set(staged_only(states, data["head"])))
        if yours:
            sys.exit(
                f"init: an earlier run stopped halfway, and these changed since: {', '.join(yours)}\n"
                "Nothing was undone. Move your versions out of the project (`git restore --staged` what you staged),\n"
                "run this again, then put your changes back."
            )
        if os.path.lexists(data["tmp"]):
            os.remove(data["tmp"])
        for p, saved in before.items():
            if digest(p) != states[p][0]:
                restore(p, saved, data["tmp"])
        for p in states:
            if p not in before and os.path.lexists(p):
                os.remove(p)
                remove_empty(os.path.dirname(p))
        # The index entries of these paths, and of no other.
        none = "0" * len(git("rev-parse", "HEAD").strip())
        entries = [f"{e}\t{p}" if e else f"0 {none}\t{p}" for p, e in data["head"].items()]
        git("update-index", "-z", "--index-info", stdin="".join(f"{e}\0" for e in entries))
        print("init: undid an earlier run that stopped halfway")
        self.remove()
        return False


def staged_only(paths, head):
    """Those of `paths` whose staged content is neither in HEAD nor in the file: only the index has it."""
    known = {e.split()[1] for e in head.values() if e}
    unstaged = set(git("diff", "--name-only", "--no-renames", "-z").split("\0"))
    out = []
    for entry in git("ls-files", "-sz").split("\0"):
        info, _, path = entry.partition("\t")
        if path in paths and path in unstaged and info.split()[1] not in known:
            out.append(path)
    return out


def dirty():
    """Every path git calls changed, untracked files one by one."""
    out = git("status", "--porcelain", "-z", "--no-renames", "--untracked-files=all")
    return [e[3:] for e in out.split("\0") if e]


def rules(name, bin_, owner, repo):
    upper = name.upper()
    # (pattern, replacement) in order; each pattern matches only the template's own names.
    return [
        (re.compile(rf"\b{OLD_OWNER}/{OLD_REPO}\b"), f"{owner}/{repo}"),
        (re.compile(rf"\b{OLD_OWNER}/homebrew-tap\b"), f"{owner}/homebrew-tap"),
        (re.compile(rf"\b{OLD_OWNER}/tap/"), f"{owner}/tap/"),
        (re.compile(rf"@{OLD_OWNER}\b"), f"@{owner}"),
        (re.compile(rf"\bcom\.{OLD_OWNER}\."), f"com.{owner.lower()}."),
        # Other kaeawc/<repo> links point at outside evidence and stay.
        (re.compile(rf"(?<![\w-]){OLD_REPO}(?![\w])"), repo),
        # rb-core, rb_core, rb-test-, rb_job: the crate and identifier prefix. (Safe in lockfile
        # hashes too: base64 has no "-" or "_".)
        (re.compile(rf"(?<![\w.-]){OLD_PREFIX}([-_])(?=[\w\"'{{<$%*])"), rf"{name}\1"),
        (re.compile(rf"(?<![\w.]){OLD_PREFIX.upper()}_(?=[A-Z0-9])"), f"{upper}_"),
        (re.compile(rf"\bCARGO_BIN_EXE_{OLD_BIN}\b"), f"CARGO_BIN_EXE_{bin_}"),
        # The metrics prefix ("rb" -> rb_http_requests_total) follows the crate prefix, as the
        # metric names in tests and docs do.
        (re.compile(rf'(?<=Metrics::new\("){OLD_PREFIX}(?=")'), name),
        (re.compile(rf'(?<=with_prefix\("){OLD_PREFIX}(?=")'), name),
    ]


# The bare binary name: `rb serve`, apps/rb, name = "rb", rb::e2e. Not `.rb` (Ruby files) and not
# Python's open(path, "rb").
BARE = re.compile(rf"(?<![\w.$-])(?<!,\")(?<!, \")(?<!,')(?<!, '){OLD_BIN}(?![\w-])")


def rewrite(text, path, table, bin_):
    for pat, rep in table:
        text = pat.sub(rep, text)
    if not path.endswith(LOCKFILES):
        text = BARE.sub(bin_, text)
    return text


def filter_diff(text, table, bin_):
    """Rename a template diff for this project, file by file: a file of the template machinery
    (OWN) keeps the template's names, as init.py left it."""
    out, own = [], False
    for line in text.splitlines(keepends=True):
        m = re.match(r"diff --git a/(\S+) b/", line)
        if m:
            own = m.group(1).startswith(OWN)
        out.append(line if own else rewrite(line, "", table, bin_))
    return "".join(out)


def new_path(path, name, bin_, repo):
    parts = []
    for p in path.split("/"):
        if p == OLD_BIN:
            p = bin_
        elif re.match(rf"{OLD_PREFIX}[-_][a-z0-9]", p):
            p = name + p[len(OLD_PREFIX):]
        p = p.replace(OLD_REPO, repo)
        parts.append(p)
    return "/".join(parts)


def wrap(text, width=100):
    lines, line = [], ""
    for word in text.split():
        if line and len(line) + 1 + len(word) > width:
            lines.append(line)
            line = word
        else:
            line = f"{line} {word}" if line else word
    return "\n".join([*lines, line]) + "\n"


def check_license(choice):
    """Exits, before anything is written, if the files `choice` keeps aren't in the tree."""
    missing = [f for f in LICENSES[choice][1] if not os.path.isfile(f)]
    if missing:
        sys.exit(f"init: --license {choice} needs {', '.join(missing)}; take it from the template")


def same_text(text, part):
    """Whether `text` says `part`, wrapped in whatever way."""
    return " ".join(part.split()) in " ".join(text.split())


def plan_license(choice, files, others, read, edit):
    """Switch the project to one of LICENSES: edits through `read` and `edit`, and returns
    (paths to remove, problems)."""
    spdx, keep, section = LICENSES[choice]
    problems = []
    # A manifest that says something else than the root's isn't this choice's to change.
    root = MANIFEST_LICENSE.search(read("Cargo.toml") or "")
    ours = {root.group(1) if root else spdx, spdx}
    for f in files:
        if os.path.basename(f) != "Cargo.toml" or f.startswith(others) or files[f] == LINK:
            continue
        text = read(f)
        found = MANIFEST_LICENSE.search(text or "")
        if found and found.group(1) not in ours:
            problems.append(f"{f}: license {found.group(1)} isn't the root's; edit it by hand if it is yours")
        elif found:
            edit(f, MANIFEST_LICENSE.sub(f'license = "{spdx}"', text))
    for f, pat, new in (
        ("README.md", README_LICENSE, f"## License\n\n{wrap(section)}"),
        ("CONTRIBUTING.md", CONTRIBUTING_LICENSE,
         f"By contributing you agree that your contribution is licensed under {spdx}, as in\nthe [README](README.md#license)."),
    ):
        text = read(f)
        if text is None:
            continue
        old = pat.search(text)
        if not old:
            problems.append(f"{f}: no license text to rewrite; edit it by hand")
        elif not same_text(old.group(), new):
            gap = "\n" if f == "README.md" and old.end() < len(text) else ""
            edit(f, text[: old.start()] + new + gap + text[old.end():])
    # The other license file, at the root only, and every link that ends at it.
    drop = [f for f in LICENSE_FILES if f in files and f not in keep]
    gone = set(LICENSE_FILES) - set(keep)
    for f in keep:
        if link_target(f, files) in gone:
            sys.exit(f"init: {f} is a link to {link_target(f, files)}, which --license {choice} removes; make it a file first")
    links = [f for f in files if files[f] == LINK and f not in drop and link_target(f, files) in gone]
    theirs = [f for f in links if f.startswith(others)]
    if theirs:
        sys.exit(f"init: {', '.join(theirs)}: links to a license file that --license {choice} removes; put a copy there first")
    return drop + links, problems


def recorded_names():
    """(name, bin, repo) in .template.toml, or None: the project isn't renamed yet."""
    if not os.path.isfile(TEMPLATE_FILE):
        return None
    with open(TEMPLATE_FILE, encoding="utf-8") as fh:
        found = dict(re.findall(r'(?m)^(name|bin|repo) = "(.*)"$', fh.read()))
    return tuple(found.get(k) for k in ("name", "bin", "repo"))


def cargo():
    """Re-lock and format after a rename; False if a re-lock failed. Safe to repeat."""
    ok = True
    # Renamed packages move in Cargo.lock's order, and the binary's package keeps its old name
    # there (lockfiles get no bare-name rule): re-lock the workspace members, nothing else.
    # From the root, so fuzz/ doesn't switch to its nightly toolchain for this.
    for d in (".", "desktop", "fuzz"):
        manifest = os.path.join(d, "Cargo.toml")
        if os.path.isfile(os.path.join(d, "Cargo.lock")):
            cmd = ["cargo", "update", "--workspace", "--quiet", "--manifest-path", manifest]
            if subprocess.run(cmd, check=False).returncode:
                print(f"init: re-lock failed: run `{' '.join(cmd)}`", file=sys.stderr)
                ok = False
    # Renames change line lengths: restore rustfmt's layout. rustfmt directly for desktop/ and
    # fuzz/ (their own workspaces), as CI's fmt job does, so nothing is fetched.
    subprocess.run(["cargo", "fmt", "--all"], check=False)
    extra = [f for f in git("ls-files", "desktop/src", "fuzz/fuzz_targets").split() if f.endswith(".rs")]
    if extra:
        subprocess.run(["rustfmt", "--edition", "2024", *extra], check=False)
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--name", required=True, help="crate prefix, e.g. acme")
    ap.add_argument("--bin", help="CLI binary (default: --name)")
    ap.add_argument("--repo", required=True, help="owner/name on GitHub")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--strict", action="store_true", help="exit 1 if anything still names the template")
    ap.add_argument("--no-cargo", action="store_true", help="skip the Cargo.lock re-lock and rustfmt")
    ap.add_argument("--license", choices=sorted(LICENSES), help="fsl (FSL-1.1-ALv2, the template's); omitted: unchanged")
    ap.add_argument("--filter", action="store_true", help="rename stdin to stdout (update.sh --patch) and exit")
    a = ap.parse_args()
    bin_ = a.bin or a.name
    ident = re.compile(r"[a-z][a-z0-9]*")
    for flag, v in (("--name", a.name), ("--bin", bin_)):
        if not ident.fullmatch(v):
            sys.exit(f"init: {flag} {v!r}: lowercase letters and digits, starting with a letter")
    if not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9._-]+", a.repo):
        sys.exit(f"init: --repo {a.repo!r}: want owner/name")
    owner, repo = a.repo.split("/")
    table = rules(a.name, bin_, owner, repo)
    if a.filter:
        sys.stdout.write(filter_diff(sys.stdin.read(), table, bin_))
        return
    os.chdir(git("rev-parse", "--show-toplevel").strip())
    journal = Journal()
    if a.dry_run and os.path.exists(journal.path):
        sys.exit("init: an earlier run stopped halfway; run it again without --dry-run first")
    relock = False
    if not a.dry_run:
        relock = journal.undo()
        changes = [] if relock else dirty()
        if changes:
            more = f" and {len(changes) - 10} more" if len(changes) > 10 else ""
            sys.exit(f"init: the working tree has changes; commit or stash them first: {', '.join(changes[:10])}{more}")
    if a.license:
        check_license(a.license)
    recorded = recorded_names()
    if recorded and recorded != (a.name, bin_, a.repo):
        sys.exit(f"init: {TEMPLATE_FILE} says this project is already renamed: --name, --bin and --repo {' '.join(map(str, recorded))}")

    if relock:
        done = a.no_cargo or cargo()
        if done:
            journal.remove()
        print("init: finished an earlier run" if done else "init: run this again to retry the re-lock")
        if a.strict and (not done or leftovers(others_folders(tracked()))):
            sys.exit(1)
        return

    # The whole plan first: what refuses, refuses before the first write.
    # The template's tree as it was copied: update.sh finds the template commit with this tree.
    tree = git("rev-parse", "HEAD^{tree}").strip()
    files = tracked()
    others = others_folders(files)
    edits = {}  # path: new text

    def read(f):
        """The text of a file as planned so far; None if it isn't a text file here."""
        if f in edits:
            return edits[f]
        if not os.path.isfile(f) or os.path.islink(f):
            return None
        with open(f, "rb") as fh:
            raw = fh.read()
        try:
            return None if b"\0" in raw[:8192] else raw.decode()
        except UnicodeDecodeError:
            return None

    def edit(f, text):
        if text != read(f):
            edits[f] = text

    moves = {}
    if not recorded:
        for f, mode in files.items():
            if f.startswith(others):
                # It moves with a folder of ours around it, and is renamed nowhere inside.
                folder = next(o for o in others if f.startswith(o))
                ours = os.path.dirname(folder[:-1])
                inside = os.path.dirname(f)[len(ours):]
                if new_path(inside, a.name, bin_, repo) != inside:
                    sys.exit(f"init: {os.path.dirname(f)}/ is someone else's code under a name this rename changes; add it after the rename")
                if new_path(ours, a.name, bin_, repo) != ours:
                    moves[f] = new_path(ours, a.name, bin_, repo) + f[len(ours):]
                continue
            nested_license = "/" in f and LICENSE_NAME_ANY_CASE.fullmatch(os.path.basename(f))
            if mode != LINK and not nested_license and not f.startswith(OWN):
                text = read(f)
                if text is not None:
                    edit(f, rewrite(text, f, table, bin_))
            if new_path(f, a.name, bin_, repo) != f:
                moves[f] = new_path(f, a.name, bin_, repo)
    drop, problems = plan_license(a.license, files, others, read, edit) if a.license else ([], [])
    for f in drop:
        moves.pop(f, None)
        edits.pop(f, None)
    # Two names that differ only by case are one file on macOS and Windows.
    folded = [new.casefold() for new in moves.values()]
    taken = {new for new in moves.values() if os.path.lexists(new) or folded.count(new.casefold()) > 1}
    if taken:
        sys.exit(f"init: can't move onto a path that exists, or two files onto one: {', '.join(sorted(taken))}")
    modules = sorted(f for f in moves if files[f] == "160000")
    if modules:
        sys.exit(f"init: can't rename a submodule: {', '.join(modules)}; `git mv` it first")
    changed, removed = len(edits), len(drop)

    if a.dry_run:
        for f in edits:
            print(f"edit {f}")
        for old, new in sorted(moves.items()):
            print(f"move {old} -> {new}")
        for f in drop:
            print(f"remove {f}")
    elif edits or moves or drop:
        # `git status` doesn't show a change to a file with one of these two marks.
        marked = {e[2:] for e in git("ls-files", "-vz").split("\0") if e and (e[0].islower() or e[0] == "S")}
        hidden = sorted(marked & {*edits, *moves, *drop})
        if hidden:
            sys.exit(f"init: git ignores changes to {', '.join(hidden)} (assume-unchanged or skip-worktree); undo that first")
        origin = (
            "# Where this project came from, for scripts/template/update.sh (docs/template.md,\n"
            '# "Updating from the template"). update.sh turns `tree` into the template commit it\n'
            "# matches; `update.sh --mark` moves `commit` forward as you take the template's changes.\n"
            f'template = "{OLD_OWNER}/{OLD_REPO}"\n'
            f'name = "{a.name}"\n'
            f'bin = "{bin_}"\n'
            f'repo = "{owner}/{repo}"\n'
            f'tree = "{tree}"\n'
        ).encode()
        states = {f: [digest(f)] for f in {*edits, *moves, *drop}}
        for f, text in edits.items():
            states[f].append(hashlib.sha256(b"file " + text.encode()).hexdigest())
        for f in drop:
            states[f].append(None)
        for old, new in moves.items():
            states[new] = [states[old][-1], None]
            states[old].append(None)
        if not recorded:
            states[TEMPLATE_FILE] = [hashlib.sha256(b"file " + origin).hexdigest()]
        journal.write(states, {f: save(f) for f in {*edits, *moves, *drop}})
        for f, text in edits.items():
            write_file(f, text.encode(), journal.tmp)
        if drop:
            git("rm", "-q", "-f", "--", *drop)
        move(moves)
        if not recorded:
            write_file(TEMPLATE_FILE, origin, journal.tmp)
        relock = not recorded and bool(edits or moves) and not a.no_cargo and bool(shutil.which("cargo"))
        if relock:
            journal.only_cargo_left()
        else:
            journal.remove()
    failed = bool(problems)
    for p in problems:
        print(f"init: license: {p}", file=sys.stderr)
    if relock:
        if cargo():
            journal.remove()
        else:
            print("init: or run this again to retry", file=sys.stderr)
            failed = True
    print(
        f"init: {changed} files edited, {len(moves)} paths moved"
        + (f", {removed} license files removed" if removed else "")
        + (" (dry run)" if a.dry_run else "")
    )
    if others and (a.license or not recorded):
        print(f"Left alone, someone else's code: {' '.join(others)}")
    if a.dry_run:
        return
    left = leftovers(others)
    if left:
        print("Still naming the template (check each, then edit or keep):")
        print(left)
        failed = True
    if failed and a.strict:
        sys.exit(1)
    print("Next: docs/template.md (settings, secrets, what to strip).")


LEFT_PATTERN = rf"{OLD_REPO}|{OLD_OWNER}|\b{OLD_PREFIX}[-_][a-z]|\bRB_[A-Z]"
LEFT = re.compile(LEFT_PATTERN, re.IGNORECASE)


def leftovers(others):
    out = subprocess.run(
        ["git", "grep", "-nIi", "-E", LEFT_PATTERN, "--", ".", *(f":(exclude,literal){o}" for o in (*OWN, *others))],
        text=True, capture_output=True, check=False,
    ).stdout
    # A line keeps its outside links, but anything else on it that names the template is reported.
    return "\n".join(l for l in out.splitlines() if LEFT.search(KEEP.sub("", l.split(":", 2)[-1])))


if __name__ == "__main__":
    main()
