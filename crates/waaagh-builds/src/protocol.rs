//! The socket's protocol (docs/build-scheduler.md, section 2): newline-delimited JSON, one message a
//! line, at most [`MAX_LINE`] bytes a line, every message with `"v": 1`.
//!
//! [`LineBuf`] cuts lines out of what the socket delivered and refuses an over-long one without
//! holding more than [`MAX_LINE`] bytes of it; [`decode_client`] and [`decode_server`] parse one line.
#![deny(clippy::arithmetic_side_effects)]

use std::collections::BTreeMap;
use std::fmt;
use std::str::FromStr;

use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// The protocol version every message carries.
pub const VERSION: u32 = 1;

/// The longest line, newline included, either side accepts.
pub const MAX_LINE: usize = 64 * 1024;

/// A grant's or a waiter's id: the daemon's boot id and a sequence number, written `boot-seq`.
///
/// The boot id is new at each daemon start, so a grant of a new daemon never takes the id, and so the
/// FIFO, of a grant an earlier daemon made (section 5).
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct GrantId {
    /// The daemon's boot id: lower-case hex, 1 to 16 digits.
    pub boot: String,
    /// The sequence number within that boot.
    pub seq: u64,
}

impl GrantId {
    /// The id `seq` of the daemon whose boot id is `boot`.
    pub fn new(boot: impl Into<String>, seq: u64) -> Self {
        GrantId { boot: boot.into(), seq }
    }
}

impl fmt::Display for GrantId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}-{}", self.boot, self.seq)
    }
}

/// Why a string is not a [`GrantId`].
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("not a grant id (boot-seq, boot 1 to 16 hex digits): {0:?}")]
pub struct BadGrantId(pub String);

impl FromStr for GrantId {
    type Err = BadGrantId;
    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let bad = || BadGrantId(s.chars().take(64).collect());
        let (boot, seq) = s.split_once('-').ok_or_else(bad)?;
        let hex = |c: char| c.is_ascii_digit() || ('a'..='f').contains(&c);
        if boot.is_empty() || boot.len() > 16 || !boot.chars().all(hex) {
            return Err(bad());
        }
        if seq.is_empty() || !seq.chars().all(|c| c.is_ascii_digit()) {
            return Err(bad());
        }
        let seq = seq.parse().map_err(|_| bad())?;
        Ok(GrantId { boot: boot.to_owned(), seq })
    }
}

impl Serialize for GrantId {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for GrantId {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let s = String::deserialize(d)?;
        s.parse().map_err(serde::de::Error::custom)
    }
}

/// Which build tool a command runs (section 3).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Tool {
    Cargo,
    Nextest,
    Gradle,
    Xcodebuild,
    Make,
    Generic,
}

/// What a command does, which sets its defaults and whether it may lend.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Kind {
    Check,
    Build,
    Test,
    Lint,
    Doc,
    Bench,
    Device,
    Other,
}

/// A request's priority; earlier variants go first.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Priority {
    RedMain,
    Review,
    #[default]
    Normal,
    Speculative,
}

/// A build still running under an earlier daemon's grant, re-registered after a restart.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Adopt {
    pub id: GrantId,
    pub pgid: u32,
    pub cores: u32,
}

/// The `request` operation's fields: only `argv`, `cwd` and `lane` are required.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub argv: Vec<String>,
    pub cwd: String,
    pub lane: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub repo: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool: Option<Tool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<Kind>,
    #[serde(default)]
    pub priority: Priority,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cores_max: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cores_min: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mem_peak_mb: Option<u64>,
    #[serde(default)]
    pub alone: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub resources: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub serial_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wait_s: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub adopt: Option<Adopt>,
}

/// Which grant or waiter `cancel` and `status` mean: one id, or every one of a lane.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Target {
    Id(GrantId),
    Lane(String),
}

/// A message from a client to the daemon.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum ClientMsg {
    /// The first message on a connection; the daemon answers [`ServerMsg::Hello`].
    Hello,
    Request(Box<Request>),
    Start {
        id: GrantId,
        pgid: u32,
    },
    End {
        id: GrantId,
        exit_code: i32,
    },
    Cancel {
        target: Target,
    },
    Status {
        target: Target,
    },
    Queue,
    History {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        repo: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        key: Option<String>,
    },
    /// Removes a key's runs from history, those over `over_mb` MB only where it is given.
    Forget {
        key: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        over_mb: Option<u64>,
    },
    Shutdown {
        #[serde(default)]
        when_idle: bool,
    },
}

/// One grant or waiter, as `status` and `queue` show it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Entry {
    pub id: GrantId,
    pub lane: String,
    /// `granted`, `running`, `waiting` or `disconnected` (a waiter within its 120 s grace).
    pub state: String,
    pub cores: u32,
    /// Cores a grant used at the last sample, by processes that had ended too.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub used: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub position: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// One key's learned record, as `history` shows it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HistoryEntry {
    pub key: String,
    pub runs: u32,
    pub p50_wall_s: f64,
    pub p50_cpu_s: f64,
    /// The largest peak read in full; 0 without one.
    pub peak_rss_mb: u64,
    /// The largest of the peaks that are only lower bounds. Their runs aren't among `runs`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peak_at_least_mb: Option<u64>,
}

/// A message from the daemon to a client. The daemon can be newer, so a client passes over a field it doesn't
/// know (waaagh#1017): what it must not miss needs an `op` of its own.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum ServerMsg {
    Hello {
        boot: String,
    },
    Granted {
        id: GrantId,
        cores: u32,
        env: BTreeMap<String, String>,
        nice: i32,
        jobserver: Option<String>,
    },
    Queued {
        id: GrantId,
        position: u32,
        reason: String,
        est_wait_s: Option<u64>,
    },
    Ok,
    /// `cancel` of a grant whose command runs: the daemon never kills.
    Running {
        id: GrantId,
    },
    /// A waiter's `wait_s` ran out (the CLI exits 75); it keeps its place for the grace.
    Expired {
        id: GrantId,
    },
    /// A waiter was cancelled (the CLI exits 75).
    Cancelled {
        id: GrantId,
    },
    Status {
        entries: Vec<Entry>,
    },
    /// Every grant and waiter, the budget, the host as the daemon last read it, and its own cost.
    Queue {
        entries: Vec<Entry>,
        /// The cores the daemon may promise in all.
        budget: u32,
        free: u32,
        /// The cores the grants' commands were told of.
        #[serde(default)]
        granted: u32,
        /// The cores the grants used at the last sample, by processes that had ended too.
        #[serde(default)]
        used: f64,
        /// Cores other programs keep busy, averaged over the external-load window (10 s).
        #[serde(default)]
        outside: f64,
        /// Who crowds the host from outside the daemon, while it is crowded.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        warning: Option<String>,
        /// The grants that use far more cores than their commands were told of, one line each.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        over: Vec<String>,
        /// The host's logical cores.
        #[serde(default)]
        cpus: u32,
        /// The 1-minute load average; `None` when it could not be read.
        #[serde(default)]
        load1: Option<f64>,
        /// Host-wide busy cores, averaged over the external-load window (10 s).
        #[serde(default)]
        host_busy: Option<f64>,
        /// Available memory in MB at the last sample; `None` when unknown.
        #[serde(default)]
        mem_available_mb: Option<u64>,
        daemon_cpu_ms: u64,
        daemon_rss_mb: u64,
    },
    /// More than fits in one line comes in several ([`history_pages`]).
    History {
        entries: Vec<HistoryEntry>,
        /// Another follows. Left out where none does, so that a client from before it reads the answer.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        more: bool,
    },
    /// `forget`: how many runs went.
    Forgot {
        runs: u64,
    },
    Error {
        message: String,
    },
}

/// Why a line was refused.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum ProtocolError {
    #[error("line longer than {MAX_LINE} bytes")]
    TooLong,
    #[error("protocol version {0}, expected {VERSION}")]
    Version(u32),
    #[error("bad message: {0}")]
    Bad(String),
}

#[derive(Serialize)]
struct Out<'a, T> {
    v: u32,
    #[serde(flatten)]
    msg: &'a T,
}

/// The bytes of [`MAX_LINE`] a [`ServerMsg::History`] needs beside its entries, and more.
const PAGE_FRAME: usize = 256;

/// `entries` as [`ServerMsg::History`] messages, each short enough for a line; at least one.
pub fn history_pages(entries: Vec<HistoryEntry>) -> Vec<ServerMsg> {
    let mut pages: Vec<Vec<HistoryEntry>> = vec![Vec::new()];
    let mut bytes = PAGE_FRAME;
    for e in entries {
        // Its JSON and a comma.
        let len = serde_json::to_vec(&e).map_or(0, |j| j.len()).saturating_add(1);
        if bytes.saturating_add(len) > MAX_LINE && bytes > PAGE_FRAME {
            pages.push(Vec::new());
            bytes = PAGE_FRAME;
        }
        bytes = bytes.saturating_add(len);
        if let Some(p) = pages.last_mut() {
            p.push(e);
        }
    }
    let last = pages.len().saturating_sub(1);
    pages.into_iter().enumerate().map(|(i, entries)| ServerMsg::History { entries, more: i < last }).collect()
}

/// One message as a line: JSON with `"v": 1`, then `\n`.
pub fn encode<T: Serialize>(msg: &T) -> Vec<u8> {
    // A derive-only Serialize of strings, numbers, maps and lists can't fail.
    let mut line = serde_json::to_vec(&Out { v: VERSION, msg }).unwrap_or_default();
    line.push(b'\n');
    line
}

fn decode<T: for<'de> Deserialize<'de>>(line: &[u8]) -> Result<T, ProtocolError> {
    if line.len() > MAX_LINE {
        return Err(ProtocolError::TooLong);
    }
    let line = line.strip_suffix(b"\n").unwrap_or(line);
    let bad = |e: serde_json::Error| ProtocolError::Bad(e.to_string());
    let mut value: serde_json::Value = serde_json::from_slice(line).map_err(bad)?;
    let obj = value.as_object_mut().ok_or_else(|| ProtocolError::Bad("not an object".into()))?;
    // The version first, so a client of another version is told so rather than "bad message".
    match obj.remove("v").map(|v| v.as_u64()) {
        None => return Err(ProtocolError::Bad("missing \"v\"".into())),
        Some(Some(v)) if v == u64::from(VERSION) => {}
        Some(Some(v)) => return Err(ProtocolError::Version(u32::try_from(v).unwrap_or(u32::MAX))),
        Some(None) => return Err(ProtocolError::Bad("\"v\" is not a number".into())),
    }
    serde_json::from_value(value).map_err(bad)
}

/// Parses one line from a client.
pub fn decode_client(line: &[u8]) -> Result<ClientMsg, ProtocolError> {
    decode(line)
}

/// Parses one line from the daemon.
pub fn decode_server(line: &[u8]) -> Result<ServerMsg, ProtocolError> {
    decode(line)
}

/// Cuts newline-terminated lines out of a byte stream, holding at most [`MAX_LINE`] bytes.
#[derive(Debug, Default)]
pub struct LineBuf {
    buf: Vec<u8>,
    /// Inside an over-long line: drop bytes until its newline.
    skipping: bool,
}

impl LineBuf {
    /// Adds bytes read from the socket and returns every line they complete, in order. A line over
    /// [`MAX_LINE`] comes out once as `Err(TooLong)`, and the rest of it up to its newline is dropped.
    pub fn push(&mut self, mut bytes: &[u8]) -> Vec<Result<Vec<u8>, ProtocolError>> {
        let mut out = Vec::new();
        while !bytes.is_empty() {
            let nl = bytes.iter().position(|&b| b == b'\n');
            let (chunk, rest) = match nl {
                Some(i) => bytes.split_at(i.saturating_add(1)),
                None => (bytes, &[][..]),
            };
            bytes = rest;
            if self.skipping {
                if nl.is_some() {
                    self.skipping = false;
                }
                continue;
            }
            let room = MAX_LINE.saturating_sub(self.buf.len());
            if chunk.len() > room {
                self.buf.clear();
                out.push(Err(ProtocolError::TooLong));
                self.skipping = nl.is_none();
                continue;
            }
            self.buf.extend_from_slice(chunk);
            if nl.is_some() {
                out.push(Ok(std::mem::take(&mut self.buf)));
            }
        }
        out
    }

    /// The bytes of an unfinished line.
    pub fn pending(&self) -> usize {
        self.buf.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn id(seq: u64) -> GrantId {
        GrantId::new("ab12", seq)
    }

    #[test]
    fn a_request_line_carries_the_version_and_reads_back() {
        let msg = ClientMsg::Request(Box::new(Request {
            argv: vec!["cargo".into(), "test".into()],
            cwd: "/w".into(),
            lane: "l1".into(),
            ..Request::default()
        }));
        let line = encode(&msg);
        assert!(line.ends_with(b"\n"));
        let text = std::str::from_utf8(&line).expect("utf-8");
        assert!(text.contains("\"v\":1") && text.contains("\"op\":\"request\""), "{text}");
        assert_eq!(decode_client(&line), Ok(msg));
    }

    #[test]
    fn only_argv_cwd_and_lane_are_required() {
        let got = decode_client(br#"{"v":1,"op":"request","argv":["make"],"cwd":"/w","lane":"x"}"#).expect("parses");
        let ClientMsg::Request(r) = got else { panic!("not a request: {got:?}") };
        assert_eq!(r.priority, Priority::Normal);
        assert!(!r.alone && r.resources.is_empty() && r.cores_max.is_none());
        assert!(decode_client(br#"{"v":1,"op":"request","argv":["make"],"cwd":"/w"}"#).is_err(), "lane is required");
    }

    #[test]
    fn another_version_is_named_and_a_missing_one_refused() {
        assert_eq!(decode_client(br#"{"v":2,"op":"queue"}"#), Err(ProtocolError::Version(2)));
        assert!(matches!(decode_client(br#"{"op":"queue"}"#), Err(ProtocolError::Bad(_))));
        assert!(matches!(decode_client(br#"{"v":1,"op":"start","id":"a-1","pgid":1,"extra":1}"#), Err(ProtocolError::Bad(_))));
    }

    /// waaagh#1017: `queue` got a field, and an older client refused the whole answer.
    #[test]
    fn a_client_passes_over_a_field_of_a_newer_daemon_but_not_an_unknown_op() {
        let line = br#"{"v":1,"op":"queue","entries":[],"budget":19,"free":3,"daemon_cpu_ms":1,"daemon_rss_mb":2,"later":["x"]}"#;
        let got = decode_server(line);
        assert!(matches!(got, Ok(ServerMsg::Queue { budget: 19, free: 3, .. })), "{got:?}");
        assert!(matches!(decode_server(br#"{"v":1,"op":"later"}"#), Err(ProtocolError::Bad(_))));
    }

    /// waaagh#871: 769 keys made a line over the limit, which no client reads.
    #[test]
    fn a_long_history_goes_in_pages_that_each_fit_a_line() {
        let entry = |i: usize, len: usize| HistoryEntry {
            key: format!("{i} {}", "\"".repeat(len)),
            runs: 20,
            p50_wall_s: 1.0 / 3.0,
            p50_cpu_s: 1e9 / 3.0,
            peak_rss_mb: u64::MAX,
            peak_at_least_mb: (i % 2 == 1).then_some(u64::MAX),
        };
        for (n, len) in [(0, 0), (1, 10), (2_000, 10), (300, 1_000), (3, MAX_LINE / 2 - 300)] {
            let all: Vec<HistoryEntry> = (0..n).map(|i| entry(i, len)).collect();
            let pages = history_pages(all.clone());
            let mut got = Vec::new();
            for (i, page) in pages.iter().enumerate() {
                let line = encode(page);
                assert!(line.len() <= MAX_LINE, "{n} of {len}: {}", line.len());
                let Ok(ServerMsg::History { entries, more }) = decode_server(&line) else { panic!("{n} of {len}: page {i}") };
                assert_eq!(more, i + 1 < pages.len());
                got.extend(entries);
            }
            assert_eq!(got, all);
        }
        let one = encode(history_pages(vec![entry(0, 0)]).first().expect("a page"));
        assert!(!String::from_utf8_lossy(&one).contains("more"), "as before it, for an older client");
    }

    #[test]
    fn grant_ids_are_boot_dash_seq() {
        assert_eq!(id(7).to_string(), "ab12-7");
        assert_eq!("ab12-7".parse(), Ok(id(7)));
        for bad in ["", "ab12", "-7", "ab12-", "AB12-7", "xyz-1", "ab12-7x", "0123456789abcdef0-1", "ab-99999999999999999999"] {
            assert!(bad.parse::<GrantId>().is_err(), "{bad:?}");
        }
        let line = encode(&ServerMsg::Running { id: id(3) });
        assert!(std::str::from_utf8(&line).expect("utf-8").contains("\"id\":\"ab12-3\""));
    }

    #[test]
    fn a_line_over_64_kib_is_refused_without_being_held() {
        let mut lb = LineBuf::default();
        let big = vec![b'x'; MAX_LINE + 10];
        assert_eq!(lb.push(&big), vec![Err(ProtocolError::TooLong)]);
        assert_eq!(lb.pending(), 0);
        // The rest of the long line is dropped; the next line comes through.
        assert_eq!(lb.push(b"yyy\n{}\n"), vec![Ok(b"{}\n".to_vec())]);
        let exact = [vec![b'a'; MAX_LINE - 1], vec![b'\n']].concat();
        assert_eq!(lb.push(&exact), vec![Ok(exact.clone())]);
        assert_eq!(decode_client(&[exact.clone(), vec![b' ']].concat()), Err(ProtocolError::TooLong));
    }

    /// Properties (tear-pbt): any message reads back as itself, any bytes split anywhere come out as
    /// the same lines, and no input makes the parser panic.
    mod props {
        use super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        fn word() -> Gen<String> {
            gens::string_of(gens::char_range('a'..='z'), 0..=12)
        }

        fn request() -> Gen<ClientMsg> {
            gens::tuple((gens::vec(word(), 1..=4), word(), word(), gens::bool(), gens::u32_range(0..=64), gens::vec(word(), 0..=2))).map(
                |(argv, cwd, lane, alone, cores, resources)| {
                    ClientMsg::Request(Box::new(Request {
                        argv,
                        cwd,
                        lane,
                        alone,
                        cores_max: (cores > 0).then_some(cores),
                        resources,
                        priority: Priority::Review,
                        ..Request::default()
                    }))
                },
            )
        }

        fn client() -> Gen<ClientMsg> {
            let gid = gens::u64_range(0..=u64::MAX).map(|s| GrantId::new("0f", s));
            gens::one_of([
                request(),
                gens::constant(ClientMsg::Hello),
                gens::constant(ClientMsg::Queue),
                gens::tuple((gid.clone(), gens::u32_range(1..=u32::MAX))).map(|(id, pgid)| ClientMsg::Start { id, pgid }),
                gens::tuple((gid.clone(), gens::u32_range(0..=255)))
                    .map(|(id, c)| ClientMsg::End { id, exit_code: i32::try_from(c).unwrap_or(0) }),
                word().map(|l| ClientMsg::Cancel { target: Target::Lane(l) }),
                gid.map(|id| ClientMsg::Status { target: Target::Id(id) }),
                gens::bool().map(|when_idle| ClientMsg::Shutdown { when_idle }),
            ])
        }

        #[test]
        fn every_message_reads_back() {
            property(client(), |_cx, msg: ClientMsg| {
                prop_assert_eq!(decode_client(&encode(&msg)), Ok(msg.clone()));
            })
            .check();
        }

        #[test]
        fn lines_split_anywhere_come_out_whole() {
            property(
                (gens::vec(client(), 0..=6), gens::vec(gens::u32_range(1..=200), 1..=8)),
                |_cx, (msgs, cuts): (Vec<ClientMsg>, Vec<u32>)| {
                    let stream: Vec<u8> = msgs.iter().flat_map(encode).collect();
                    let mut lb = LineBuf::default();
                    let mut got = Vec::new();
                    let mut rest = &stream[..];
                    for c in cuts.iter().cycle() {
                        if rest.is_empty() {
                            break;
                        }
                        let n = usize::try_from(*c).unwrap_or(1).min(rest.len());
                        let (now, later) = rest.split_at(n);
                        got.extend(lb.push(now));
                        rest = later;
                    }
                    let decoded: Vec<ClientMsg> =
                        got.into_iter().map(|l| decode_client(&l.expect("short lines")).expect("parses")).collect();
                    prop_assert_eq!(decoded, msgs);
                },
            )
            .check();
        }

        #[test]
        fn no_input_panics() {
            property(gens::bytes_len(0..=300), |_cx, bytes: Vec<u8>| {
                let _ = decode_client(&bytes);
                let _ = decode_server(&bytes);
                let _ = LineBuf::default().push(&bytes);
            })
            .check();
        }
    }
}
