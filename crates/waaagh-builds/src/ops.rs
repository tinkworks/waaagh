//! The operations table (docs/build-scheduler.md, section 2): one row per operation, served to the
//! CLI and, from milestone 4, read-only plus `cancel` and `uninstall` to MCP.

/// One operation of the daemon.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Op {
    /// The `op` of its message.
    pub name: &'static str,
    /// The CLI command that sends it, or what sends it.
    pub cli: &'static str,
    /// The MCP tool, if MCP serves it.
    pub mcp: Option<&'static str>,
    /// What it takes.
    pub input: &'static str,
    /// What it answers.
    pub output: &'static str,
}

/// Every operation, in the doc's order.
pub const OPS: &[Op] = &[
    Op { name: "request", cli: "waaagh build run -- CMD", mcp: None, input: "the request", output: "granted or queued" },
    Op { name: "start", cli: "(by run)", mcp: None, input: "id, pgid", output: "ok" },
    Op { name: "end", cli: "(by run)", mcp: None, input: "id, exit_code", output: "ok" },
    Op { name: "cancel", cli: "waaagh build cancel ID|--lane L", mcp: Some("build_cancel"), input: "id or lane", output: "ok, or running" },
    Op {
        name: "status",
        cli: "waaagh build status ID|--lane L",
        mcp: Some("build_status"),
        input: "id or lane",
        output: "one grant or waiter",
    },
    Op {
        name: "queue",
        cli: "waaagh build queue [--json]",
        mcp: Some("build_queue"),
        input: "",
        output: "every grant and waiter; cores promised, granted and used; the daemon's cost",
    },
    Op {
        name: "history",
        cli: "waaagh build history [--repo R]",
        mcp: Some("build_history"),
        input: "repo, key",
        output: "learned time and peak per key",
    },
    Op {
        name: "forget",
        cli: "waaagh build history forget KEY [--over-mb N]",
        mcp: None,
        input: "key, over_mb",
        output: "how many runs went",
    },
    Op {
        name: "summary",
        cli: "waaagh build summary [--since T]",
        mcp: Some("build_summary"),
        input: "since",
        output: "grants, their waits and what they waited for, how busy the cores were, builds without a grant",
    },
    Op { name: "shutdown", cli: "waaagh build shutdown [--when-idle]", mcp: None, input: "when_idle", output: "ok" },
    Op {
        name: "uninstall",
        cli: "waaagh build uninstall",
        mcp: Some("build_uninstall"),
        input: "",
        output: "the launchd agent removed, or none there",
    },
];

/// The operations the CLI does itself, without the daemon: no message of the protocol.
pub const LOCAL: &[&str] = &["summary", "uninstall"];

/// The operation named `name`.
pub fn find(name: &str) -> Option<&'static Op> {
    OPS.iter().find(|op| op.name == name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{ClientMsg, GrantId, Target, encode};

    #[test]
    fn mcp_is_read_only_plus_cancel_and_uninstall() {
        let mcp: Vec<&str> = OPS.iter().filter(|op| op.mcp.is_some()).map(|op| op.name).collect();
        assert_eq!(mcp, ["cancel", "status", "queue", "history", "summary", "uninstall"]);
    }

    #[test]
    fn every_client_message_but_hello_is_an_operation_of_the_table() {
        let id = GrantId::new("1", 1);
        let msgs = [
            ClientMsg::Request(Box::default()),
            ClientMsg::Start { id: id.clone(), pgid: 1 },
            ClientMsg::End { id: id.clone(), exit_code: 0 },
            ClientMsg::Cancel { target: Target::Id(id.clone()) },
            ClientMsg::Status { target: Target::Id(id) },
            ClientMsg::Queue,
            ClientMsg::History { repo: None, key: None },
            ClientMsg::Forget { key: String::new(), over_mb: None },
            ClientMsg::Shutdown { when_idle: false },
        ];
        let names: Vec<String> = msgs
            .iter()
            .map(|m| {
                let v: serde_json::Value = serde_json::from_slice(&encode(m)).expect("json");
                v["op"].as_str().expect("op").to_owned()
            })
            .collect();
        let table: Vec<&str> = OPS.iter().map(|op| op.name).filter(|n| !LOCAL.contains(n)).collect();
        assert_eq!(names, table);
        assert!(LOCAL.iter().all(|n| find(n).is_some()), "a local operation is a row too");
        assert!(find("queue").is_some() && find("hello").is_none());
    }
}
