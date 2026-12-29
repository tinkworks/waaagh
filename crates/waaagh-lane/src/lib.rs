//! Lane safety (`skills/orchestrate/lane-safety.md`): which shell commands of an agent go ahead.
//!
//! Two parts share the work. [`shell`] reads a command strictly: what every shell reads alike becomes
//! simple commands, and anything else is reported as unread, never guessed. [`judge`] applies the
//! rules to what was read. A command with an unread part is not refused for it: [`guard`] builds a
//! kernel sandbox profile under which it can run, so a deletion the reader could not see is stopped
//! by the system at the path it really reaches.

mod code;
pub mod explain;
mod gitconfig;
pub mod guard;
pub mod judge;
pub mod path;
pub mod session;
pub mod shell;
