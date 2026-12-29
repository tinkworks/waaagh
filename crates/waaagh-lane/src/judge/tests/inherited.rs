//! What a command has from around it: the input of `xargs` or of a loop, the stdin, output and variables
//! of the script it is in, and the configuration of git.

use super::{Who, World};
use crate::judge::Verdict;

const ALL: &[Who] = &[Who::Owner, Who::Lane, Who::Agent];

/// Rows that a lane and a subagent are refused, by the rule.
#[track_caller]
fn refused(w: &World, rows: &[(&str, &str)]) {
    let rows: Vec<(&str, String)> = rows.iter().map(|(cmd, rule)| (*cmd, format!("deny {rule}"))).collect();
    let rows: Vec<(&str, &str)> = rows.iter().map(|(cmd, want)| (*cmd, want.as_str())).collect();
    w.check_all(Who::Lane, &rows);
    w.check_all(Who::Agent, &rows);
}

#[track_caller]
fn passes(w: &World, who: &[Who], cmds: &[&str]) {
    let rows: Vec<(&str, &str)> = cmds.iter().map(|c| (*c, "pass")).collect();
    for who in who {
        w.check_all(*who, &rows);
    }
}

#[test]
fn git_in_a_tree_the_input_names_is_refused() {
    let w = World::new();
    refused(
        &w,
        &[
            ("cat l | xargs -I{} git -C {} reset --hard", "ls-xargs-git"),
            ("cat l | xargs -I{} git --work-tree={} checkout -- .", "ls-xargs-git"),
            ("cat l | xargs -I{} env GIT_WORK_TREE={} git reset --hard", "ls-xargs-git"),
            ("while read -r d; do git -C \"$d\" reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\" && git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\" && cd sub && git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\"; pushd sub; popd; git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do git -C \"$d\" stash; done < l", "ls-xargs-git"),
            ("cat l | xargs -I{} git -C {} branch -D old", "ls-xargs-git"),
            ("cat l | xargs -I{} git -C {} push --force", "ls-xargs-git"),
            ("cat l | xargs -I{} git -C {} push --force-with-lease", "ls-xargs-git"),
            ("cat l | xargs -I{} git -C {} push -uf origin x", "ls-xargs-git"),
            ("cat l | xargs -I{} git -C {} branch -Dq old", "ls-xargs-git"),
            // Each of these is still in the listed folder.
            ("while read -r d; do cd \"$d\"; (cd /tmp; ls); git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\"; top=$(cd .. && pwd); git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\"; cd \"$(git rev-parse --show-toplevel)\"; git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\"; popd; git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\"; cd ./; git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\"; cd \"$PWD\"; git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do cd \"$d\"; cd sub; cd ..; git reset --hard; done < l", "ls-xargs-git"),
            ("while read -r d; do git -C \"$d\" apply --check --apply x.patch; done < l", "ls-xargs-git"),
        ],
    );
    passes(
        &w,
        ALL,
        &[
            "cat l | xargs -I{} git -C {} log -1",
            "while read -r d; do git -C \"$d\" stash list; done < l",
            "while read -r d; do git -C \"$d\" clean -n; done < l",
            "while read -r d; do git -C \"$d\" apply --check ../x.patch; done < l",
            "while read -r d; do git -C \"$d\" worktree list; done < l",
            "while read -r d; do git -C \"$d\" reset --soft HEAD~1; done < l",
            "while read -r f; do git add \"$f\"; done < l",
            // It is back where it was.
            "while read -r d; do cd \"$d\"; git log -1; cd -; done < l; git pull",
            "while read -r d; do cd \"$d\"; git log -1; cd ..; done < l; git pull",
            "while read -r d; do cd \"$d\"; git log -1; cd \"$ROOT\"; done < l; git pull",
            "while read -r d; do pushd \"$d\"; git log -1; popd; done < l; git pull",
        ],
    );
}

/// The owner's loops over their repositories need no question, unless work can be lost.
#[test]
fn the_owner_is_asked_about_a_loop_that_loses_work() {
    let w = World::new();
    for sub in [
        "switch -c x",
        "rebase origin/main",
        "merge origin/main",
        "worktree add ../y",
        "checkout FETCH_HEAD",
        "pull -q",
        "stash",
        "reset",
        "rm --cached x",
        "push",
    ] {
        w.check(Who::Owner, &format!("while read -r d; do git -C \"$d\" {sub}; done < l"), "pass");
    }
    for sub in ["push -q --force-with-lease", "sparse-checkout set .github"] {
        w.check(Who::Owner, &format!("while read -r d; do git -C \"$d\" {sub}; done < l"), "pass");
    }
    for sub in [
        "reset --hard",
        "checkout -- .",
        "checkout -qf main",
        "restore .",
        "stash drop",
        "worktree remove x",
        "rebase --abort",
        "branch -D x",
        "push -f",
        "switch -C main x",
    ] {
        w.check(Who::Owner, &format!("while read -r d; do git -C \"$d\" {sub}; done < l"), "ask ls-xargs-git");
    }
}

#[test]
fn code_made_of_the_input_is_refused_when_it_may_do_more_than_read() {
    let w = World::new();
    refused(
        &w,
        &[
            ("cat l | xargs python3 -c", "ls-xargs-code"),
            ("cat l | xargs -I{} node -e '{}'", "ls-xargs-code"),
            ("cat l | xargs -I{} python3 -c 'import os; os.remove(\"{}\")'", "ls-xargs-code"),
            ("cat l | xargs -I{} perl -e 'unlink \"{}\"'", "ls-xargs-code"),
            ("cat l | xargs -I{} ruby -e 'File.delete(\"{}\")'", "ls-xargs-code"),
            ("cat l | xargs sudo", "ls-xargs-code"),
            ("cat l | xargs env A=1", "ls-xargs-code"),
        ],
    );
    passes(
        &w,
        ALL,
        &[
            "cat l | xargs -I{} python3 -c 'print(open(\"{}\").read())'",
            "cat l | xargs -I{} python3 -c 'import json; print(json.load(open(\"{}\")))'",
            "cat l | xargs command -v",
            "cat l | xargs -n1 python3 -m json.tool",
        ],
    );
}

#[test]
fn a_write_to_what_the_input_names_is_refused_in_a_lane() {
    let w = World::new();
    refused(
        &w,
        &[
            ("cat l | xargs -I{} curl -o {} https://x.test/a", "ls-xargs-write"),
            ("cat l | xargs -I{} wget -O{} https://x.test/a", "ls-xargs-write"),
            ("cat l | xargs -I{} sort a -o {}", "ls-xargs-write"),
            ("cat l | xargs -I{} cp a {}", "ls-xargs-write"),
            ("cat l | xargs -I{} tar -C {} -xf a.tar", "ls-xargs-tar"),
            ("cat l | xargs -I{} tar xfC a.tar {}", "ls-xargs-tar"),
        ],
    );
    passes(
        &w,
        ALL,
        &[
            "cat l | xargs -I{} cp {} build",
            "cat l | xargs -I{} curl -o build/{} https://x.test/{}",
            "cat l | xargs -I{} tar tf {}",
            "cat l | xargs -I{} rsync -R {} build/",
            "cat l | xargs -I{} rsync -a {} build/ --exclude .git",
        ],
    );
    // Where it writes is judged as ever.
    refused(
        &w,
        &[
            ("cat l | xargs -I{} rsync {} @/out/", "ls-write-outside"),
            ("cat l | xargs -I{} rsync -a {} ~/.ssh/", "ls-write-outside"),
            ("cat l | xargs -I{} rsync {} @/main/", "ls-forbidden"),
            ("cat l | xargs -I{} rsync --delete {} build/", "ls-xargs-delete"),
            ("cat l | xargs -I{} rsync -a src/ {} -v", "ls-xargs-delete"),
            ("cat l | xargs -I{} rsync -a src/ {} --exclude=.git", "ls-xargs-delete"),
            ("cat l | xargs -I{} rsync -a src/ {}/ --exclude node_modules", "ls-xargs-delete"),
            ("cat l | xargs -I{} rsync -a src/ {} --chmod u+w", "ls-xargs-delete"),
            ("cat l | xargs -I{} rsync -a --backup-dir={} src/ build/", "ls-xargs-delete"),
            ("cat l | xargs -I{} rsync -a --log-file {} src/ build/", "ls-xargs-delete"),
        ],
    );
    // No new question for the owner.
    passes(&w, &[Who::Owner], &["cat l | xargs -I{} curl -o {} https://x.test/a", "cat l | xargs -I{} sort a -o {}"]);
}

#[test]
fn an_alias_is_what_it_stands_for() {
    let w = World::new();
    let config = "[alias]\n\tst = status\n\twipe = !rm -rf ~\n\tzap = \"!git clean -fdx ../out\"\n[alias \"zed\"]\n\tcommand = !rm -rf ~\n";
    std::fs::write(w.dir.join("main/.git/config"), config).expect("config");
    for who in ALL {
        w.check_all(
            *who,
            &[
                ("git st", "pass"),
                ("git -c alias.x='!echo hi' x", "pass"),
                // git never takes an alias for a name of its own.
                ("git -c alias.status='!rm -rf ~' status", "pass"),
                ("git wipe", "deny ls-protected"),
                ("git -c alias.x='!rm -rf ~' x", "deny ls-protected"),
                ("git config alias.y '!rm -rf ~' && git y", "deny ls-protected"),
                // The form of git 2.54.
                ("git -c alias.x.command='!rm -rf ~' x", "deny ls-protected"),
                ("git config alias.y.command '!rm -rf ~' && git y", "deny ls-protected"),
                ("git zed", "deny ls-protected"),
                // What the alias runs has the settings of its command.
                ("git -c alias.wipe2='!rm -rf ~' -c alias.x='!git wipe2 && echo ok' x", "deny ls-protected"),
                ("git -c alias.y='!echo hi' -c alias.x='!git y' x", "pass"),
            ],
        );
    }
    refused(
        &w,
        &[
            ("git --config-env=alias.x=V x", "ls-git-alias-env"),
            ("git -c include.path=x y", "ls-git-alias-env"),
            ("git -c core.worktree=@/home -c alias.x='!git clean -fdx' x", "ls-git-alias-dir"),
            ("git -c core.worktree=@/home -c alias.x='!rm -rf *' x", "ls-git-alias-dir"),
            ("GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.x GIT_CONFIG_VALUE_0='!rm -rf ~' git x", "ls-git-alias-env"),
        ],
    );
}

#[test]
fn a_repository_whose_work_tree_is_elsewhere_is_judged_there() {
    let w = World::new();
    let repo = w.dir.join("wt/sub/r/.git");
    std::fs::create_dir_all(repo.join("objects")).expect("dir");
    std::fs::create_dir_all(repo.join("refs")).expect("dir");
    std::fs::write(repo.join("HEAD"), "ref: refs/heads/main\n").expect("HEAD");
    std::fs::write(repo.join("config"), format!("[core]\n\tworktree = {}/home\n", w.root)).expect("config");
    for cmd in ["git -C sub/r clean -fdx", "cd sub/r && git clean -fdx"] {
        for who in ALL {
            assert!(matches!(w.judge(*who, "wt", cmd), Verdict::Deny(_)), "{cmd}");
        }
    }
    refused(&w, &[("git -C sub/r -c alias.x='!rm -rf *' x", "ls-git-alias-dir")]);
    std::fs::write(repo.join("config"), "[core]\n\tbare = false\n").expect("config");
    passes(&w, ALL, &["git -C sub/r clean -fdx", "cd sub/r && git reset --hard"]);
}

/// A script has the stdin, the hidden output and the variables of the command that runs it.
#[test]
fn a_script_has_what_its_command_has() {
    let w = World::new();
    refused(
        &w,
        &[
            ("bash -c 'bash' <<'E'\nrm -rf ~\nE", "ls-protected"),
            ("bash -c 'rm -rf @/out/x' 2>/dev/null", "ls-delete-outside"),
            ("GIT_WORK_TREE=@/main sh -c 'git reset --hard'", "ls-forbidden"),
        ],
    );
    for cmd in ["exec >/dev/null 2>&1; rm -rf sub", "bash -c 'rm -rf sub' >/dev/null 2>&1"] {
        w.check(Who::Owner, cmd, "ask ls-silenced");
    }
    passes(&w, ALL, &["bash -c 'cat' <<'E'\nrm -rf ~\nE", "exec 9>/dev/null; rm -f sub/x", "(exec >/dev/null 2>&1; ls); rm -f sub/x"]);
}

#[test]
fn eval_takes_the_settings_a_tool_prints_and_no_command_it_runs() {
    let w = World::new();
    passes(
        &w,
        ALL,
        &[
            "eval \"$(/opt/homebrew/bin/brew shellenv)\"",
            "eval \"$(ssh-agent -s)\"",
            "eval \"$(ssh-agent -t 3600 -s)\"",
            "eval \"$(mise activate zsh)\"",
            "eval \"$(opam env)\"",
        ],
    );
    refused(
        &w,
        &[
            ("eval \"$(ssh-agent ./x)\"", "ls-eval-subst"),
            ("eval \"$(mise exec -- ./x)\"", "ls-eval-subst"),
            ("eval \"$(brew list)\"", "ls-eval-subst"),
        ],
    );
}

#[test]
fn watch_runs_its_words_and_not_its_options() {
    let w = World::new();
    for who in ALL {
        w.check_all(
            *who,
            &[
                ("watch -h", "pass"),
                ("watch -n 5 ls", "pass"),
                ("watch -n5 -d ls", "pass"),
                ("watch -n 5 'rm -rf ~'", "deny ls-protected"),
                ("watch --interval 5 rm -rf ~", "deny ls-protected"),
            ],
        );
    }
    refused(&w, &[("watch --frob ls", "ls-wrap-opt"), ("watch -s @/out ls", "ls-write-outside")]);
}

/// In `sh`, `((` opens two subshells and `[[` is a command.
#[test]
fn a_plain_shell_reads_no_arithmetic() {
    let w = World::new();
    refused(&w, &[("sh -c '((/bin/r? -rf x))'", "ls-cmd-expansion")]);
    passes(&w, ALL, &["bash -c 'echo $((1+1))'", "sh -c '[ -e /a ] || ls /b*'"]);
}
