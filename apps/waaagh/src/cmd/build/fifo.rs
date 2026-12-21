//! A grant's jobserver FIFO (docs/build-scheduler.md, section 3): `build-daemon/js/<id>`, in GNU make's
//! `fifo:` form. A grant of `allot` tokens holds `allot − 1` bytes in it, the build its one implicit
//! token. Every read is non-blocking, so the daemon never takes more than is there, and moves only
//! the bytes it actually read.
//!
//! Made and opened through `kae-spectra-sys` (section 8, 2026-12-21): `create_fifo_in` for a new
//! grant, `open_fifo_in` for one an earlier daemon left. Both take the directory as a descriptor and
//! refuse one that isn't this user's alone (owned by the effective user, not writable by group or
//! other): `js/` is made 0700, inside the 0700 `build-daemon/`.

use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};

/// The byte GNU make writes for a token.
const TOKEN: u8 = b'+';

/// A FIFO's permission bits: this user's only.
const MODE: u32 = 0o600;

/// One open jobserver FIFO. The daemon holds it open for as long as the grant lives, so its bytes
/// survive a moment when no build process has it open.
#[derive(Debug)]
pub(super) struct Fifo {
    path: PathBuf,
    /// A read-only end, to read and count (macOS counts only on such a descriptor), and a
    /// write-only one; both non-blocking and close-on-exec.
    ends: kae_spectra_sys::Fifo,
}

/// `path`'s directory, opened, and its file name: the two halves `kae-spectra-sys` takes.
fn split(path: &Path) -> io::Result<(File, &std::ffi::OsStr)> {
    let (Some(dir), Some(name)) = (path.parent(), path.file_name()) else {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("{} is not a file in a directory", path.display())));
    };
    let dir = if dir.as_os_str().is_empty() { Path::new(".") } else { dir };
    Ok((File::open(dir)?, name))
}

impl Fifo {
    /// Makes a new FIFO at `path` and opens both its ends; anything already there is refused.
    pub(super) fn create(path: &Path) -> io::Result<Fifo> {
        let (dir, name) = split(path)?;
        Ok(Fifo::of(path, kae_spectra_sys::create_fifo_in(&dir, name, MODE)?))
    }

    /// Opens the FIFO at `path`, an earlier daemon's or the daemon's own (an adopted grant keeps
    /// its FIFO; the wrapper holds the grant's). A file, a link, another user's FIFO or a wider mode
    /// is refused.
    pub(super) fn open(path: &Path) -> io::Result<Fifo> {
        let (dir, name) = split(path)?;
        Ok(Fifo::of(path, kae_spectra_sys::open_fifo_in(&dir, name, MODE)?))
    }

    fn of(path: &Path, f: kae_spectra_sys::Fifo) -> Fifo {
        Fifo { path: path.to_owned(), ends: f }
    }

    pub(super) fn path(&self) -> &Path {
        &self.path
    }

    /// Bytes in it now (`FIONREAD` on the read end), at most `u32::MAX`.
    pub(super) fn len(&self) -> u32 {
        self.ends.waiting().map_or(0, |n| u32::try_from(n).unwrap_or(u32::MAX))
    }

    /// Reads up to `n` bytes without blocking; returns how many it read.
    pub(super) fn take(&self, n: u32) -> u32 {
        let mut got = 0u32;
        let mut buf = [0u8; 64];
        while got < n {
            let want = usize::try_from(n - got).unwrap_or(buf.len()).min(buf.len());
            match rustix::io::read(&self.ends.read, &mut buf[..want]) {
                Ok(0) => break,
                Ok(k) => got = got.saturating_add(u32::try_from(k).unwrap_or(0)),
                Err(e) if e == rustix::io::Errno::INTR => {}
                Err(_) => break,
            }
        }
        got
    }

    /// Writes `n` token bytes; returns how many it wrote (all of them, short of an error: a FIFO
    /// holds far more than a host's cores).
    pub(super) fn give(&self, n: u32) -> u32 {
        let mut left = n;
        let buf = [TOKEN; 64];
        while left > 0 {
            let k = usize::try_from(left).unwrap_or(buf.len()).min(buf.len());
            match rustix::io::write(&self.ends.write, &buf[..k]) {
                Ok(0) => break,
                Ok(w) => left = left.saturating_sub(u32::try_from(w).unwrap_or(left)),
                Err(e) if e == rustix::io::Errno::INTR => {}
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
        let f = Fifo::create(&dir.join("js")).expect("mkfifo");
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
        assert!(Fifo::create(&p).is_err(), "nothing is made over a file");
    }

    #[test]
    fn an_open_of_a_held_fifo_sees_its_bytes() {
        let dir = waaagh_testkit::Scratch::short("fifo");
        let p = dir.join("g");
        let first = Fifo::create(&p).expect("mkfifo");
        assert_eq!(first.give(3), 3);
        // The next daemon's, or the wrapper's: the same FIFO, the bytes kept while one is open.
        let again = Fifo::open(&p).expect("open");
        assert_eq!(again.len(), 3);
        drop(first);
        assert_eq!(again.take(5), 3);
    }

    #[test]
    fn a_directory_others_can_write_to_is_refused() {
        use std::os::unix::fs::PermissionsExt as _;
        let dir = waaagh_testkit::Scratch::short("fifo");
        let js = dir.join("js");
        std::fs::create_dir(&js).expect("mkdir");
        std::fs::set_permissions(&js, std::fs::Permissions::from_mode(0o770)).expect("chmod");
        let e = Fifo::create(&js.join("g")).expect_err("a group-writable directory");
        assert_eq!(e.kind(), io::ErrorKind::PermissionDenied, "{e}");
        assert!(!js.join("g").exists());
    }
}
