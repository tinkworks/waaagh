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
pub(super) struct Unavailable(pub(super) String);

impl Conn {
    /// Connects to `sock` and exchanges `hello`.
    pub(super) async fn open(sock: &Path) -> Result<Conn, Unavailable> {
        let stream = UnixStream::connect(sock).await.map_err(|e| Unavailable(format!("{}: {e}", sock.display())))?;
        let (read, write) = stream.into_split();
        let mut c = Conn { read, write, lines: LineBuf::default(), ready: std::collections::VecDeque::default(), boot: String::new() };
        c.send(&ClientMsg::Hello).await.map_err(|e| Unavailable(e.to_string()))?;
        match tokio::time::timeout(HELLO_WAIT, c.recv()).await {
            Ok(Some(ServerMsg::Hello { boot })) => {
                c.boot = boot;
                Ok(c)
            }
            Ok(Some(other)) => Err(Unavailable(format!("the daemon answered hello with {other:?}"))),
            Ok(None) => Err(Unavailable("the daemon closed the connection".into())),
            Err(_) => Err(Unavailable(format!("no hello from the daemon within {}s", HELLO_WAIT.as_secs()))),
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

    /// Sends `msg` and returns the answer.
    pub(super) async fn call(&mut self, msg: &ClientMsg) -> Option<ServerMsg> {
        self.send(msg).await.ok()?;
        self.recv().await
    }
}
