//! A question as it was asked, and whether its answer was read.
//!
//! The record is written when the question is asked, never rebuilt later: by then the command has run,
//! and what it deleted is gone, which would give the answer away.

use crate::transcript::{Call, Outcome};
use serde::{Deserialize, Serialize};
use tot_core::record::Record;

/// The wording of the questions; a new one gets a new name, so that answers are compared within one.
pub const FORM: &str = "sentence-1";
/// Of the questions a model would quiet, the share that is asked all the same: without them nothing
/// would show that it is wrong.
pub const STILL_ASKED: f64 = 0.05;
/// Nobody reads a question faster than this, in milliseconds: a start, and per character at about
/// 600 words a minute, a skimming speed. A guess to check against the answers, not a measured limit.
const START_MS: i64 = 500;
const PER_CHAR_MS: i64 = 20;

/// One line of `questions.jsonl`. It has no text of the command.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Question {
    /// The tool call's id, which finds the answer in the session log.
    pub id: String,
    /// ISO 8601 in UTC.
    pub time: String,
    pub form: String,
    /// The length of the sentence shown.
    pub chars: usize,
    /// Questions in the ten minutes before.
    pub recent: usize,
    pub kind: String,
    pub record: Record,
    /// False: a model quieted it, so nobody was asked.
    pub asked: bool,
    /// The chance that it is asked, given what the model said.
    pub chance: f64,
    /// The model's score for `real`, when there is a model.
    pub score: Option<f64>,
    pub model: String,
}

/// Whether an answer can have been read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Read {
    /// Long enough for reading it.
    Likely,
    /// Too fast.
    Unlikely,
    /// The time holds the command's own run time too, or is missing.
    Unknown,
}

impl Read {
    pub fn name(self) -> &'static str {
        match self {
            Read::Likely => "likely",
            Read::Unlikely => "unlikely",
            Read::Unknown => "unknown",
        }
    }
}

/// Judges the answer to a question of `chars` characters. A yes is logged when the command ends, so
/// its time is only a limit: it can show that an answer was too fast, never that it was read.
pub fn read(chars: usize, call: &Call) -> Read {
    let Some(ms) = call.answer_ms else { return Read::Unknown };
    let least = i64::try_from(chars).unwrap_or(i64::MAX).saturating_mul(PER_CHAR_MS).saturating_add(START_MS);
    match call.outcome {
        _ if ms < least => Read::Unlikely,
        Outcome::Refused => Read::Likely,
        _ => Read::Unknown,
    }
}

/// Whether a question that a model would quiet is asked all the same: the same for one id every time.
pub fn still_asked(id: &str) -> bool {
    // FNV-1a. Ids are random, so their hash is as good as a draw.
    let hash = id.bytes().fold(0xcbf2_9ce4_8422_2325_u64, |h, b| (h ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3));
    (hash >> 32) % 100 < 5
}

#[cfg(test)]
mod tests {
    use super::*;

    fn answered(outcome: Outcome, ms: Option<i64>) -> Call {
        Call {
            id: "a".into(),
            command: String::new(),
            cwd: String::new(),
            time: String::new(),
            subagent: false,
            hook: None,
            outcome,
            answer_ms: ms,
        }
    }

    #[test]
    fn a_fast_answer_was_not_read_and_a_slow_yes_proves_nothing() {
        for (outcome, ms, want) in [
            (Outcome::Refused, Some(300), Read::Unlikely),
            (Outcome::Refused, Some(4000), Read::Likely),
            (Outcome::Ran, Some(300), Read::Unlikely),
            (Outcome::Ran, Some(400_000), Read::Unknown),
            (Outcome::Ran, None, Read::Unknown),
        ] {
            assert_eq!(read(50, &answered(outcome, ms)), want, "{outcome:?} {ms:?}");
        }
    }

    #[test]
    fn about_one_in_twenty_is_still_asked() {
        let n = (0..10_000).filter(|i| still_asked(&format!("toolu_{i}"))).count();
        assert!((400..600).contains(&n), "{n}");
    }
}
