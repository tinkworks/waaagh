//! A grant's jobserver FIFO (docs/build-scheduler.md, section 3): `build-daemon/js/<id>`, in GNU make's
//! `fifo:` form. A grant of `allot` tokens holds `allot − 1` bytes in it, the build its one implicit
//! token. Every read is non-blocking, so the daemon never takes more than is there, and moves only
//! the bytes it actually read.

use std::fs::File;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use super::sys;

/// The byte GNU make writes for a token.
const TOKEN: u8 = b'+';

/// One open jobserver FIFO. The daemon holds it open for as long as the grant lives, so its bytes
/// survive a moment when no build process has it open.
#[derive(Debug)]
pub(super) struct Fifo {
    path: PathBuf,
    /// Read-only: reads and counts (macOS counts only on such a descriptor).
    read: File,
    /// Write-only, opened after `read` so that a non-blocking open finds a reader.
    write: File,
}

impl Fifo {
    /// Makes a new FIFO at `path` and opens it.
    pub(super) fn create(path: &Path) -> io::Result<Fifo> {
        sys::mkfifo(path)?;
        Fifo::open(path)
    }

    /// Opens the FIFO at `path`, an earlier daemon's included (an adopted grant keeps its FIFO).
    pub(super) fn open(path: &Path) -> io::Result<Fifo> {
        let read = sys::open_fifo(path, sys::OFlags::RDONLY)?;
        let write = sys::open_fifo(path, sys::OFlags::WRONLY)?;
        Ok(Fifo { path: path.to_owned(), read, write })
    }

    pub(super) fn path(&self) -> &Path {
        &self.path
    }

    /// Bytes in it now, at most `u32::MAX`.
    pub(super) fn len(&self) -> u32 {
        sys::fifo_len(&self.read).map_or(0, |n| u32::try_from(n).unwrap_or(u32::MAX))
    }

    /// Reads up to `n` bytes without blocking; returns how many it read.
    pub(super) fn take(&mut self, n: u32) -> u32 {
        let mut got = 0u32;
        let mut buf = [0u8; 64];
        while got < n {
            let want = usize::try_from(n - got).unwrap_or(buf.len()).min(buf.len());
            match self.read.read(&mut buf[..want]) {
                Ok(0) => break,
                Ok(k) => got = got.saturating_add(u32::try_from(k).unwrap_or(0)),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(_) => break,
            }
        }
        got
    }

    /// Writes `n` token bytes; returns how many it wrote (all of them, short of an error: a FIFO
    /// holds far more than a host's cores).
    pub(super) fn give(&mut self, n: u32) -> u32 {
        let mut left = n;
        let buf = [TOKEN; 64];
        while left > 0 {
            let k = usize::try_from(left).unwrap_or(buf.len()).min(buf.len());
            match self.write.write(&buf[..k]) {
                Ok(0) => break,
                Ok(w) => left = left.saturating_sub(u32::try_from(w).unwrap_or(left)),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(_) => break,
            }
        }
        n - left
    }

    /// Closes and removes it.
    pub(super) fn remove(self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bytes_given_are_counted_and_taken_back_without_blocking() {
        let dir = waaagh_testkit::Scratch::short("fifo");
        let mut f = Fifo::create(&dir.join("js")).expect("mkfifo");
        assert_eq!(f.len(), 0);
        assert_eq!(f.take(3), 0, "an empty FIFO reads nothing, at once");
        assert_eq!(f.give(5), 5);
        assert_eq!(f.len(), 5);
        assert_eq!(f.take(3), 3);
        assert_eq!(f.take(10), 2, "no more than is there");
        let path = f.path().to_owned();
        f.remove();
        assert!(!path.exists());
    }

    #[test]
    fn a_file_that_is_not_a_fifo_is_refused() {
        let dir = waaagh_testkit::Scratch::short("fifo");
        let p = dir.join("plain");
        std::fs::write(&p, b"x").expect("write");
        assert!(Fifo::open(&p).is_err());
    }
}
