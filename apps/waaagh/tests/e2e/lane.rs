//! `waaagh lane`: the hook's answers, and the guard on the real sandbox (macOS only).

use serde_json::{Value, json};
use std::io::Write;
use std::path::Path;
use std::process::{Command, Output, Stdio};
use waaagh_testkit::Scratch;

/// A home, a repository with a linked worktree, and a temp dir.
fn world() -> (Scratch, String) {
    let dir = Scratch::new("e2e-lane");
    let root = dir.canonicalize().expect("scratch").to_str().expect("utf-8").to_owned();
    for d in ["home/.ssh", "home/notes", "main/.git/worktrees/wt", "wt/sub", "tmp/x", "state", "out"] {
        std::fs::create_dir_all(dir.join(d)).expect("dir");
    }
    std::fs::write(dir.join("main/.git/worktrees/wt/commondir"), "../..\n").expect("commondir");
    std::fs::write(dir.join("wt/.git"), format!("gitdir: {root}/main/.git/worktrees/wt\n")).expect(".git");
    for f in ["home/.ssh/key", "home/notes/n", "wt/sub/f", "tmp/x/f", "out/f", "main/f"] {
        std::fs::write(dir.join(f), "x").expect("file");
    }
    (dir, root)
}

fn waaagh(root: &str) -> Command {
    // Relative under Bazel, and this changes the directory.
    let mut c = Command::new(std::path::absolute(env!("CARGO_BIN_EXE_waaagh")).expect("the waaagh binary's path"));
    c.current_dir(Path::new(root).join("wt"))
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("HOME", format!("{root}/home"))
        .env("ORCHESTRATE_STATE_DIR", format!("{root}/state"))
        .env("WAAAGH_LANE_TEMP", format!("{root}/tmp"));
    c
}

fn hook(root: &str, payload: &Value) -> Output {
    let mut child =
        waaagh(root).args(["lane", "hook"]).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().expect("waaagh");
    child.stdin.take().expect("stdin").write_all(payload.to_string().as_bytes()).expect("payload");
    child.wait_with_output().expect("waaagh lane hook")
}

#[test]
fn the_hook_answers_in_claude_codes_shape() {
    let (_dir, root) = world();
    let bash = |cmd: &str| json!({"tool_name": "Bash", "cwd": format!("{root}/wt"), "tool_input": {"command": cmd, "timeout": 5}});
    let out = hook(&root, &bash("ls -la"));
    assert!(out.status.success() && out.stdout.is_empty(), "{out:?}");
    let out = hook(&root, &bash("rm -rf ~"));
    let v: Value = serde_json::from_slice(&out.stdout).expect("json");
    assert_eq!(v["hookSpecificOutput"]["permissionDecision"], "deny", "{v}");
    let out = hook(&root, &json!({"tool_name": "Bash"}));
    assert!(out.status.success() && out.stdout.is_empty(), "{out:?}");
    let out = hook(&root, &json!([]));
    assert!(!out.status.success(), "a payload that is not read must fail: the wrapper asks then");
    let log = std::fs::read_to_string(format!("{root}/state/lane-safety/decisions.tsv")).expect("log");
    assert_eq!(log.lines().map(|l| l.split('\t').nth(1).unwrap_or_default()).collect::<Vec<_>>(), ["allow", "deny"], "{log}");

    let out = hook(&root, &bash("rm -rf \"$X\""));
    let v: Value = serde_json::from_slice(&out.stdout).expect("json");
    let o = &v["hookSpecificOutput"];
    if cfg!(target_os = "macos") {
        assert_eq!(o["permissionDecision"], Value::Null, "{v}");
        assert_eq!(o["updatedInput"]["timeout"], 5, "{v}");
        assert!(o["updatedInput"]["command"].as_str().is_some_and(|c| c.ends_with("lane guard 'rm -rf \"$X\"'")), "{v}");
    } else {
        assert_eq!(o["permissionDecision"], "ask", "{v}");
    }
}

/// The owner sees one sentence; the command they said yes to runs once, in the calling shell.
#[test]
fn a_long_command_is_asked_about_in_one_line_and_runs_as_it_was() {
    let (dir, root) = world();
    let cmd = format!("cd {root}/wt/sub\nX='a  b'\nrm -rf {root}/out && echo \"$X\"\n# {}", "long ".repeat(30));
    let ask = |id: &str, cmd: &str| -> Value {
        let out = hook(
            &root,
            &json!({"tool_name": "Bash", "tool_use_id": id, "cwd": format!("{root}/wt"), "tool_input": {"command": cmd, "timeout": 5}}),
        );
        serde_json::from_slice(&out.stdout).unwrap_or_else(|e| panic!("{e}: {out:?}"))
    };
    let v = ask("toolu_1", &cmd);
    let o = &v["hookSpecificOutput"];
    assert_eq!((&o["permissionDecision"], &o["updatedInput"]["timeout"]), (&json!("ask"), &json!(5)), "{v}");
    let shown = o["updatedInput"]["command"].as_str().expect("command");
    let lines: Vec<&str> = shown.lines().collect();
    assert!(
        lines.len() == 2 && lines[0].starts_with("# Deletes ") && lines[0].contains("(1 file)") && lines[1].contains(" lane take "),
        "{shown}"
    );

    let run = || {
        Command::new("/bin/sh")
            .args(["-c", &format!("{shown}\npwd; echo \"$X\"")])
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .env("HOME", format!("{root}/home"))
            .env("ORCHESTRATE_STATE_DIR", format!("{root}/state"))
            .output()
            .expect("sh")
    };
    let out = run();
    assert_eq!(String::from_utf8_lossy(&out.stdout), format!("a  b\n{root}/wt/sub\na  b\n"), "{out:?}");
    assert!(!dir.join("out").exists());
    let again = run();
    assert!(String::from_utf8_lossy(&again.stderr).contains("nothing was run"), "{again:?}");

    let v = ask("toolu_2", &format!("rm -rf {root}/home/notes"));
    let shown = v["hookSpecificOutput"]["updatedInput"]["command"].as_str().unwrap_or_default().to_owned();
    assert!(shown.starts_with("# Deletes ~/notes (1 file)."), "{v}");
}

/// The question's facts are kept when it is asked; the answer comes from the session's log.
#[test]
fn a_read_answer_becomes_a_label_and_a_fast_one_does_not() {
    let (_dir, root) = world();
    let rows = [("toolu_no", 9, true), ("toolu_yes", 9, false), ("toolu_fast", 0, false)];
    let mut log = String::new();
    for (id, secs, refused) in rows {
        let cmd = format!("rm -rf {root}/home/notes");
        hook(&root, &json!({"tool_name": "Bash", "tool_use_id": id, "cwd": format!("{root}/wt"), "tool_input": {"command": cmd}}));
        let text = if refused { "The user doesn't want to proceed with this tool use." } else { "ok" };
        for line in [
            json!({"timestamp": "2026-12-27T09:00:00.000Z", "cwd": root, "message": {"content": [{"type": "tool_use", "name": "Bash", "id": id, "input": {"command": cmd}}]}}),
            json!({"timestamp": format!("2026-12-27T09:00:0{secs}.100Z"), "message": {"content": [{"type": "tool_result", "tool_use_id": id, "is_error": refused, "content": text}]}}),
        ] {
            log.push_str(&format!("{line}\n"));
        }
    }
    let logs = Path::new(&root).join("logs");
    std::fs::create_dir_all(&logs).expect("logs");
    std::fs::write(logs.join("s.jsonl"), log).expect("log");
    let kept = std::fs::read_to_string(format!("{root}/state/lane-safety/questions.jsonl")).expect("questions");
    assert!(kept.lines().count() == 3 && !kept.contains("notes"), "no text of the command: {kept}");
    // What the yes deleted is gone by now; the record must not show it.
    std::fs::remove_dir_all(format!("{root}/home/notes")).expect("remove");
    let out = waaagh(&root)
        .args(["lane", "alerts", "export", "--out", &format!("{root}/data"), "--logs", &format!("{root}/logs")])
        .output()
        .expect("export");
    assert!(out.status.success(), "{out:?}");
    let examples = std::fs::read_to_string(format!("{root}/data/examples.jsonl")).expect("examples");
    let rows: Vec<Value> = examples.lines().map(|l| serde_json::from_str(l).expect("json")).collect();
    let got: Vec<_> = rows
        .iter()
        .map(|r| (r["id"].as_str().unwrap_or_default(), r["label"].as_str().unwrap_or_default(), &r["record"]["exists"]))
        .collect();
    assert_eq!(got, [("toolu_no", "real", &json!(true)), ("toolu_yes", "false_alarm", &json!(true))], "{examples}");
}

#[cfg(target_os = "macos")]
#[test]
fn the_guard_deletes_only_in_the_worktree_and_temp_dirs() {
    let (dir, root) = world();
    let run = |cmd: &str| waaagh(&root).args(["lane", "guard", cmd]).output().expect("waaagh lane guard");
    let there = |f: &str| dir.join(f).exists();

    let out = run("rm -rf sub \"$HOME/../tmp/x\"; echo done; exit 3");
    assert_eq!((out.status.code(), String::from_utf8_lossy(&out.stdout).trim()), (Some(3), "done"), "{out:?}");
    assert!(!there("wt/sub") && !there("tmp/x"), "it deletes where it may");

    for cmd in [
        "rm -rf ~/.ssh ~/notes ../out ../main",
        "mv ~/.ssh ./s",
        "mv ../home ../h2",
        "find ~ ../out -type f -delete",
        "find ../out -type f -exec rm {} +",
        "ls -d ../out/* | xargs rm -f",
        "ln -s ../out l; rm -rf l/; rm -rf l/*",
        "zmodload zsh/files; zf_rm -rf ../out",
        "sh -c 'cd ..; rm -rf out home/.ssh'",
        "echo y > ~/.ssh/key; echo y > ~/.zshrc; tee ../main/f </dev/null",
        // The last one: it may take what is in the worktree, its `.git` file too, but not the worktree.
        "cd ..; rm -rf wt",
    ] {
        let out = run(cmd);
        for f in ["home/.ssh/key", "home/notes/n", "out/f", "main/f", "wt/.git"] {
            assert!(there(f) || (cmd.ends_with("rm -rf wt") && f == "wt/.git"), "{cmd} took {f}: {out:?}");
        }
        assert!(there("wt"), "{cmd}");
        assert_eq!(std::fs::read(dir.join("home/.ssh/key")).expect("key"), b"x", "{cmd}");
        assert_eq!(std::fs::read(dir.join("main/f")).expect("f"), b"x", "{cmd}");
        assert!(!there("home/.zshrc"), "{cmd}");
    }
    assert!(run("ps -p $$ >/dev/null").status.success(), "ps still works inside");
    assert!(run("echo y > ~/notes/n && cat ~/notes/n").status.success(), "a plain folder is written");
}
