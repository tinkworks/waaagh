//! The build daemon's system calls, through `rustix` (no `unsafe` of ours; docs/build-scheduler.md,
//! section 8): the lifetime flock, the jobserver FIFOs, process groups, the nice value and free disk.
//! Only glue: what the numbers mean is decided in `waaagh_builds`.

use std::fs::File;
use std::io;
use std::path::Path;

pub(super) use rustix::fs::OFlags;
use rustix::fs::{FlockOperation, Mode};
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

/// Makes a FIFO at `path`, readable and writable by this user only.
#[cfg(target_os = "linux")]
pub(super) fn mkfifo(path: &Path) -> io::Result<()> {
    Ok(rustix::fs::mkfifoat(rustix::fs::CWD, path, Mode::RUSR | Mode::WUSR)?)
}

/// Makes a FIFO at `path`, readable and writable by this user only. rustix has no `mkfifo` on
/// Apple platforms (its `mkfifoat` and `mknodat` are compiled out there), so this runs mkfifo(1),
/// once per jobserver grant.
#[cfg(not(target_os = "linux"))]
#[expect(clippy::disallowed_methods, reason = "rustix has no mkfifo on macOS; one short process per jobserver grant")]
pub(super) fn mkfifo(path: &Path) -> io::Result<()> {
    let out = std::process::Command::new("/usr/bin/mkfifo").arg("-m").arg("600").arg(path).output()?;
    if out.status.success() {
        Ok(())
    } else {
        Err(io::Error::other(format!("mkfifo {}: {}", path.display(), String::from_utf8_lossy(&out.stderr).trim())))
    }
}

/// Opens a FIFO without blocking, `flags` being `RDONLY`, `WRONLY` or `RDWR`. macOS counts a FIFO's
/// bytes (`FIONREAD`) only on a read-only descriptor, so the daemon holds one to read and count and
/// one to write; the wrapper holds a read-write one, which keeps the bytes when every other process
/// has closed it.
pub(super) fn open_fifo(path: &Path, flags: OFlags) -> io::Result<File> {
    let fd = rustix::fs::open(path, flags | OFlags::NONBLOCK | OFlags::CLOEXEC | OFlags::NOFOLLOW, Mode::empty())?;
    let stat = rustix::fs::fstat(&fd)?;
    if rustix::fs::FileType::from_raw_mode(stat.st_mode) != rustix::fs::FileType::Fifo {
        return Err(io::Error::other(format!("{} is not a FIFO", path.display())));
    }
    Ok(File::from(fd))
}

/// Bytes waiting in a FIFO (`FIONREAD` on a read-only descriptor), read without taking them.
pub(super) fn fifo_len(file: &File) -> io::Result<u64> {
    Ok(rustix::io::ioctl_fionread(file)?)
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

/// Sends `sig` (SIGINT, SIGTERM or SIGHUP, by number) to the group `pgid`. An empty group is no error.
pub(super) fn signal_group(pgid: u32, sig: i32) {
    let Some(p) = pid(pgid) else { return };
    let sig = match sig {
        2 => Signal::INT,
        15 => Signal::TERM,
        1 => Signal::HUP,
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
