//! Which lane-safety questions are worth asking (docs/alert-model.md).
//!
//! - [`features`]: a question as a record of plain facts (the rule, the tool, what kind of place), never
//!   the command itself;
//! - [`question`]: a question as it was asked, and whether its answer can have been read;
//! - [`transcript`]: what the owner answered in the past, read from Claude Code's session logs;
//! - [`dataset`]: the two together as a tot dataset, written outside every repository;
//! - [`advisor`]: a model that `tot train` made from it, which scores a new question.
//!
//! The model never allows anything a rule denies, and never quiets the rules in
//! [`features::ALWAYS_ASKED`]: those stay the owner's whatever it says.

pub mod advisor;
pub mod dataset;
pub mod features;
pub mod question;
pub mod transcript;

/// The label of a question the owner refused, or marked as right to ask.
pub const REAL: &str = "real";
/// The label of a question the owner read and answered with yes, or marked as a false alarm.
pub const FALSE_ALARM: &str = "false_alarm";
