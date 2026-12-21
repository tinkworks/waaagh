//! The build daemon's launchd agent (docs/build-scheduler.md, section 1, "The launchd agent"): one
//! per user, `io.github.tinkworks.waaagh.build`, its plist in `~/Library/LaunchAgents`, with a
//! `Sockets` entry so launchd starts the daemon on the first connection and no `KeepAlive`.
//!
//! `waaagh build run` installs it, or brings it up to date, when it finds no daemon, only with
//! `ORCHESTRATE_BUILD_DAEMON=1` and only on macOS. The plist on disk is compared byte for byte
//! with the one this binary would write: equal is left alone; different (another binary's path,
//! as after a plugin update, an older waaagh's keys, another log path) is replaced and reloaded;
//! one whose socket is another state directory's is someone else's agent and is left alone.
//! `waaagh build uninstall` boots it out and deletes the plist.
//!
//! Only glue runs launchctl; what to do is decided by [`Agent::ensure`] and [`Agent::uninstall`]
//! on a [`Launchd`], which the tests fake.

use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use super::Paths;
use super::daemon::LAUNCHD_SOCKET;
use super::sys;

/// The agent's label (the owner's decision, 2026-12-21).
pub(super) const LABEL: &str = "io.github.tinkworks.waaagh.build";
/// Turns the daemon on for the scripts and the wrapper; the agent is installed only with it set to 1.
pub(super) const FLAG_VAR: &str = "ORCHESTRATE_BUILD_DAEMON";
/// For tests only: the directory the plist goes in instead of `~/Library/LaunchAgents`.
pub(super) const DIR_VAR: &str = "WAAAGH_LAUNCH_AGENTS_DIR";
/// For tests only: the agent's label instead of [`LABEL`], so a live test never touches the real agent.
pub(super) const LABEL_VAR: &str = "WAAAGH_LAUNCHD_LABEL";
/// For tests only: the launchctl to run instead of `/bin/launchctl`.
pub(super) const LAUNCHCTL_VAR: &str = "WAAAGH_LAUNCHCTL";

/// Whether the wrapper may install the agent: the flag is `1` and the system is macOS.
pub(super) fn wanted(flag: Option<&OsStr>, os: &str) -> bool {
    flag.is_some_and(|f| f == "1") && os == "macos"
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

/// The (escaped) text of the first `<string>` after `<key>SockPathName</key>`, if any.
fn sock_path_of(plist: &str) -> Option<&str> {
    let rest = &plist[plist.find("<key>SockPathName</key>")?..];
    let start = rest.find("<string>")? + "<string>".len();
    let len = rest[start..].find("</string>")?;
    Some(&rest[start..start + len])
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

    #[expect(
        clippy::disallowed_methods,
        reason = "launchctl is the interface to launchd jobs; run only on first use and by uninstall, never per build"
    )]
    fn call(&self, args: &[&OsStr]) -> io::Result<()> {
        let out = Command::new(&self.0).args(args).stdin(Stdio::null()).output()?;
        if out.status.success() {
            return Ok(());
        }
        let line: Vec<String> = args.iter().map(|a| a.to_string_lossy().into_owned()).collect();
        Err(io::Error::other(format!("launchctl {}: {}", line.join(" "), String::from_utf8_lossy(&out.stderr).trim())))
    }
}

impl Launchd for Launchctl {
    #[expect(
        clippy::disallowed_methods,
        reason = "launchctl is the interface to launchd jobs; run only on first use and by uninstall, never per build"
    )]
    fn loaded(&self, target: &str) -> bool {
        Command::new(&self.0)
            .args(["print", target])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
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
    /// No plist: wrote and loaded it.
    Installed,
    /// A different plist for this socket: rewrote and reloaded it.
    Replaced,
    /// A plist for another socket (another state directory): left alone.
    Foreign { sock: String },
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

impl Agent<Launchctl> {
    /// This user's agent: [`LABEL`] in `~/Library/LaunchAgents`, `gui/<uid>` (the tests' overrides
    /// apply).
    pub(super) fn from_env() -> io::Result<Agent<Launchctl>> {
        let label = std::env::var(LABEL_VAR).unwrap_or_else(|_| LABEL.to_owned());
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

    /// Makes the agent `spec`'s and loaded. `nothing_listens`: a connect to the socket was refused,
    /// so a loaded agent with the same plist is reloaded to make its socket again.
    pub(super) fn ensure(&self, spec: &Spec, nothing_listens: bool) -> io::Result<Ensured> {
        let want = render(spec);
        let have = match std::fs::read_to_string(&self.plist) {
            Ok(t) => Some(t),
            Err(e) if e.kind() == io::ErrorKind::NotFound => None,
            Err(e) => return Err(e),
        };
        let target = self.target();
        let loaded = self.launchd.loaded(&target);
        let done = match have {
            Some(have) if have == want => match (loaded, nothing_listens) {
                (true, false) => return Ok(Ensured::Unchanged),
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
        Ok(done)
    }

    /// Boots the agent out, if loaded, and deletes its plist.
    pub(super) fn uninstall(&self) -> io::Result<Removed> {
        let target = self.target();
        let loaded = self.launchd.loaded(&target);
        let exists = self.plist.exists();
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

/// `waaagh build run` found no daemon. With the flag on, on macOS, installs the agent or brings it
/// up to date, and says so on stderr. True when launchd should now answer a second connect.
/// `listening`: the first connect succeeded but no `hello` came.
pub(super) fn first_use(paths: &Paths, listening: bool) -> bool {
    if !wanted(std::env::var_os(FLAG_VAR).as_deref(), std::env::consts::OS) {
        return false;
    }
    let ensured = Agent::from_env().and_then(|agent| {
        let spec = Spec::new(&agent.label, &std::env::current_exe()?, paths)?;
        Ok((agent.ensure(&spec, !listening)?, agent.plist))
    });
    match ensured {
        Ok((Ensured::Unchanged, _)) => true,
        Ok((Ensured::Foreign { sock }, plist)) => {
            eprintln!("waaagh build: {} serves another state directory ({sock}); left alone", plist.display());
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

fn describe(e: &Ensured) -> &'static str {
    match e {
        Ensured::Unchanged => "unchanged",
        Ensured::Loaded => "loaded",
        Ensured::Reloaded => "reloaded: nothing listened on its socket",
        Ensured::Installed => "installed",
        Ensured::Replaced => "replaced and reloaded: it differed from this binary's",
        Ensured::Foreign { .. } => "another state directory's",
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
        assert!(wanted(Some(OsStr::new("1")), "macos"));
        assert!(!wanted(None, "macos"), "flag unset");
        assert!(!wanted(Some(OsStr::new("0")), "macos"), "flag off");
        assert!(!wanted(Some(OsStr::new("1")), "linux"), "not macOS");
    }

    #[test]
    fn installing_twice_writes_and_loads_once() {
        let dir = Scratch::new("agent-idem");
        let a = agent(&dir);
        let s = spec(&dir, "/opt/waaagh");
        assert_eq!(a.ensure(&s, true).expect("install"), Ensured::Installed);
        assert_eq!(calls(&a), ["bootstrap gui/501"]);
        assert_eq!(std::fs::read_to_string(&a.plist).expect("plist"), render(&s));
        assert!(dir.join("state/build-daemon").is_dir(), "launchd's socket directory is made");
        let before = std::fs::metadata(&a.plist).and_then(|m| m.modified()).expect("mtime");
        assert_eq!(a.ensure(&s, false).expect("again"), Ensured::Unchanged);
        assert_eq!(calls(&a), Vec::<String>::new(), "an identical, loaded plist is left alone");
        assert_eq!(std::fs::metadata(&a.plist).and_then(|m| m.modified()).expect("mtime"), before);
    }

    #[test]
    fn an_identical_plist_not_loaded_is_loaded_and_one_with_no_socket_reloaded() {
        let dir = Scratch::new("agent-load");
        let a = agent(&dir);
        let s = spec(&dir, "/opt/waaagh");
        a.ensure(&s, true).expect("install");
        calls(&a);
        *a.launchd.loaded.borrow_mut() = false;
        assert_eq!(a.ensure(&s, true).expect("load"), Ensured::Loaded);
        assert_eq!(calls(&a), ["bootstrap gui/501"]);
        assert_eq!(a.ensure(&s, true).expect("reload"), Ensured::Reloaded, "loaded, but its socket refused the connect");
        assert_eq!(calls(&a), [format!("bootout gui/501/{LABEL}"), "bootstrap gui/501".to_owned()]);
    }

    /// After a plugin update the binary's path changes: the plist differs and is replaced.
    #[test]
    fn a_plist_with_another_binary_is_replaced_and_reloaded() {
        let dir = Scratch::new("agent-repl");
        let a = agent(&dir);
        a.ensure(&spec(&dir, "/plugins/old/waaagh"), true).expect("install");
        calls(&a);
        let new = spec(&dir, "/plugins/new/waaagh");
        assert_eq!(a.ensure(&new, false).expect("replace"), Ensured::Replaced);
        assert_eq!(calls(&a), [format!("bootout gui/501/{LABEL}"), "bootstrap gui/501".to_owned()]);
        assert_eq!(std::fs::read_to_string(&a.plist).expect("plist"), render(&new));
    }

    #[test]
    fn a_plist_of_another_state_directory_is_left_alone() {
        let dir = Scratch::new("agent-foreign");
        let a = agent(&dir);
        let theirs = spec(&dir.join("other"), "/opt/waaagh");
        a.ensure(&theirs, true).expect("install");
        calls(&a);
        let got = a.ensure(&spec(&dir, "/opt/waaagh"), true).expect("ensure");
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
        a.ensure(&spec(&dir, "/opt/waaagh"), true).expect("install");
        calls(&a);
        assert_eq!(a.uninstall().expect("remove"), Removed::Removed);
        assert_eq!(calls(&a), [format!("bootout gui/501/{LABEL}")]);
        assert!(!a.plist.exists());
        assert_eq!(a.uninstall().expect("again"), Removed::NoAgent);
    }
}
