# waaagh-builds

The local build scheduler's rules: admission, the lending ledger, adapters, history and the socket protocol. No I/O.

The design is [docs/build-scheduler.md](../../docs/build-scheduler.md).

An internal crate of [waaagh](https://github.com/tinkworks/waaagh): its API follows what the
rest of the workspace needs and may change
in any release. It is not meant as a standalone library.
