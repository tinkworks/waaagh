//! The local build scheduler's rules (docs/build-scheduler.md): which waiting build starts, with how
//! many cores, and how idle jobserver tokens move between running builds.
//!
//! Nothing here does I/O. The daemon (`waaagh build serve`) reads the process table, the FIFOs and
//! the socket, and hands this crate what it read; this crate answers with grants and token moves.
//! Time is an [`std::time::Instant`] the caller passes in, read from `waaagh_core::clock::Clock`, so
//! the rules run as model tests on a fake clock.
//!
//! - [`protocol`]: the socket's messages, newline-delimited JSON, at most 64 KiB a line.
//! - [`ops`]: the operations table the CLI (and later MCP) serves.
//! - [`adapter`]: tool, kind, serial key and the environment caps of a command.
//! - [`history`]: learned time and peak per key.
//! - [`sched`]: the state, the claim rule, [`sched::admit`], [`sched::rebalance`] and the ledger.
//! - [`waits`]: how long each cause held a waiter.
//! - [`summary`]: what a daemon's log of events says: waits, how busy the cores were, builds without a grant.
//! - [`sample`]: process groups, live CPU and tree RSS from the process table.

pub mod adapter;
pub mod history;
pub mod ops;
pub mod protocol;
pub mod sample;
pub mod sched;
mod script;
pub mod summary;
pub mod waits;

#[cfg(test)]
mod model;

/// `waaagh build run`'s exit code when the daemon is unavailable: the command did not run (`EX_UNAVAILABLE`).
pub const EXIT_UNAVAILABLE: i32 = 69;
/// `waaagh build run`'s exit code when not granted within `--wait`, as the scripts' slots (`EX_TEMPFAIL`).
pub const EXIT_TEMPFAIL: i32 = 75;
/// `waaagh build run`'s exit code on a usage error.
pub const EXIT_USAGE: i32 = 2;
