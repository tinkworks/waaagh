//! The build daemon's system calls, through `rustix` (no `unsafe` of ours; docs/build-scheduler.md,
//! section 8): the lifetime flock, process groups, the nice value and free disk. The jobserver FIFOs
//! and launchd's socket are `kae-spectra-sys`'s (`fifo.rs`, `daemon.rs`).
//! Only glue: what the numbers mean is decided in `waaagh_builds`.

use std::fs::File;
use std::io;
use std::path::Path;

use rustix::fs::FlockOperation;
use rustix::process::{Pid, Signal};

/// Takes `flock(LOCK_EX|LOCK_NB)` on `file`: `Ok(false)` when another process holds it. The lock
/// lasts as long as the file stays open.
pub(super) fn try_lock(file: &File) -> io::Result<bool> {
    match rustix::fs::flock(file, FlockOperation::NonBlockingLockExclusive) {
        Ok(()) => Ok(true),
        Err(e) if e == rustix::io::Errno::WOULDBLOCK || e == rustix::io::Errno::AGAIN => Ok(false),
        Err(e) => Err(e.into()),
    }
}

/// Takes `flock(LOCK_EX)` on `file`, waiting for another holder to let go. The lock lasts as long
/// as the file stays open.
pub(super) fn lock(file: &File) -> io::Result<()> {
    rustix::fs::flock(file, FlockOperation::LockExclusive).map_err(io::Error::from)
}

fn pid(n: u32) -> Option<Pid> {
    i32::try_from(n).ok().and_then(Pid::from_raw)
}

/// Whether any process has the group `pgid` (`kill(-pgid, 0)`; another user's group counts too).
pub(super) fn group_alive(pgid: u32) -> bool {
    let Some(p) = pid(pgid) else { return false };
    match rustix::process::test_kill_process_group(p) {
        Ok(()) => true,
        Err(e) => e == rustix::io::Errno::PERM,
    }
}

/// Whether a process `pid` runs (`kill(pid, 0)`).
pub(super) fn process_alive(n: u32) -> bool {
    let Some(p) = pid(n) else { return false };
    match rustix::process::test_kill_process(p) {
        Ok(()) => true,
        Err(e) => e == rustix::io::Errno::PERM,
    }
}

/// Sends `sig` (SIGINT, SIGTERM, SIGHUP or SIGKILL, by number) to the group `pgid`. An empty group is no error.
pub(super) fn signal_group(pgid: u32, sig: i32) {
    let Some(p) = pid(pgid) else { return };
    let sig = match sig {
        2 => Signal::INT,
        15 => Signal::TERM,
        1 => Signal::HUP,
        9 => Signal::KILL,
        _ => return,
    };
    let _ = rustix::process::kill_process_group(p, sig);
}

/// Raises this process's nice value to at least `nice`; its children inherit it.
pub(super) fn raise_nice(nice: i32) {
    if rustix::process::getpriority_process(None).is_ok_and(|now| now < nice) {
        let _ = rustix::process::setpriority_process(None, nice);
    }
}

/// This process's real user id.
pub(super) fn uid() -> u32 {
    rustix::process::getuid().as_raw()
}

/// Free and total bytes of the volume `path` is on, from its nearest existing ancestor.
pub(super) fn disk(path: &Path) -> Option<(u64, u64)> {
    let dir = path.ancestors().find(|p| p.exists())?;
    let s = rustix::fs::statvfs(dir).ok()?;
    Some((s.f_bavail.saturating_mul(s.f_frsize), s.f_blocks.saturating_mul(s.f_frsize)))
}
