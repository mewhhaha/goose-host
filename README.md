# goose-host

Experimental native host layer for Goose on Linux, macOS, and Windows. One application-facing API, with an implementation and executable tests for each platform.

**Status:** Design scaffold. No backend has passed this repository's contract tests yet. [goose-linux](https://github.com/mewhhaha/goose-linux) remains the existing Linux implementation and is not being moved or deprecated. [wtime](https://github.com/mewhhaha/wtime) remains the Wasm runtime and AOT toolchain.

## First slice

Build the same loopback echo program on Linux x86-64, macOS arm64, and Windows x64, using each platform's native host path. Adapt or reference existing implementations where possible; don't copy the DD runtime or create another Wasm runtime. Start with one owner/event loop, no worker pool.

| Area | Shared contract |
| --- | --- |
| TCP | Listen on loopback with an ephemeral port, nonblocking accept, partial reads and writes, ordered bytes, explicit shutdown and close. |
| Readiness | Wait on sockets and an explicit wake source with a monotonic deadline. Normalize readiness and close/error behavior at the boundary, rather than exposing kernel-specific event flags. |
| Owned handles | Close once. A closed handle must never deliver a stale event to its replacement. All failed creations and cancellations release their resources. |
| Errors | Distinguish would-block, timeout, reset and EOF. Preserve the native error for diagnosis. Never report a missing capability as success. |

Linux starts from the existing goose-linux host. macOS and Windows should reuse what wtime can already supply; document what still requires an OS adapter or additional runtime support. Build output and dynamic dependencies are reported separately for each platform. “Native” does not imply “no system libraries.”

## Qualification

Run the same behavioral suite on actual Linux, macOS and Windows runners. Check split reads/writes, backpressure, EOF/reset, deadline expiry, wakeup, cancellation and repeated open/close. Use only loopback in automated tests. Cross-compilation is useful, but does not count as a runtime pass. Once those checks are green, compare baseline and candidate at matched payloads and concurrency, reporting latency, CPU, peak memory and artifact size.

## Later

Add root-scoped file access and positional I/O as the second slice. Specify durability and locking separately before adopting this in SQLite or DD. Keep platform-specific optimizations behind tested semantics. DNS, TLS, subprocesses, worker orchestration, and production deployment are out of scope for the first slice.
