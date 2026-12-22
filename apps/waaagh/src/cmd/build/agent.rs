//! The build daemon's launchd agent (docs/build-scheduler.md, section 1, "The launchd agent"): one
//! per user, `io.github.tinkworks.waaagh.build`, its plist in `~/Library/LaunchAgents`, with a
//! `Sockets` entry so launchd starts the daemon on the first connection and no `KeepAlive`.
//!
//! `waaagh build run` installs it, or brings it up to date, when it finds no daemon, only with
//! `ORCHESTRATE_BUILD_DAEMON=1`, only on macOS, and never with `ORCHESTRATE_BUILD_AGENT=0` (a `serve`
//! started by hand). The plist on disk is compared byte for byte
//! with the one this binary would write: equal is left alone; different (another binary's path,
//! as after a plugin update, an older waaagh's keys, another log path) is replaced and reloaded;
//! one whose socket is another state directory's is someone else's agent and is left alone.
//! `waaagh build uninstall` boots it out and deletes the plist.
//!
//! Guards (waaagh#832): `ensure` runs under `flock` on `build-daemon/agent.lock`, and an agent
//! another `run` loaded after this one's connect failed is left loaded; a plist whose `Label` isn't
//! the agent's is never rewritten or deleted; a socket path over `sun_path`'s 104 bytes installs
//! nothing, said once. The test-only overrides stay in release builds, because the e2e tests run
//! the shipped binary, but [`LABEL_VAR`] only takes a throwaway test label
//! ([`TEST_LABEL_PREFIX`]): no environment makes waaagh write, boot out or delete another app's agent.
//!
//! Only glue runs launchctl; what to do is decided by [`Agent::ensure`] and [`Agent::uninstall`]
//! on a [`Launchd`], which the tests fake.

use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use waaagh_core::clock::{SharedClock, System};

use super::Paths;
use super::daemon::LAUNCHD_SOCKET;
use super::sys;

/// The agent's label (the owner's decision, 2026-12-21).
pub(super) const LABEL: &str = "io.github.tinkworks.waaagh.build";
/// Turns the daemon on for the scripts and the wrapper; the agent is installed only with it set to 1.
pub(super) const FLAG_VAR: &str = "ORCHESTRATE_BUILD_DAEMON";
/// `0`: the daemon is used (with [`FLAG_VAR`] at 1) but its agent is never installed or loaded: a
/// `serve` started by hand serves the wrappers, and with none they take the slots.
pub(super) const AGENT_VAR: &str = "ORCHESTRATE_BUILD_AGENT";
/// How long one launchctl call may take before its process group is ended: `ensure` makes it under
/// the agent's lock, which other `run`s wait on.
pub(super) const LAUNCHCTL_WAIT: Duration = Duration::from_secs(5);
/// For tests only: the directory the plist goes in instead of `~/Library/LaunchAgents`.
pub(super) const DIR_VAR: &str = "WAAAGH_LAUNCH_AGENTS_DIR";
/// For tests only: the agent's label instead of [`LABEL`], so a live test never touches the real agent.
pub(super) const LABEL_VAR: &str = "WAAAGH_LAUNCHD_LABEL";
/// For tests only: the launchctl to run instead of `/bin/launchctl`.
pub(super) const LAUNCHCTL_VAR: &str = "WAAAGH_LAUNCHCTL";
/// The only labels [`LABEL_VAR`] may name besides [`LABEL`]: throwaway test agents'.
pub(super) const TEST_LABEL_PREFIX: &str = "com.github.tinkworks.waaagh.test.";
/// `sun_path` on macOS, its NUL included: a socket path of this many bytes or more can't be bound.
pub(super) const SUN_PATH_LEN: usize = 104;

/// A launchd label: reverse-DNS characters only (`[A-Za-z0-9.-]`), non-empty, no empty part, so
/// no `/` and no `..`: `<label>.plist` stays in its directory.
pub(super) fn valid_label(l: &str) -> bool {
    !l.is_empty() && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-') && l.split('.').all(|part| !part.is_empty())
}

/// The agent's label: [`LABEL`], or what [`LABEL_VAR`] says when it is a valid throwaway test label.
pub(super) fn label_from(var: Option<&OsStr>) -> io::Result<String> {
    let Some(v) = var else { return Ok(LABEL.to_owned()) };
    match v.to_str() {
        Some(l) if valid_label(l) && (l == LABEL || l.starts_with(TEST_LABEL_PREFIX)) => Ok(l.to_owned()),
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("{LABEL_VAR}={} is not a test label ({TEST_LABEL_PREFIX}<[A-Za-z0-9-] parts>); unset it", v.to_string_lossy()),
        )),
    }
}

/// Whether launchd can bind a socket at `sock`.
pub(super) fn sock_fits(sock: &str) -> bool {
    sock.len() < SUN_PATH_LEN
}

/// Whether the wrapper may install the agent: the flag is `1`, [`AGENT_VAR`] isn't `0` and the
/// system is macOS.
pub(super) fn wanted(flag: Option<&OsStr>, agent: Option<&OsStr>, os: &str) -> bool {
    flag.is_some_and(|f| f == "1") && agent.is_none_or(|a| a != "0") && os == "macos"
}

/// What the plist says, every path absolute and UTF-8.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Spec {
    pub(super) label: String,
    pub(super) program: String,
    pub(super) state: String,
    pub(super) sock: String,
    pub(super) out_log: String,
    pub(super) err_log: String,
}

impl Spec {
    /// The agent for the daemon of `paths`, run by `program` (this binary).
    pub(super) fn new(label: &str, program: &Path, paths: &Paths) -> io::Result<Spec> {
        let text = |p: &Path| -> io::Result<String> {
            let abs = std::path::absolute(p)?;
            abs.to_str()
                .map(str::to_owned)
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, format!("{} is not UTF-8", abs.display())))
        };
        Ok(Spec {
            label: label.to_owned(),
            program: text(program)?,
            state: text(&paths.state)?,
            sock: text(&paths.sock)?,
            out_log: text(&paths.dir.join("daemon.out.log"))?,
            err_log: text(&paths.dir.join("daemon.err.log"))?,
        })
    }
}

/// `s` as XML character data.
fn xml(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;").replace('\'', "&apos;")
}

/// The plist: the daemon's command, its environment, launchd's socket (mode 0600), its logs, a
/// one-second throttle so a connection right after a `shutdown` starts the next daemon within the
/// client's 2 s, and no `KeepAlive` or `RunAtLoad`: socket activation only.
pub(super) fn render(s: &Spec) -> String {
    let args: String = [s.program.as_str(), "build", "--state-dir", &s.state, "serve"]
        .iter()
        .map(|a| format!("    <string>{}</string>\n", xml(a)))
        .collect();
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>{label}</string>
  <key>ProgramArguments</key>
  <array>
{args}  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>ORCHESTRATE_STATE_DIR</key>
    <string>{state}</string>
    <key>RUST_LOG</key>
    <string>info</string>
  </dict>
  <key>Sockets</key>
  <dict>
    <key>{socket}</key>
    <dict>
      <key>SockPathName</key>
      <string>{sock}</string>
      <key>SockPathMode</key>
      <integer>384</integer>
    </dict>
  </dict>
  <key>StandardOutPath</key>
  <string>{out}</string>
  <key>StandardErrorPath</key>
  <string>{err}</string>
  <key>ThrottleInterval</key>
  <integer>1</integer>
</dict>
</plist>
"#,
        label = xml(&s.label),
        state = xml(&s.state),
        socket = LAUNCHD_SOCKET,
        sock = xml(&s.sock),
        out = xml(&s.out_log),
        err = xml(&s.err_log),
    )
}

/// The (escaped) text of the first `<string>` after `<key>{key}</key>`, if any.
fn string_after<'a>(plist: &'a str, key: &str) -> Option<&'a str> {
    let rest = &plist[plist.find(&format!("<key>{key}</key>"))?..];
    let start = rest.find("<string>")?.checked_add("<string>".len())?;
    let len = rest.get(start..)?.find("</string>")?;
    rest.get(start..start.checked_add(len)?)
}

/// The (escaped) socket path of a plist, if any.
fn sock_path_of(plist: &str) -> Option<&str> {
    string_after(plist, "SockPathName")
}

/// The (escaped) `Label` of a plist, if any.
fn label_of(plist: &str) -> Option<&str> {
    string_after(plist, "Label")
}

/// The three launchctl calls the agent needs.
pub(super) trait Launchd {
    /// Whether launchd has the job `target` (`gui/<uid>/<label>`) loaded.
    fn loaded(&self, target: &str) -> bool;
    /// Loads the plist into `domain` (`gui/<uid>`).
    fn bootstrap(&self, domain: &str, plist: &Path) -> io::Result<()>;
    /// Unloads `target`, stopping its daemon if one runs.
    fn bootout(&self, target: &str) -> io::Result<()>;
}

/// launchctl itself (or the one [`LAUNCHCTL_VAR`] names, in tests).
pub(super) struct Launchctl(PathBuf);

impl Launchctl {
    fn from_env() -> Launchctl {
        Launchctl(std::env::var_os(LAUNCHCTL_VAR).map_or_else(|| PathBuf::from("/bin/launchctl"), PathBuf::from))
    }

    /// Runs launchctl with `args` in a process group of its own, its stderr kept: one that hasn't
    /// exited within [`LAUNCHCTL_WAIT`] has its group ended and is an error, so a hung launchctl
    /// never holds the agent's lock past it (waaagh#832).
    #[expect(
        clippy::disallowed_methods,
        reason = "launchctl is the interface to launchd jobs; run only on first use and by uninstall, never per build"
    )]
    fn run(&self, args: &[&OsStr]) -> io::Result<(std::process::ExitStatus, String)> {
        use std::io::Read as _;
        use std::os::unix::process::CommandExt as _;
        let line = || args.iter().map(|a| a.to_string_lossy().into_owned()).collect::<Vec<String>>().join(" ");
        let mut child =
            Command::new(&self.0).args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped()).process_group(0).spawn()?;
        let budget = waaagh_core::wait::Budget { cap: LAUNCHCTL_WAIT, poll: Duration::from_millis(10) };
        let waited = waaagh_core::wait::until_blocking(&System, std::thread::sleep, "launchctl", budget, || child.try_wait().transpose());
        let Ok(status) = waited else {
            sys::signal_group(child.id(), 9);
            let _ = child.wait();
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                format!("launchctl {} did not exit within {}s; stopped it", line(), LAUNCHCTL_WAIT.as_secs()),
            ));
        };
        let status = status?;
        let mut err = String::new();
        if let Some(mut e) = child.stderr.take() {
            let _ = e.read_to_string(&mut err);
        }
        Ok((status, err))
    }

    fn call(&self, args: &[&OsStr]) -> io::Result<()> {
        let (status, err) = self.run(args)?;
        if status.success() {
            return Ok(());
        }
        let line: Vec<String> = args.iter().map(|a| a.to_string_lossy().into_owned()).collect();
        Err(io::Error::other(format!("launchctl {}: {}", line.join(" "), err.trim())))
    }
}

impl Launchd for Launchctl {
    fn loaded(&self, target: &str) -> bool {
        self.run(&[OsStr::new("print"), OsStr::new(target)]).is_ok_and(|(s, _)| s.success())
    }

    fn bootstrap(&self, domain: &str, plist: &Path) -> io::Result<()> {
        self.call(&[OsStr::new("bootstrap"), OsStr::new(domain), plist.as_os_str()])
    }

    fn bootout(&self, target: &str) -> io::Result<()> {
        self.call(&[OsStr::new("bootout"), OsStr::new(target)])
    }
}

/// What [`Agent::ensure`] did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Ensured {
    /// The plist was the same and loaded: nothing done.
    Unchanged,
    /// The plist was the same but not loaded: loaded it.
    Loaded,
    /// The plist was the same and loaded, but nothing listened on its socket: reloaded it.
    Reloaded,
    /// The plist was the same and loaded, by another `run` after this one found no daemon: left
    /// loaded, so the other's daemon isn't booted out.
    Fresh,
    /// No plist: wrote and loaded it.
    Installed,
    /// A different plist for this socket: rewrote and reloaded it.
    Replaced,
    /// A plist for another socket (another state directory): left alone.
    Foreign { sock: String },
    /// The socket's path is too long for `sun_path`: nothing installed.
    TooLong { sock: String },
}

/// What [`Agent::uninstall`] did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Removed {
    /// Booted out (if loaded) and deleted the plist.
    Removed,
    /// No plist and nothing loaded.
    NoAgent,
}

/// The agent of this user: its label, plist and domain, and the launchctl to run.
pub(super) struct Agent<L> {
    pub(super) label: String,
    pub(super) plist: PathBuf,
    pub(super) domain: String,
    pub(super) launchd: L,
}

/// When the agent was last loaded, kept in a file of the state directory: an agent loaded after a
/// `run`'s connect failed is another `run`'s, just loaded, and nothing listening on it yet is no
/// reason to reload it.
pub(super) struct Loads {
    /// The file: the load's wall time in microseconds since the Unix epoch.
    pub(super) stamp: PathBuf,
    /// Taken before this `run`'s connect.
    pub(super) asked: Duration,
    pub(super) clock: SharedClock,
}

impl Loads {
    /// The last load came after `asked`, and not after now: a time in the future (the clock stepped
    /// back since) is stale, so a broken agent is never kept loaded until time catches up.
    fn fresh(&self) -> bool {
        let at = std::fs::read_to_string(&self.stamp).ok().and_then(|t| t.trim().parse::<u128>().ok());
        at.is_some_and(|at| at >= self.asked.as_micros() && at <= self.clock.unix().as_micros())
    }

    fn mark(&self) -> io::Result<()> {
        std::fs::write(&self.stamp, format!("{}\n", self.clock.unix().as_micros()))
    }
}

impl Agent<Launchctl> {
    /// This user's agent: [`LABEL`] in `~/Library/LaunchAgents`, `gui/<uid>` (the tests' overrides
    /// apply, the label only when it is a test label).
    pub(super) fn from_env() -> io::Result<Agent<Launchctl>> {
        let label = label_from(std::env::var_os(LABEL_VAR).as_deref())?;
        let dir = if let Some(d) = std::env::var_os(DIR_VAR) {
            PathBuf::from(d)
        } else {
            let home = std::env::var_os("HOME").ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "HOME is not set"))?;
            PathBuf::from(home).join("Library").join("LaunchAgents")
        };
        Ok(Agent {
            plist: dir.join(format!("{label}.plist")),
            label,
            domain: format!("gui/{}", sys::uid()),
            launchd: Launchctl::from_env(),
        })
    }
}

impl<L: Launchd> Agent<L> {
    fn target(&self) -> String {
        format!("{}/{}", self.domain, self.label)
    }

    /// The plist on disk, if any; an error when it names another agent, which is never touched.
    fn read_ours(&self) -> io::Result<Option<String>> {
        let have = match std::fs::read_to_string(&self.plist) {
            Ok(t) => t,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e),
        };
        match label_of(&have) {
            Some(l) if l == xml(&self.label) => Ok(Some(have)),
            other => Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                format!("{} has the label {}, not {}; left alone", self.plist.display(), other.unwrap_or("(none)"), self.label),
            )),
        }
    }

    /// Makes the agent `spec`'s and loaded. `nothing_listens`: a connect to the socket was refused,
    /// so a loaded agent with the same plist is reloaded to make its socket again, unless `loads`
    /// says another `run` loaded it since. The caller holds the agent's lock.
    pub(super) fn ensure(&self, spec: &Spec, nothing_listens: bool, loads: &Loads) -> io::Result<Ensured> {
        if !valid_label(&self.label) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("{:?} is not a launchd label", self.label)));
        }
        let want = render(spec);
        let have = self.read_ours()?;
        let target = self.target();
        let loaded = self.launchd.loaded(&target);
        let done = match have {
            Some(have) if have == want => match (loaded, nothing_listens) {
                (true, false) => return Ok(Ensured::Unchanged),
                (true, true) if loads.fresh() => return Ok(Ensured::Fresh),
                (true, true) => {
                    self.launchd.bootout(&target)?;
                    Ensured::Reloaded
                }
                (false, _) => Ensured::Loaded,
            },
            Some(have) => {
                if let Some(sock) = sock_path_of(&have).filter(|s| *s != xml(&spec.sock)) {
                    return Ok(Ensured::Foreign { sock: sock.to_owned() });
                }
                write(&self.plist, &want)?;
                if loaded {
                    self.launchd.bootout(&target)?;
                }
                Ensured::Replaced
            }
            None => {
                write(&self.plist, &want)?;
                if loaded {
                    self.launchd.bootout(&target)?;
                }
                Ensured::Installed
            }
        };
        // launchd binds the socket but doesn't make its directory.
        if let Some(dir) = Path::new(&spec.sock).parent() {
            super::daemon::make_private_dir(dir)?;
        }
        self.launchd.bootstrap(&self.domain, &self.plist)?;
        loads.mark()?;
        Ok(done)
    }

    /// Boots the agent out, if loaded, and deletes its plist. A plist with another label is left alone.
    pub(super) fn uninstall(&self) -> io::Result<Removed> {
        if !valid_label(&self.label) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("{:?} is not a launchd label", self.label)));
        }
        let exists = self.read_ours()?.is_some();
        let target = self.target();
        let loaded = self.launchd.loaded(&target);
        if !loaded && !exists {
            return Ok(Removed::NoAgent);
        }
        if loaded {
            self.launchd.bootout(&target)?;
        }
        match std::fs::remove_file(&self.plist) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        Ok(Removed::Removed)
    }
}

/// Writes `text` to `path` through a temporary file beside it, 0644, so launchd never reads half a plist.
fn write(path: &Path, text: &str) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = path.parent().ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "a plist path with no directory"))?;
    std::fs::create_dir_all(dir)?;
    let tmp = dir.join(format!(".{}.tmp", path.file_name().and_then(OsStr::to_str).unwrap_or("agent.plist")));
    std::fs::write(&tmp, text)?;
    std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o644))?;
    std::fs::rename(&tmp, path)
}

/// Whether to say something about `key` again: false when `marker` already holds it; else
/// writes it there. A failed write says it again next time, which is no worse.
fn first_time(marker: &Path, key: &str) -> bool {
    if std::fs::read_to_string(marker).is_ok_and(|t| t == key) {
        return false;
    }
    let _ = std::fs::write(marker, key);
    true
}

/// `waaagh build run` found no daemon. With the flag on, on macOS, installs the agent or brings it
/// up to date, and says so on stderr. True when launchd should now answer a second connect.
/// `listening`: the first connect succeeded but no `hello` came. `asked`: the wall time before it.
pub(super) fn first_use(paths: &Paths, listening: bool, asked: Duration) -> bool {
    if !wanted(std::env::var_os(FLAG_VAR).as_deref(), std::env::var_os(AGENT_VAR).as_deref(), std::env::consts::OS) {
        return false;
    }
    let ensured = Agent::from_env().and_then(|agent| {
        let spec = Spec::new(&agent.label, &std::env::current_exe()?, paths)?;
        super::daemon::make_private_dir(&paths.dir)?;
        if !sock_fits(&spec.sock) {
            return Ok((Ensured::TooLong { sock: spec.sock }, agent.plist));
        }
        // Two `run`s on first use: the second waits, then finds the first's agent fresh.
        let lock = std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(paths.dir.join("agent.lock"))?;
        sys::lock(&lock)?;
        let loads = Loads { stamp: paths.dir.join("agent.loaded"), asked, clock: std::sync::Arc::new(System) };
        Ok((agent.ensure(&spec, !listening, &loads)?, agent.plist))
    });
    match ensured {
        Ok((Ensured::Unchanged | Ensured::Fresh, _)) => true,
        Ok((Ensured::TooLong { sock }, _)) => {
            if first_time(&paths.dir.join("agent.sock-too-long"), &sock) {
                eprintln!(
                    "waaagh build: no launchd agent: its socket path, {sock}, is {} bytes, and launchd binds at most {}; \
                     builds take the slots. A shorter --state-dir or ORCHESTRATE_STATE_DIR fixes it. (Said once.)",
                    sock.len(),
                    SUN_PATH_LEN - 1,
                );
            }
            false
        }
        Ok((Ensured::Foreign { sock }, plist)) => {
            if first_time(&paths.dir.join("agent.foreign"), &sock) {
                eprintln!("{}", foreign_message(&plist, &sock));
            }
            false
        }
        Ok((done, plist)) => {
            eprintln!("waaagh build: the daemon's launchd agent, {}: {}", plist.display(), describe(&done));
            true
        }
        Err(e) => {
            eprintln!("waaagh build: could not install the daemon's launchd agent: {e}");
            false
        }
    }
}

/// What `run` says, once per socket, when the agent serves another state directory.
fn foreign_message(plist: &Path, sock: &str) -> String {
    format!(
        "waaagh build: the launchd agent {} serves another state directory ({sock}); left alone, and builds here take \
         the slots. `waaagh build uninstall` removes it, and the next `run` installs one for this state directory. (Said once.)",
        plist.display()
    )
}

fn describe(e: &Ensured) -> &'static str {
    match e {
        Ensured::Unchanged => "unchanged",
        Ensured::Loaded => "loaded",
        Ensured::Reloaded => "reloaded: nothing listened on its socket",
        Ensured::Installed => "installed",
        Ensured::Replaced => "replaced and reloaded: it differed from this binary's",
        Ensured::Fresh => "loaded by another run just now",
        Ensured::Foreign { .. } => "another state directory's",
        Ensured::TooLong { .. } => "its socket path is too long",
    }
}

/// `waaagh build uninstall`: boots the agent out and deletes its plist; with none, says so. Exits 0
/// either way, 1 when launchctl or the file system refused.
pub(super) fn uninstall() -> i32 {
    let result = Agent::from_env().and_then(|agent| Ok((agent.uninstall()?, agent)));
    match result {
        Ok((Removed::Removed, agent)) => {
            println!("removed the build daemon's launchd agent {} ({})", agent.label, agent.plist.display());
            0
        }
        Ok((Removed::NoAgent, agent)) => {
            println!("no build daemon launchd agent ({}): nothing to remove", agent.plist.display());
            0
        }
        Err(e) => {
            eprintln!("waaagh build uninstall: {e}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use waaagh_testkit::Scratch;

    use super::*;

    /// A launchd that records calls and keeps one job's loaded state.
    #[derive(Default)]
    struct Fake {
        loaded: RefCell<bool>,
        calls: RefCell<Vec<String>>,
    }

    impl Launchd for Fake {
        fn loaded(&self, _target: &str) -> bool {
            *self.loaded.borrow()
        }
        fn bootstrap(&self, domain: &str, plist: &Path) -> io::Result<()> {
            assert!(plist.exists(), "bootstrap of a plist that isn't there");
            self.calls.borrow_mut().push(format!("bootstrap {domain}"));
            *self.loaded.borrow_mut() = true;
            Ok(())
        }
        fn bootout(&self, target: &str) -> io::Result<()> {
            self.calls.borrow_mut().push(format!("bootout {target}"));
            *self.loaded.borrow_mut() = false;
            Ok(())
        }
    }

    fn agent(dir: &Path) -> Agent<Fake> {
        Agent {
            label: LABEL.into(),
            plist: dir.join("LaunchAgents").join(format!("{LABEL}.plist")),
            domain: "gui/501".into(),
            launchd: Fake::default(),
        }
    }

    fn spec(dir: &Path, program: &str) -> Spec {
        let paths = Paths::new(Some(dir.join("state")));
        Spec::new(LABEL, Path::new(program), &paths).expect("spec")
    }

    /// Loads stamped at the fake clock's time, a second before this `run` asked: none is fresh.
    fn loads(dir: &Path) -> Loads {
        let clock = waaagh_core::clock::Fake::default();
        let asked = waaagh_core::clock::Clock::unix(&clock) + Duration::from_secs(1);
        Loads { stamp: dir.join("agent.loaded"), asked, clock: std::sync::Arc::new(clock) }
    }

    fn calls(a: &Agent<Fake>) -> Vec<String> {
        std::mem::take(&mut *a.launchd.calls.borrow_mut())
    }

    /// The plist, character for character, with a path that needs escaping.
    #[test]
    fn the_plist_is_the_golden_one_with_its_paths_escaped() {
        let s = Spec {
            label: LABEL.into(),
            program: "/Users/a b/<plugins> & 'x'/waaagh".into(),
            state: "/s\"t".into(),
            sock: "/s\"t/build-daemon/sock".into(),
            out_log: "/s\"t/build-daemon/daemon.out.log".into(),
            err_log: "/s\"t/build-daemon/daemon.err.log".into(),
        };
        let want = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>io.github.tinkworks.waaagh.build</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Users/a b/&lt;plugins&gt; &amp; &apos;x&apos;/waaagh</string>
    <string>build</string>
    <string>--state-dir</string>
    <string>/s&quot;t</string>
    <string>serve</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>ORCHESTRATE_STATE_DIR</key>
    <string>/s&quot;t</string>
    <key>RUST_LOG</key>
    <string>info</string>
  </dict>
  <key>Sockets</key>
  <dict>
    <key>Listeners</key>
    <dict>
      <key>SockPathName</key>
      <string>/s&quot;t/build-daemon/sock</string>
      <key>SockPathMode</key>
      <integer>384</integer>
    </dict>
  </dict>
  <key>StandardOutPath</key>
  <string>/s&quot;t/build-daemon/daemon.out.log</string>
  <key>StandardErrorPath</key>
  <string>/s&quot;t/build-daemon/daemon.err.log</string>
  <key>ThrottleInterval</key>
  <integer>1</integer>
</dict>
</plist>
"#;
        assert_eq!(render(&s), want);
        assert!(!want.contains("KeepAlive") && !want.contains("RunAtLoad"), "socket activation only");
        assert_eq!(sock_path_of(want), Some("/s&quot;t/build-daemon/sock"));
    }

    #[test]
    fn the_spec_takes_the_daemons_paths() {
        let s = spec(Path::new("/h"), "/bin/waaagh");
        assert_eq!((s.program.as_str(), s.state.as_str(), s.sock.as_str()), ("/bin/waaagh", "/h/state", "/h/state/build-daemon/sock"));
        assert_eq!(
            (s.out_log.as_str(), s.err_log.as_str()),
            ("/h/state/build-daemon/daemon.out.log", "/h/state/build-daemon/daemon.err.log")
        );
    }

    #[test]
    fn it_installs_only_with_the_flag_on_and_on_macos() {
        let on = Some(OsStr::new("1"));
        assert!(wanted(on, None, "macos"));
        assert!(wanted(on, Some(OsStr::new("1")), "macos"));
        assert!(!wanted(None, None, "macos"), "flag unset");
        assert!(!wanted(Some(OsStr::new("0")), None, "macos"), "flag off");
        assert!(!wanted(on, None, "linux"), "not macOS");
        assert!(!wanted(on, Some(OsStr::new("0")), "macos"), "ORCHESTRATE_BUILD_AGENT=0: a hand-started serve, no agent");
    }

    #[test]
    fn installing_twice_writes_and_loads_once() {
        let dir = Scratch::new("agent-idem");
        let a = agent(&dir);
        let s = spec(&dir, "/opt/waaagh");
        assert_eq!(a.ensure(&s, true, &loads(&dir)).expect("install"), Ensured::Installed);
        assert_eq!(calls(&a), ["bootstrap gui/501"]);
        assert_eq!(std::fs::read_to_string(&a.plist).expect("plist"), render(&s));
        assert!(dir.join("state/build-daemon").is_dir(), "launchd's socket directory is made");
        let before = std::fs::metadata(&a.plist).and_then(|m| m.modified()).expect("mtime");
        assert_eq!(a.ensure(&s, false, &loads(&dir)).expect("again"), Ensured::Unchanged);
        assert_eq!(calls(&a), Vec::<String>::new(), "an identical, loaded plist is left alone");
        assert_eq!(std::fs::metadata(&a.plist).and_then(|m| m.modified()).expect("mtime"), before);
    }

    #[test]
    fn an_identical_plist_not_loaded_is_loaded_and_one_with_no_socket_reloaded() {
        let dir = Scratch::new("agent-load");
        let a = agent(&dir);
        let s = spec(&dir, "/opt/waaagh");
        a.ensure(&s, true, &loads(&dir)).expect("install");
        calls(&a);
        *a.launchd.loaded.borrow_mut() = false;
        assert_eq!(a.ensure(&s, true, &loads(&dir)).expect("load"), Ensured::Loaded);
        assert_eq!(calls(&a), ["bootstrap gui/501"]);
        assert_eq!(a.ensure(&s, true, &loads(&dir)).expect("reload"), Ensured::Reloaded, "loaded, but its socket refused the connect");
        assert_eq!(calls(&a), [format!("bootout gui/501/{LABEL}"), "bootstrap gui/501".to_owned()]);
    }

    /// After a plugin update the binary's path changes: the plist differs and is replaced.
    #[test]
    fn a_plist_with_another_binary_is_replaced_and_reloaded() {
        let dir = Scratch::new("agent-repl");
        let a = agent(&dir);
        a.ensure(&spec(&dir, "/plugins/old/waaagh"), true, &loads(&dir)).expect("install");
        calls(&a);
        let new = spec(&dir, "/plugins/new/waaagh");
        assert_eq!(a.ensure(&new, false, &loads(&dir)).expect("replace"), Ensured::Replaced);
        assert_eq!(calls(&a), [format!("bootout gui/501/{LABEL}"), "bootstrap gui/501".to_owned()]);
        assert_eq!(std::fs::read_to_string(&a.plist).expect("plist"), render(&new));
    }

    #[test]
    fn a_plist_of_another_state_directory_is_left_alone() {
        let dir = Scratch::new("agent-foreign");
        let a = agent(&dir);
        let theirs = spec(&dir.join("other"), "/opt/waaagh");
        a.ensure(&theirs, true, &loads(&dir)).expect("install");
        calls(&a);
        let got = a.ensure(&spec(&dir, "/opt/waaagh"), true, &loads(&dir)).expect("ensure");
        assert_eq!(got, Ensured::Foreign { sock: xml(&theirs.sock) });
        assert_eq!(calls(&a), Vec::<String>::new());
        assert_eq!(std::fs::read_to_string(&a.plist).expect("plist"), render(&theirs));
    }

    #[test]
    fn uninstall_boots_out_and_deletes_and_without_an_agent_does_nothing() {
        let dir = Scratch::new("agent-rm");
        let a = agent(&dir);
        assert_eq!(a.uninstall().expect("none"), Removed::NoAgent);
        assert_eq!(calls(&a), Vec::<String>::new());
        a.ensure(&spec(&dir, "/opt/waaagh"), true, &loads(&dir)).expect("install");
        calls(&a);
        assert_eq!(a.uninstall().expect("remove"), Removed::Removed);
        assert_eq!(calls(&a), [format!("bootout gui/501/{LABEL}")]);
        assert!(!a.plist.exists());
        assert_eq!(a.uninstall().expect("again"), Removed::NoAgent);
    }

    /// waaagh#832: a `run` whose connect failed before another `run` loaded the agent leaves that
    /// agent loaded, though nothing listens on it yet; one that asked after the load reloads it.
    #[test]
    fn an_agent_another_run_just_loaded_is_not_booted_out() {
        let dir = Scratch::new("agent-fresh");
        let a = agent(&dir);
        let s = spec(&dir, "/opt/waaagh");
        let clock = waaagh_core::clock::Fake::default();
        let asked = waaagh_core::clock::Clock::unix(&clock);
        let first = Loads { stamp: dir.join("agent.loaded"), asked, clock: std::sync::Arc::new(clock.clone()) };
        assert_eq!(a.ensure(&s, true, &first).expect("install"), Ensured::Installed);
        calls(&a);
        let second = Loads { stamp: dir.join("agent.loaded"), asked, clock: std::sync::Arc::new(clock.clone()) };
        assert_eq!(a.ensure(&s, true, &second).expect("second"), Ensured::Fresh);
        assert_eq!(calls(&a), Vec::<String>::new(), "no bootout of the fresh agent");
        clock.advance(Duration::from_secs(5));
        let later =
            Loads { stamp: dir.join("agent.loaded"), asked: waaagh_core::clock::Clock::unix(&clock), clock: std::sync::Arc::new(clock) };
        assert_eq!(a.ensure(&s, true, &later).expect("later"), Ensured::Reloaded);
    }

    /// waaagh#832: a load stamped after now (the clock stepped back since) is stale, so the agent
    /// it names is reloaded instead of kept.
    #[test]
    fn a_load_in_the_future_is_stale() {
        let dir = Scratch::new("agent-future");
        let clock = waaagh_core::clock::Fake::default();
        let now = waaagh_core::clock::Clock::unix(&clock);
        let l = Loads { stamp: dir.join("agent.loaded"), asked: now, clock: std::sync::Arc::new(clock.clone()) };
        std::fs::write(&l.stamp, format!("{}\n", now.as_micros())).expect("stamp");
        assert!(l.fresh(), "a load at the time asked is fresh");
        std::fs::write(&l.stamp, format!("{}\n", (now + Duration::from_secs(3600)).as_micros())).expect("stamp");
        assert!(!l.fresh(), "an hour ahead of the clock is stale");
        clock.advance(Duration::from_secs(3600));
        assert!(l.fresh(), "once the clock has caught up it is a load after the ask again");
    }

    /// waaagh#832: the "another state directory" message names `waaagh build uninstall` and is said
    /// once per socket.
    #[test]
    fn the_foreign_agent_message_names_uninstall_and_is_said_once() {
        let m = foreign_message(Path::new("/la/a.plist"), "/other/build-daemon/sock");
        assert!(m.contains("`waaagh build uninstall`") && m.contains("/other/build-daemon/sock") && m.contains("Said once"), "{m}");
        let dir = Scratch::new("agent-foreign-once");
        let marker = dir.join("agent.foreign");
        assert!(first_time(&marker, "/other/build-daemon/sock"));
        assert!(!first_time(&marker, "/other/build-daemon/sock"), "not on the next run");
    }

    #[test]
    fn a_label_is_reverse_dns_characters_only() {
        for good in [LABEL, "com.github.tinkworks.waaagh.test.install.123", "a-b.c9"] {
            assert!(valid_label(good), "{good}");
        }
        for bad in ["", "../escaped", "a/b", "a..b", ".a", "a.", "a b", "a_b", "é.x"] {
            assert!(!valid_label(bad), "{bad:?}");
        }
    }

    /// waaagh#832: the override takes only a throwaway test label, never another app's.
    #[test]
    fn the_label_override_takes_only_test_labels() {
        assert_eq!(label_from(None).expect("default"), LABEL);
        assert_eq!(label_from(Some(OsStr::new(LABEL))).expect("ours"), LABEL);
        let t = format!("{TEST_LABEL_PREFIX}install.42");
        assert_eq!(label_from(Some(OsStr::new(&t))).expect("test"), t);
        for bad in ["com.apple.Finder", "../escaped", "com.github.tinkworks.waaagh.test.", "com.github.tinkworks.waaagh.test./x", ""] {
            assert!(label_from(Some(OsStr::new(bad))).is_err(), "{bad:?}");
        }
    }

    /// waaagh#832: a plist at the agent's path whose `Label` is another's is neither rewritten,
    /// booted out nor deleted.
    #[test]
    fn a_plist_with_another_label_is_left_alone() {
        let dir = Scratch::new("agent-label");
        let a = agent(&dir);
        std::fs::create_dir_all(a.plist.parent().expect("dir")).expect("LaunchAgents");
        let theirs = "<plist><dict><key>Label</key><string>com.example.other</string></dict></plist>\n";
        std::fs::write(&a.plist, theirs).expect("plist");
        *a.launchd.loaded.borrow_mut() = true;
        let err = a.ensure(&spec(&dir, "/opt/waaagh"), true, &loads(&dir)).expect_err("another label");
        assert!(err.to_string().contains("com.example.other"), "{err}");
        assert!(a.uninstall().is_err(), "uninstall refuses it too");
        std::fs::write(&a.plist, "<plist/>").expect("plist");
        assert!(a.ensure(&spec(&dir, "/opt/waaagh"), true, &loads(&dir)).is_err(), "no label at all");
        assert_eq!(calls(&a), Vec::<String>::new());
        assert_eq!(std::fs::read_to_string(&a.plist).expect("plist"), "<plist/>");
    }

    #[test]
    fn a_socket_path_fits_under_104_bytes() {
        assert!(sock_fits(&"s".repeat(103)));
        assert!(!sock_fits(&"s".repeat(104)));
    }

    #[test]
    fn a_message_is_said_once_per_key() {
        let dir = Scratch::new("agent-once");
        let m = dir.join("marker");
        assert!(first_time(&m, "/a"));
        assert!(!first_time(&m, "/a"));
        assert!(first_time(&m, "/b"), "another key is said");
    }
}
