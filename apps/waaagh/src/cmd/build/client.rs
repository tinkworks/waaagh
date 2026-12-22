//! The client side of the daemon's socket: connect, `hello` within 2 s, then one message a line.

use std::path::Path;
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use tokio::net::unix::{OwnedReadHalf, OwnedWriteHalf};
use waaagh_builds::protocol::{ClientMsg, LineBuf, ServerMsg, decode_server, encode};

/// How long a client waits for the daemon's `hello`: under a launchd-owned socket a connect
/// succeeds while the daemon is still starting (section 1).
pub(super) const HELLO_WAIT: Duration = Duration::from_secs(2);

/// How long `status`, `queue`, `cancel`, `history`, its `forget` and `shutdown` wait for the answer after
/// `hello` (waaagh#830): the daemon answers them from memory, `forget` once its file is written, within a tick, so a daemon that
/// doesn't is stuck, and the caller (host-load.sh among them) falls back.
pub(super) const CALL_WAIT: Duration = Duration::from_secs(2);

/// One connection to the daemon.
pub(super) struct Conn {
    read: OwnedReadHalf,
    write: OwnedWriteHalf,
    lines: LineBuf,
    ready: std::collections::VecDeque<Vec<u8>>,
    /// The daemon's boot id, from its `hello`.
    pub(super) boot: String,
}

/// Why there is no connection: the daemon is down, or didn't answer `hello` in time.
#[derive(Debug)]
pub(super) struct Unavailable {
    pub(super) why: String,
    /// The connect succeeded (something listens, as launchd does for its agent) but no `hello` came.
    pub(super) listening: bool,
}

impl Unavailable {
    fn new(why: impl Into<String>, listening: bool) -> Unavailable {
        Unavailable { why: why.into(), listening }
    }
}

impl Conn {
    /// Connects to `sock` and exchanges `hello`.
    pub(super) async fn open(sock: &Path) -> Result<Conn, Unavailable> {
        let stream = UnixStream::connect(sock).await.map_err(|e| Unavailable::new(format!("{}: {e}", sock.display()), false))?;
        let (read, write) = stream.into_split();
        let mut c = Conn { read, write, lines: LineBuf::default(), ready: std::collections::VecDeque::default(), boot: String::new() };
        c.send(&ClientMsg::Hello).await.map_err(|e| Unavailable::new(e.to_string(), true))?;
        match tokio::time::timeout(HELLO_WAIT, c.recv()).await {
            Ok(Some(ServerMsg::Hello { boot })) => {
                c.boot = boot;
                Ok(c)
            }
            Ok(Some(other)) => Err(Unavailable::new(format!("the daemon answered hello with {other:?}"), true)),
            Ok(None) => Err(Unavailable::new("the daemon closed the connection", true)),
            Err(_) => Err(Unavailable::new(format!("no hello from the daemon within {}s", HELLO_WAIT.as_secs()), true)),
        }
    }

    pub(super) async fn send(&mut self, msg: &ClientMsg) -> std::io::Result<()> {
        self.write.write_all(&encode(msg)).await
    }

    /// The next message, or `None` when the connection closed (or sent a line that doesn't parse).
    pub(super) async fn recv(&mut self) -> Option<ServerMsg> {
        loop {
            if let Some(line) = self.ready.pop_front() {
                return decode_server(&line).ok();
            }
            let mut buf = [0u8; 4096];
            let n = self.read.read(&mut buf).await.ok()?;
            if n == 0 {
                return None;
            }
            for line in self.lines.push(&buf[..n]) {
                self.ready.push_back(line.ok()?);
            }
        }
    }

    /// Sends `msg` and returns the answer, a `history` in several lines as one.
    pub(super) async fn call(&mut self, msg: &ClientMsg) -> Option<ServerMsg> {
        self.send(msg).await.ok()?;
        let mut answer = self.recv().await?;
        while let ServerMsg::History { entries, more } = &mut answer
            && *more
        {
            let ServerMsg::History { entries: next, more: again } = self.recv().await? else { return None };
            entries.extend(next);
            *more = again;
        }
        Some(answer)
    }
}
