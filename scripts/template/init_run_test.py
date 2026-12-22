#!/usr/bin/env python3
"""Runs init.py on small throwaway repositories: whose files it may touch, that a second run changes
nothing, and that a run stopped at any step can be repeated. Run by init.test.sh."""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

INIT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "init.py")
# No GIT_DIR from a hook, and nothing from the host's git config.
ENV = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
ENV.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", PYTHONDONTWRITEBYTECODE="1")
ARGS = ("--name", "acme", "--bin", "ac", "--repo", "you/acme-tools", "--no-cargo", "--license", "fsl")

OLD_README = "# rust-build\n\n## License\n\nMIT, see [LICENSE](LICENSE).\n\n### Fonts\n\nOFL.\n\n## End\n\nrb serve\n"
TEMPLATE = {
    "Cargo.toml": '[workspace]\nmembers = ["crates/*"]\n\n[workspace.package]\nlicense = "MIT"\n',
    "LICENSE": "ours, MIT\n",
    "LICENSE-FSL.md": "ours, FSL\n",
    "README.md": OLD_README,
    "CONTRIBUTING.md": "By contributing you agree that your contribution is licensed under MIT, as in\nthe [README](README.md#license).\n",
    "crates/rb-core/Cargo.toml": '[package]\nname = "rb-core"\nlicense.workspace = true\n',
    "crates/rb-core/LICENSE": ("link", "../../LICENSE"),
    "crates/rb-core/src/lib.rs": "//! rb-core\n",
    "fuzz/Cargo.toml": '[package]\nname = "rb-fuzz"\nlicense = "MIT"\n',
}
VENDORED = {
    "vendor/x/Cargo.toml": '[package]\nname = "x"\nlicense = "MIT"\n',
    "vendor/x/LICENSE": "theirs: the rb-tree authors\n",
    "vendor/x/src/rb_tree.c": "rb_insert();\n",
    "vendor/x/sub/LICENSE": ("link", "../LICENSE"),
    # Not in a folder named vendor: its own license file says it is someone else's.
    "crates/theirs/Cargo.toml": '[package]\nname = "theirs"\nlicense = "MIT"\n',
    "crates/theirs/LICENSE-MIT": "theirs, MIT\n",
    "crates/theirs/src/lib.rs": "// rb-tree\n",
}

# Runs init.py and ends the process, as a kill would, before the STOP-th call that writes. Exit 9: stopped there; otherwise the run got to its end.
STOPPER = """
import builtins, os, subprocess, sys
sys.path.insert(0, os.path.dirname(sys.argv[1]))
import init
stop, count = int(sys.argv[2]), 0
def wrap(fn, writes=lambda *a: True):
    def call(*a, **k):
        global count
        if not writes(*a):
            return fn(*a, **k)
        count += 1
        if count == stop:
            os._exit(9)
        return fn(*a, **k)
    return call
for name in ("replace", "rename", "unlink", "remove", "rmdir", "makedirs", "symlink"):
    setattr(os, name, wrap(getattr(os, name)))
builtins.open = wrap(open, lambda _p, mode="r", *_: "w" in mode)
subprocess.run = wrap(subprocess.run, lambda cmd, *_: cmd[1] in ("rm", "update-index", "reset"))
sys.argv = [sys.argv[1], *sys.argv[3:]]
init.main()
print("steps", count)
"""


class Run(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="waaagh-test-init-")
        self.addCleanup(tmp.cleanup)
        self.tmp = tmp.name

    def git(self, dir_, *args):
        who = ("-c", "user.name=t", "-c", "user.email=t@example.invalid")
        return subprocess.run(["git", *who, *args], cwd=dir_, env=ENV, check=True, text=True, capture_output=True).stdout

    def commit(self, dir_):
        self.git(dir_, "add", "-A")
        self.git(dir_, "commit", "-qm", "x")

    def repo(self, *trees, name="r"):
        dir_ = os.path.join(self.tmp, name)
        os.mkdir(dir_)
        self.git(dir_, "init", "-q")
        for tree in trees:
            for path, text in tree.items():
                self.write(dir_, path, text)
        self.commit(dir_)
        return dir_

    def write(self, dir_, path, text):
        full = os.path.join(dir_, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        if isinstance(text, tuple):
            if os.path.lexists(full):
                os.remove(full)
            os.symlink(text[1], full)
        else:
            with open(full, "w", encoding="utf-8", newline="") as fh:
                fh.write(text)

    def files(self, dir_):
        """Every file and link outside .git, with its content: {path: text or ("link", target)}."""
        out = {}
        for top, dirs, names in os.walk(dir_):
            dirs[:] = [d for d in dirs if d != ".git"]
            for n in names:
                full = os.path.join(top, n)
                if os.path.islink(full):
                    out[os.path.relpath(full, dir_)] = ("link", os.readlink(full))
                else:
                    with open(full, encoding="utf-8", newline="") as fh:
                        out[os.path.relpath(full, dir_)] = fh.read()
        return out

    def init(self, dir_, *args, ok=True):
        p = subprocess.run([sys.executable, INIT, *(args or ARGS)], cwd=dir_, env=ENV, text=True, capture_output=True, check=False)
        if ok is not None:
            self.assertEqual(p.returncode == 0, ok, p.stdout + p.stderr)
        return p.stdout + p.stderr

    def test_the_projects_own_files_are_renamed_and_relicensed(self):
        r = self.repo(TEMPLATE)
        self.init(r, *ARGS, "--strict")
        got = self.files(r)
        self.assertNotIn("LICENSE", got)
        self.assertNotIn("crates/acme-core/LICENSE", got)
        self.assertEqual(got["LICENSE-FSL.md"], "ours, FSL\n")
        self.assertEqual(got["crates/acme-core/src/lib.rs"], "//! acme-core\n")
        for f in ("Cargo.toml", "fuzz/Cargo.toml"):
            self.assertIn('license = "FSL-1.1-ALv2"\n', got[f])
        self.assertIn("licensed under FSL-1.1-ALv2, as in\n", got["CONTRIBUTING.md"])
        # Only the license paragraph changes: a subsection stays, with the blank line before it.
        self.assertRegex(got["README.md"], r"\(LICENSE-FSL\.md\)[^#]*[^\n]\n\n### Fonts\n\nOFL\.\n\n## End\n\nac serve\n$")

    def test_vendored_code_and_nested_packages_stay_as_they_are(self):
        r = self.repo(TEMPLATE, VENDORED)
        out = self.init(r, *ARGS, "--strict")
        got = self.files(r)
        self.assertEqual({p: got.get(p) for p in VENDORED}, VENDORED)
        self.assertIn("Left alone", out)
        self.assertIn("crates/theirs/", out)

    def test_vendored_code_moves_with_the_crate_around_it(self):
        inner = {"crates/rb-core/vendor/y/LICENSE": "rb-tree\n", "crates/rb-core/vendor/y/rb_tree.c": "rb_insert();\n"}
        r = self.repo(TEMPLATE, inner)
        self.init(r)
        got = self.files(r)
        for path, text in inner.items():
            self.assertEqual(got[path.replace("rb-core", "acme-core")], text)

    def test_a_nested_license_file_is_never_edited_whatever_its_case(self):
        r = self.repo(TEMPLATE, {"lib/c/license.txt": "the rb-tree authors\n"})
        self.init(r)
        self.assertEqual(self.files(r)["lib/c/license.txt"], "the rb-tree authors\n")

    def test_a_manifest_with_another_license_is_reported_not_rewritten(self):
        other = {"tools/y/Cargo.toml": '[package]\nname = "y"\nlicense = "Zlib"\n'}
        r = self.repo(TEMPLATE, other)
        self.assertIn("tools/y/Cargo.toml: license Zlib", self.init(r, *ARGS, "--strict", ok=False))
        self.assertEqual(self.files(r)["tools/y/Cargo.toml"], other["tools/y/Cargo.toml"])

    def test_refusals_come_before_the_first_write(self):
        cases = {
            "someone else's link would dangle": {"vendor/z/LICENSE": ("link", "../../LICENSE")},
            "someone else's folder has a template name": {"vendor/rb-tree/LICENSE": "theirs\n"},
            "a path to move to is taken": {"crates/acme-core/src/lib.rs": "mine\n"},
            "two files would get names that differ only by case": {"docs/rust-build.md": "a\n", "docs/rb-tools.MD": "b\n"},
            "the license to keep is a link to the one removed": {"LICENSE-FSL.md": ("link", "LICENSE")},
        }
        for n, (why, extra) in enumerate(cases.items()):
            with self.subTest(why):
                r = self.repo(TEMPLATE, extra, name=f"r{n}")
                before = self.files(r)
                self.init(r, ok=False)
                self.assertEqual(self.files(r), before)
                self.assertEqual(self.git(r, "status", "--porcelain"), "")

    def test_a_second_run_changes_nothing(self):
        r = self.repo(TEMPLATE, VENDORED)
        self.init(r)
        self.commit(r)
        # Written since: it names the template on purpose.
        self.write(r, "docs/origin.md", "From tinkworks/rust-build; its crate rb-tokens is not here.\n")
        self.commit(r)
        before = self.files(r)
        self.assertIn("init: 0 files edited, 0 paths moved\n", self.init(r))
        self.assertEqual(self.files(r), before)
        self.assertEqual(self.git(r, "status", "--porcelain"), "")
        self.assertIn("already renamed", self.init(r, "--name", "other", "--repo", "you/other", ok=False))

    def test_the_license_text_wrapped_another_way_is_not_an_edit(self):
        r = self.repo(TEMPLATE)
        self.init(r)
        for f in ("README.md", "CONTRIBUTING.md"):
            text = self.files(r)[f].replace("(LICENSE-FSL.md)\n", "(LICENSE-FSL.md) ").replace("as in\nthe", "as\nin the")
            self.write(r, f, text)
        self.commit(r)
        self.assertIn("init: 0 files edited", self.init(r))
        self.assertEqual(self.git(r, "status", "--porcelain"), "")

    def test_uncommitted_changes_are_refused_and_kept(self):
        r = self.repo(TEMPLATE, VENDORED)
        for f in ("LICENSE", "README.md", "vendor/x/LICENSE", "untracked.txt"):
            with self.subTest(f):
                self.write(r, f, "mine\n")
                before = self.files(r)
                self.assertIn("has changes", self.init(r, ok=False))
                self.assertEqual(self.files(r), before)
                self.git(r, "reset", "-q", "--hard")
                self.git(r, "clean", "-qfd")

    def test_a_change_git_was_told_to_hide_is_refused_and_kept(self):
        for n, flag in enumerate(("--assume-unchanged", "--skip-worktree")):
            with self.subTest(flag):
                r = self.repo(TEMPLATE, name=f"r{n}")
                self.git(r, "update-index", flag, "LICENSE")
                self.write(r, "LICENSE", "mine\n")
                self.assertIn("LICENSE", self.init(r, ok=False))
                self.assertEqual(self.files(r)["LICENSE"], "mine\n")

    def steps(self, dir_):
        out = subprocess.run([sys.executable, "-c", STOPPER, INIT, "0", *ARGS], cwd=dir_, env=ENV, check=True, text=True, capture_output=True).stdout
        return int(out.split()[-1])

    def stopped(self, dir_, stop):
        cmd = [sys.executable, "-c", STOPPER, INIT, str(stop), *ARGS]
        p = subprocess.run(cmd, cwd=dir_, env=ENV, text=True, capture_output=True, check=False)
        self.assertIn(p.returncode, (0, 9), p.stdout + p.stderr)
        return p.returncode == 9

    def small(self):
        """Few files, one of each kind, as every step costs several processes: (copy, state after a run)."""
        some = ("Cargo.toml", "LICENSE", "LICENSE-FSL.md", "crates/rb-core/LICENSE", "crates/rb-core/src/lib.rs")
        ignore = {".gitignore": "/rb-notes/\n", "crates/rb-core/.gitignore": "local/\n", "conf.txt": "theirs\n"}
        base = self.repo({p: TEMPLATE[p] for p in some}, {"vendor/x/LICENSE": "theirs\n"}, ignore, name="base")
        # An edit git was told to hide, in a file no run touches.
        self.git(base, "update-index", "--assume-unchanged", "conf.txt")
        self.write(base, "conf.txt", "mine\n")

        def copy(name):
            return shutil.copytree(base, os.path.join(self.tmp, name), symlinks=True)

        done = copy("done")
        self.init(done)
        return copy, self.state(done)

    def state(self, r):
        return self.files(r), self.git(r, "status", "--porcelain")

    def test_a_run_stopped_at_any_step_can_be_repeated_and_keeps_what_you_wrote_since(self):
        copy, want = self.small()
        # Ignored by the rules as the stopped run left them, or not, depending on the step.
        yours = {f: "written after the stop\n" for f in ("acme-notes/a.txt", "crates/acme-core/local/n.txt", "crates/rb-core/local/n.txt")}
        stop = 1
        while self.stopped(r := copy(f"stop{stop}"), stop):
            with self.subTest(stop=stop):
                for path, text in yours.items():
                    self.write(r, path, text)
                self.assertIn("acme-notes/a.txt", self.init(r, ok=False))
                got = self.files(r)
                self.assertEqual({p: got.get(p) for p in yours}, yours)
                self.assertEqual(got["conf.txt"], "mine\n")
                # Everything else is as before the first run; without your files it goes through.
                self.assertEqual(got["crates/rb-core/src/lib.rs"], "//! rb-core\n")
                for path in yours:
                    os.remove(os.path.join(r, path))
                self.init(r)
                self.assertEqual(self.state(r), want)
            stop += 1
        self.assertGreater(stop, 15)

    def test_an_undo_stopped_at_any_step_can_be_repeated(self):
        copy, want = self.small()
        last = self.steps(copy("count"))
        for stop in range(1, 25):
            r = copy(f"undo{stop}")
            self.assertTrue(self.stopped(r, last))
            with self.subTest(stop=stop):
                self.assertTrue(self.stopped(r, stop))
                self.init(r)
                self.assertEqual(self.state(r), want)

    def test_content_that_only_the_index_has_is_refused_and_kept(self):
        copy, _ = self.small()
        r = copy("staged")
        self.assertTrue(self.stopped(r, 9))
        left = self.files(r)["Cargo.toml"]
        self.write(r, "Cargo.toml", "mine\n")
        self.git(r, "add", "Cargo.toml")
        self.write(r, "Cargo.toml", left)
        self.assertIn("Cargo.toml", self.init(r, ok=False))
        self.assertEqual(self.git(r, "show", ":Cargo.toml"), "mine\n")

    def test_an_absolute_link_to_the_removed_license_goes_with_it(self):
        r = self.repo(TEMPLATE, {"docs/L": ("link", os.path.join(self.tmp, "r", "LICENSE"))})
        self.init(r)
        self.assertNotIn("docs/L", self.files(r))

    def test_a_failed_relock_is_retried_and_nothing_else_is(self):
        # A `cargo` that fails until the file `up` is there, and writes down that it ran.
        bin_ = os.path.join(self.tmp, "bin")
        self.write(bin_, "cargo", f'#!/bin/sh\necho "$1" >>{self.tmp}/calls\n[ "$1" = fmt ] || [ -e {self.tmp}/up ]\n')
        os.chmod(os.path.join(bin_, "cargo"), 0o755)
        env = {**ENV, "PATH": f"{bin_}:{ENV['PATH']}"}
        r = self.repo(TEMPLATE, {"Cargo.lock": "version = 4\n"})
        args = [a for a in ARGS if a != "--no-cargo"] + ["--strict"]

        def run():
            return subprocess.run([sys.executable, INIT, *args], cwd=r, env=env, capture_output=True, check=False).returncode

        self.assertEqual(run(), 1)
        self.write(r, "README.md", "mine, written after the failure\n")
        before = self.files(r)
        self.assertEqual(run(), 1)
        self.write(self.tmp, "up", "")
        self.assertEqual(run(), 0)
        self.assertEqual(self.files(r), before)
        self.assertEqual(self.files(self.tmp)["calls"], "update\nfmt\n" * 3)
        self.assertEqual(run(), 1, "done: a changed tree is refused again")

    def test_a_change_made_after_the_stop_is_refused_and_kept(self):
        r = self.repo(TEMPLATE)
        self.assertTrue(self.stopped(r, 9))
        self.write(r, "README.md", "mine\n")
        before = self.files(r)
        self.assertIn("README.md", self.init(r, ok=False))
        self.assertEqual(self.files(r), before)
        # As the message says: moved away, the run goes through.
        os.remove(os.path.join(r, "README.md"))
        self.init(r)
        self.assertIn("LICENSE-FSL.md", self.files(r)["README.md"])

    def test_a_dry_run_writes_nothing_and_says_what_a_run_does(self):
        r = self.repo(TEMPLATE, VENDORED)
        before = self.files(r)
        out = self.init(r, *ARGS, "--dry-run")
        self.assertEqual(self.files(r), before)
        for line in ("remove LICENSE", "remove crates/rb-core/LICENSE", "edit README.md"):
            self.assertIn(line + "\n", out)
        self.assertNotIn("vendor/x/LICENSE\n", out)


if __name__ == "__main__":
    unittest.main()
