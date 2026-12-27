//! `waaagh lane alerts`: the hook's questions, the owner's answers, and a model of them
//! (docs/alert-model.md).

use super::lane::{append, env, folder, home, utc};
use anyhow::{Context, bail, ensure};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use tot_core::record::Value;
use waaagh_alerts::advisor::Advisor;
use waaagh_alerts::dataset::{self, Answered, private, remember};
use waaagh_alerts::features::{Alert, Before, History, alert};
use waaagh_alerts::question::{self, Question, Read};
use waaagh_alerts::transcript::{self, Outcome};
use waaagh_alerts::{FALSE_ALARM, REAL};
use waaagh_lane::judge::{self, Finding, Places, Verdict};

#[derive(clap::Subcommand)]
pub(crate) enum Command {
    /// Write your past answers as a dataset for `tot train` and `tot holdout`, and tell the hook how often
    /// you said yes to each kind of question.
    Export {
        /// The dataset's directory, outside every repository.
        #[arg(long)]
        out: PathBuf,
        /// Claude Code's session logs [default: ~/.claude/projects].
        #[arg(long)]
        logs: Option<PathBuf>,
        /// Export the answers to the old, long questions instead. They were mostly not read: use them to
        /// replay rules and to find the refusals, never to train.
        #[arg(long)]
        older: bool,
    },
    /// Say whether a question was worth asking, when your yes or no does not: `real` or `false_alarm`.
    Mark {
        /// The call's id, as `alerts list` shows it, or `last`.
        id: String,
        #[arg(value_parser = [REAL, FALSE_ALARM])]
        label: String,
    },
    /// The last questions, with the model's score when there is a model.
    List {
        #[arg(long, default_value_t = 20)]
        last: usize,
    },
}

pub(crate) fn run(c: Command) -> anyhow::Result<()> {
    let home = home()?;
    let dir = folder(&home);
    match c {
        Command::Export { out, logs, older } => {
            let logs = logs.unwrap_or_else(|| Path::new(&home).join(".claude/projects"));
            export(&home, &dir, older, &out, &logs)
        }
        Command::Mark { id, label } => {
            let id = if id == "last" { questions(&dir).pop().context("no question is recorded yet")?.id } else { id };
            ensure!(!id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'), "{id:?} is not a call's id");
            append(&format!("{dir}/marks.tsv"), &format!("{}\t{id}\t{label}\n", now()), u64::MAX)?;
            println!("{id}: {label}");
            Ok(())
        }
        Command::List { last } => {
            let all = questions(&dir);
            println!("time\tid\tanswer\trule tool place\tlikely real\tmodel");
            for q in all.iter().skip(all.len().saturating_sub(last)) {
                let score = q.score.map_or_else(|| "-".to_owned(), |s| format!("{s:.3}"));
                println!("{}\t{}\t{}\t{}\t{score}\t{}", q.time, q.id, if q.asked { "asked" } else { "quiet" }, q.kind, q.model);
            }
            Ok(())
        }
    }
}

/// The recorded questions, oldest first. A line that cannot be read is skipped.
fn questions(dir: &str) -> Vec<Question> {
    let text = std::fs::read_to_string(format!("{dir}/questions.jsonl")).unwrap_or_default();
    text.lines().filter_map(|l| serde_json::from_str(l).ok()).collect()
}

fn now() -> String {
    utc(std::time::UNIX_EPOCH.elapsed().map_or(0, |d| d.as_secs()))
}

/// Records a question and what the model says of it; true: a model quieted it. In shadow, the default,
/// the question is asked whatever the model says; `WAAAGH_LANE_MODEL_MODE=quiet` lets a quiet one pass,
/// but for one in twenty. Nothing here can fail the hook: without an opinion the question is asked.
pub(super) fn consider(id: &str, command: &str, sentence: &str, findings: &[Finding], places: &Places) -> bool {
    let dir = folder(&places.home);
    let a = alert(command, findings, places, &read_history(&dir));
    let model = env("WAAAGH_LANE_MODEL").filter(|m| !m.is_empty()).unwrap_or_else(|| format!("{dir}/model.json"));
    let opinion = Path::new(&model).exists().then(|| Advisor::load(Path::new(&model), None).and_then(|m| m.opinion(&a, findings)));
    let (score, says, quiet) = match opinion {
        None => (None, "no model".to_owned(), false),
        Some(Ok(o)) => (Some(o.real), format!("{} {}", if o.quiet { "quiet" } else { "ask" }, o.because.join(",")), o.quiet),
        Some(Err(e)) => (None, format!("not read: {}", e.replace(['\t', '\n'], " ")), false),
    };
    // A question that is not recorded is asked: nobody could find a wrong silence later.
    let quiet = quiet && !id.is_empty() && env("WAAAGH_LANE_MODEL_MODE").as_deref() == Some("quiet");
    let asked = !quiet || question::still_asked(id);
    if id.is_empty() || env("WAAAGH_LANE_SAFETY_LOG").as_deref() == Some("off") {
        return !asked;
    }
    let time = now();
    let since = utc(std::time::UNIX_EPOCH.elapsed().map_or(0, |d| d.as_secs()).saturating_sub(600));
    let q = Question {
        id: id.to_owned(),
        form: question::FORM.to_owned(),
        chars: sentence.chars().count(),
        recent: questions(&dir).iter().rev().take_while(|q| q.time >= since).filter(|q| q.asked).count(),
        kind: a.kind,
        record: a.record,
        asked,
        chance: if quiet { question::STILL_ASKED } else { 1.0 },
        score,
        model: says,
        time,
    };
    // Never set aside: each line is an answer that cannot be had again.
    let kept = serde_json::to_string(&q).is_ok_and(|l| append(&format!("{dir}/questions.jsonl"), &format!("{l}\n"), u64::MAX).is_ok());
    !asked && kept
}

fn read_history(dir: &str) -> History {
    let text = std::fs::read_to_string(format!("{dir}/history.tsv")).unwrap_or_default();
    let row = |l: &str| {
        let mut c = l.split('\t');
        Some((c.next()?.to_owned(), Before { approved: c.next()?.parse().ok()?, refused: c.next()?.parse().ok()? }))
    };
    text.lines().filter_map(row).collect()
}

/// Every session log under `dir`.
fn logs_in(dir: &Path, out: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for e in std::fs::read_dir(dir)?.flatten() {
        let kind = e.file_type()?;
        if kind.is_dir() {
            logs_in(&e.path(), out)?;
        } else if kind.is_file() && e.path().extension().is_some_and(|x| x == "jsonl") {
            out.push(e.path());
        }
    }
    Ok(())
}

fn export(home: &str, dir: &str, older: bool, out: &Path, logs: &Path) -> anyhow::Result<()> {
    let mut files = Vec::new();
    logs_in(logs, &mut files).with_context(|| format!("session logs {}", logs.display()))?;
    let recorded = questions(dir);
    let ids: BTreeSet<String> = recorded.iter().map(|q| q.id.clone()).collect();
    // A resumed session's log repeats the calls of the first one.
    let mut calls: HashMap<String, transcript::Call> = HashMap::new();
    let mut unread = 0_usize;
    for f in &files {
        match std::fs::File::open(f).and_then(|f| transcript::calls(std::io::BufReader::new(f), &ids)) {
            Ok(found) => {
                for c in found {
                    // The copy that has the answer.
                    if calls.get(&c.id).is_none_or(|old| old.outcome == Outcome::Open) {
                        calls.insert(c.id.clone(), c);
                    }
                }
            }
            Err(_) => unread = unread.saturating_add(1),
        }
    }
    let marks: HashMap<String, bool> = std::fs::read_to_string(format!("{dir}/marks.tsv"))
        .unwrap_or_default()
        .lines()
        .filter_map(|l| {
            let mut c = l.split('\t').skip(1);
            Some((c.next()?.to_owned(), c.next()? == REAL))
        })
        .collect();
    let mut left: BTreeMap<&'static str, usize> = BTreeMap::new();
    let answers = if older { old_answers(home, &ids, &calls, &mut left) } else { read_answers(&recorded, &calls, &marks, &mut left) };

    let real = answers.iter().filter(|a| a.real).count();
    println!("{} session logs, {unread} not readable", files.len());
    println!("{} answers: {real} real, {} false alarms", answers.len(), answers.len().saturating_sub(real));
    for (why, n) in &left {
        println!("left out, {why}: {n}");
    }
    if answers.is_empty() {
        bail!("no answers to write");
    }
    let today = now();
    let name = if older { "shell-alerts-older" } else { "shell-alerts" };
    let id = dataset::write(out, name, &answers, today.get(..10).unwrap_or(&today)).map_err(anyhow::Error::msg)?;
    if !older {
        let mut history = History::new();
        for a in &answers {
            remember(&mut history, &a.alert.kind, a.real);
        }
        let rows: String = history.iter().map(|(k, b)| format!("{k}\t{}\t{}\n", b.approved, b.refused)).collect();
        private(&Path::new(dir).join("history.tsv"), rows.as_bytes())?;
    }
    println!("{}", json!({"dataset": out, "id": id}));
    Ok(())
}

/// The answers to recorded questions that can have been read, or that the owner marked.
fn read_answers(
    recorded: &[Question],
    calls: &HashMap<String, transcript::Call>,
    marks: &HashMap<String, bool>,
    left: &mut BTreeMap<&'static str, usize>,
) -> Vec<Answered> {
    let mut seen = HashSet::new();
    let mut answers = Vec::new();
    for q in recorded.iter().filter(|q| seen.insert(q.id.as_str())) {
        let call = calls.get(&q.id);
        let read = call.map_or(Read::Unknown, |c| question::read(q.chars, c));
        let (real, source) = match (marks.get(&q.id), call.map(|c| c.outcome)) {
            (Some(real), _) => (*real, "marked"),
            _ if !q.asked => {
                count(left, "quieted, so nobody answered");
                continue;
            }
            (None, None | Some(Outcome::Open)) => {
                count(left, "not answered");
                continue;
            }
            (None, Some(Outcome::Stopped | Outcome::Unclear)) => {
                count(left, "stopped or failed, not by you");
                continue;
            }
            (None, Some(_)) if read == Read::Unlikely => {
                count(left, "answered too fast to have been read");
                continue;
            }
            (None, Some(o)) => (o == Outcome::Refused, "answered"),
        };
        let mut meta = BTreeMap::from([
            ("form".to_owned(), q.form.clone()),
            ("chars".to_owned(), q.chars.to_string()),
            ("recent".to_owned(), q.recent.to_string()),
            ("chance".to_owned(), q.chance.to_string()),
            ("source".to_owned(), source.to_owned()),
            ("read".to_owned(), if source == "marked" { Read::Likely } else { read }.name().to_owned()),
        ]);
        if let Some(ms) = call.and_then(|c| c.answer_ms) {
            meta.insert("answer_ms".to_owned(), ms.to_string());
            meta.insert("answer_ms_kind".to_owned(), if real && source == "answered" { "exact" } else { "at_most" }.to_owned());
        }
        answers.push(Answered {
            id: q.id.clone(),
            time: q.time.clone(),
            alert: Alert { record: q.record.clone(), kind: q.kind.clone() },
            real,
            meta,
        });
    }
    answers
}

/// The answers to the old, long questions, yes and no alike, judged by today's rules.
fn old_answers(
    home: &str,
    recorded: &BTreeSet<String>,
    calls: &HashMap<String, transcript::Call>,
    left: &mut BTreeMap<&'static str, usize>,
) -> Vec<Answered> {
    let mut old: Vec<&transcript::Call> = calls.values().filter(|c| !recorded.contains(&c.id)).collect();
    old.sort_by(|a, b| (&a.time, &a.id).cmp(&(&b.time, &b.id)));
    let mut history = History::new();
    let mut answers = Vec::new();
    for c in old {
        let real = match c.outcome {
            _ if c.subagent => {
                count(left, "a subagent's");
                continue;
            }
            // Only an answer to a question: a call cut off when the owner stops the session is logged as refused too.
            o @ (Outcome::Refused | Outcome::Ran) if c.hook.as_ref().is_some_and(|(d, _)| d == "ask") => o == Outcome::Refused,
            _ => {
                count(left, "not answered by you");
                continue;
            }
        };
        let places = then(home, c);
        let findings = match judge::judge(&c.command, &c.cwd, &places) {
            // A no kept and a yes dropped here would make "no rule" mean "no".
            Verdict::Pass => {
                count(left, if real { "refused, but no rule asks about it today" } else { "no longer asked about" });
                continue;
            }
            Verdict::Guard(f) | Verdict::Ask(f) | Verdict::Deny(f) => f,
        };
        let mut a = alert(&c.command, &findings, &places, &history);
        // What is there now says what the answer was.
        a.record.insert("exists", Value::Bool(false));
        remember(&mut history, &a.kind, real);
        let meta = BTreeMap::from([
            ("form".to_owned(), "long".to_owned()),
            ("read".to_owned(), Read::Unlikely.name().to_owned()),
            ("source".to_owned(), "answered".to_owned()),
        ]);
        answers.push(Answered { id: c.id.clone(), time: c.time.clone(), alert: a, real, meta });
    }
    answers
}

fn count(left: &mut BTreeMap<&'static str, usize>, why: &'static str) {
    let n = left.entry(why).or_default();
    *n = n.saturating_add(1);
}

/// The places as they were for a past call, as far as its text tells: its worktree may be gone, so the
/// hook's reason names it.
fn then(home: &str, c: &transcript::Call) -> Places {
    let mut p = waaagh_lane::session::places(&c.cwd, false, &|n| {
        if n == "HOME" {
            Some(home.to_owned())
        } else if n == "TMPDIR" {
            env(n)
        } else {
            None
        }
    });
    if let Some((_, why)) = &c.hook {
        let named = why.split("the lane worktree ").nth(1).or_else(|| why.split("the worktree ").nth(1));
        let lane = named.and_then(|t| t.split([' ', ';', ':', ')']).next()).filter(|l| l.starts_with('/'));
        if let Some(l) = lane {
            p.lane = Some(l.to_owned());
        }
    }
    p.known_lane = false;
    p.forbidden.clear();
    // Without the repository nothing is known to be another checkout of it.
    p.common_dir.get_or_insert_with(|| PathBuf::from("/nonexistent"));
    p
}
