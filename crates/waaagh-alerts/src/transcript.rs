//! Past questions and their answers, read from Claude Code's session logs (`~/.claude/projects`), one
//! JSON object per line. A line that is not one is skipped: the logs are Claude Code's, and it changes them.

use serde_json::Value;
use std::collections::{BTreeSet, HashMap};
use std::io::BufRead;

/// The longest line that is read. A longer one holds a file's content, not a command.
const MAX_LINE: usize = 4 << 20;

/// What became of a call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// It ran, so the owner said yes if it was asked about.
    Ran,
    /// The owner said no.
    Refused,
    /// A hook or Claude Code's own classifier stopped it; the owner did not answer.
    Stopped,
    /// The log ends before an answer.
    Open,
    /// It failed in a way that says neither yes nor no.
    Unclear,
}

/// A Bash call that was recorded as a question, that a hook asked about or stopped, or that the owner refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Call {
    pub id: String,
    pub command: String,
    pub cwd: String,
    /// ISO 8601, in UTC.
    pub time: String,
    pub subagent: bool,
    /// The lane hook's decision and reason in the old, long form, when it gave one.
    pub hook: Option<(String, String)>,
    pub outcome: Outcome,
    /// From the call to its result: for a yes, the command's run time is in it.
    pub answer_ms: Option<i64>,
}

/// The calls in one log, in its order; `recorded` holds the ids of the recorded questions.
pub fn calls(mut log: impl BufRead, recorded: &BTreeSet<String>) -> std::io::Result<Vec<Call>> {
    let mut found: Vec<Call> = Vec::new();
    let mut at: HashMap<String, usize> = HashMap::new();
    let mut line = Vec::new();
    loop {
        line.clear();
        if log.read_until(b'\n', &mut line)? == 0 {
            break;
        }
        let has = |w: &str| line.windows(w.len()).any(|x| x == w.as_bytes());
        if line.len() > MAX_LINE || !(has("tool_use") || has("tool_result") || has("permissionDecision")) {
            continue;
        }
        let Ok(v) = serde_json::from_slice::<Value>(&line) else { continue };
        let text = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
        for block in v.pointer("/message/content").and_then(Value::as_array).into_iter().flatten() {
            match block.get("type").and_then(Value::as_str) {
                Some("tool_use") if text(block, "name") == "Bash" => {
                    let id = text(block, "id");
                    at.entry(id.clone()).or_insert_with(|| {
                        found.push(Call {
                            id,
                            command: block.pointer("/input/command").and_then(Value::as_str).unwrap_or_default().to_owned(),
                            cwd: text(&v, "cwd"),
                            time: text(&v, "timestamp"),
                            subagent: v.get("isSidechain").and_then(Value::as_bool).unwrap_or(false),
                            hook: None,
                            outcome: Outcome::Open,
                            answer_ms: None,
                        });
                        found.len().saturating_sub(1)
                    });
                }
                Some("tool_result") => {
                    if let Some(c) = at.get(&text(block, "tool_use_id")).and_then(|i| found.get_mut(*i)) {
                        c.outcome = outcome(block);
                        c.answer_ms = millis(&text(&v, "timestamp")).zip(millis(&c.time)).map(|(end, start)| end.saturating_sub(start));
                    }
                }
                _ => {}
            }
        }
        if let Some((id, decision, reason)) = v.get("attachment").and_then(hook_answer)
            && let Some(c) = at.get(&id).and_then(|i| found.get_mut(*i))
            && reason.starts_with("lane safety")
        {
            c.hook = Some((decision, reason));
        }
    }
    found.retain(|c| c.hook.is_some() || c.outcome == Outcome::Refused || recorded.contains(&c.id));
    Ok(found)
}

fn outcome(result: &Value) -> Outcome {
    let text = match result.get("content") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(a)) => a.iter().filter_map(|b| b.get("text").and_then(Value::as_str)).collect::<Vec<_>>().join(" "),
        _ => String::new(),
    };
    if !result.get("is_error").and_then(Value::as_bool).unwrap_or(false) {
        return Outcome::Ran;
    }
    // Claude Code's own words for the owner's no. A command that failed prints its exit code first.
    let start = text.get(..200).unwrap_or(&text);
    if start.starts_with("Exit code") {
        Outcome::Ran
    } else if start.contains("want to proceed with this tool use") || start.contains("want to take this action right now") {
        Outcome::Refused
    } else if start.contains("hook error") || start.starts_with("lane safety") || start.starts_with("Permission for this") {
        Outcome::Stopped
    } else {
        Outcome::Unclear
    }
}

/// `2026-12-27T08:00:00.123Z` in milliseconds since 1970 (Hinnant's days-from-civil).
fn millis(t: &str) -> Option<i64> {
    let part = |from: usize, to: usize| t.get(from..to)?.parse::<u32>().ok().map(i64::from);
    let (y, m, d) = (part(0, 4)?, part(5, 7)?, part(8, 10)?);
    let secs = part(11, 13)? * 3600 + part(14, 16)? * 60 + part(17, 19)?;
    let ms = if t.get(19..20) == Some(".") { part(20, 23)? } else { 0 };
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    Some((days * 86_400 + secs) * 1000 + ms)
}

/// A hook's answer in an attachment: the call's id, the decision and the reason.
fn hook_answer(a: &Value) -> Option<(String, String, String)> {
    let id = a.get("toolUseID")?.as_str()?.to_owned();
    let out = ["stdout", "content"].iter().find_map(|k| a.get(k).and_then(Value::as_str).filter(|s| s.contains("permissionDecision")))?;
    let out: Value = serde_json::from_str(out).ok()?;
    let o = out.get("hookSpecificOutput")?;
    Some((id, o.get("permissionDecision")?.as_str()?.to_owned(), o.get("permissionDecisionReason")?.as_str()?.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn log(lines: &[Value]) -> Vec<Call> {
        let text: String = lines.iter().map(|l| format!("{l}\n")).collect();
        calls(text.as_bytes(), &BTreeSet::from(["s".to_owned()])).expect("read")
    }
    fn call(id: &str, cmd: &str) -> Value {
        json!({"cwd": "/w", "timestamp": "2026-12-01T00:00:00Z", "message": {"content": [{"type": "tool_use", "name": "Bash", "id": id, "input": {"command": cmd}}]}})
    }
    fn asked(id: &str) -> Value {
        let out = json!({"hookSpecificOutput": {"permissionDecision": "ask", "permissionDecisionReason": "lane safety: x [ls-rm-var]"}});
        json!({"attachment": {"toolUseID": id, "stdout": out.to_string()}})
    }
    fn result(id: &str, error: bool, text: &str) -> Value {
        json!({"timestamp": "2026-12-01T00:00:02.500Z", "message": {"content": [{"type": "tool_result", "tool_use_id": id, "is_error": error, "content": text}]}})
    }

    #[test]
    fn an_answer_is_read_from_what_became_of_the_call() {
        let no = "The user doesn't want to proceed with this tool use. The tool use was rejected";
        let got = log(&[
            call("a", "one"),
            asked("a"),
            result("a", false, "ok"),
            call("b", "two"),
            asked("b"),
            result("b", true, no),
            call("c", "three"),
            asked("c"),
            result("c", true, "Exit code 1\ndoesn't want to proceed with this tool use"),
            call("d", "four"),
            asked("d"),
            call("e", "five"),
            result("e", false, "never asked about"),
            call("f", "six"),
            result("f", true, no),
            call("s", "a recorded question, which has no old text"),
            result("s", false, "ok"),
            call("g", "seven"),
            asked("g"),
            result("g", true, "Something new"),
        ]);
        assert_eq!(got[0].answer_ms, Some(2500));
        let got: Vec<_> = got.iter().map(|c| (c.command.as_str(), c.outcome, c.hook.is_some())).collect();
        assert_eq!(
            got,
            [
                ("one", Outcome::Ran, true),
                ("two", Outcome::Refused, true),
                ("three", Outcome::Ran, true),
                ("four", Outcome::Open, true),
                ("six", Outcome::Refused, false),
                ("a recorded question, which has no old text", Outcome::Ran, false),
                ("seven", Outcome::Unclear, true)
            ]
        );
    }

    #[test]
    fn millis_reads_a_log_time() {
        assert_eq!(millis("1970-01-01T00:00:01.002Z"), Some(1002));
        assert_eq!(millis("2000-02-29T00:00:00Z"), Some(951_782_400_000));
        assert_eq!(millis("2026-12-27T14:01:01.5Z"), None);
        assert_eq!(millis("soon"), None);
    }

    #[test]
    fn a_broken_line_is_skipped() {
        let text = format!("{{\"tool_use\n{}\nnull tool_use\n{}\n{}\n", call("a", "x"), asked("a"), result("a", false, ""));
        assert_eq!(calls(text.as_bytes(), &BTreeSet::new()).expect("read").len(), 1);
    }
}
