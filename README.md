# goose-host

A single-owner, nonblocking Goose host for IPv4 loopback TCP. [The example](src/echo.goose) uses [one API](src/host.goose) on Linux x86-64, macOS arm64 and Windows x64. No application code switches on the OS.

Experimental. Check each **native** job in [Loopback](../../actions/workflows/loopback.yml) for qualification. A successful build alone only verifies code generation. [goose-linux](https://github.com/mewhhaha/goose-linux) remains the Linux implementation in its original repository.

## Run it

Sign in to GitHub and open a successful [Loopback run on `main`](../../actions/workflows/loopback.yml?query=branch%3Amain). Download and extract the package for your machine. Run the command from the extracted directory.

| Target | Package | Self-test |
| --- | --- | --- |
| Linux x86-64-v2 or newer | `goose-host-linux-x64.tar.gz` | `./echo --check` |
| macOS arm64 | `goose-host-macos-arm64.tar.gz` | `./echo --check` |
| Windows x64 | `goose-host-windows-x64.zip` | `.\echo.exe --check` in PowerShell |

Omit `--check` to start the server. It prints `127.0.0.1:PORT` and accepts **one** client. Send arbitrary bytes to that address. For example, from a second shell with OpenBSD netcat, substitute the printed port in `printf 'hello\n' | nc -N 127.0.0.1 PORT`. On EOF the host finishes the echo, shuts down its write side, closes all handles and exits. The accept and idle deadlines are each 30 seconds.

These experimental CI packages expire after three days. Each contains run instructions, dependency licenses and checksums. CI runs the self-test on the extracted binary and checks a real echo through EOF before upload. The packages have no distribution signature or notarization.

### Build from source

Build on Linux x86-64-v2 or newer with Python 3.12+, curl and a network connection for the first build. No system Goose installation, C compiler or installed Wasm runtime is required.

```sh
python3 build.py
python3 tests/contract.py
build/echo
```

## Native paths

`python3 build.py all` uses SHA-256-verified releases of [goosew v2026.6-29](https://github.com/mewhhaha/goose-to-wasm/releases/tag/v2026.6-29) and [wtime-aot v0.18.55](https://github.com/mewhhaha/wtime/releases/tag/v0.18.55). It uses sparse memory64 data stacks for the echo and the original fixed regions for the build tools. It builds trusted linkers from [wtime](https://github.com/mewhhaha/wtime/tree/7f63f82672c5a792fc0517cf405eb9b6057dcd83). These internal interfaces allow raw OS calls and pointers. Use trusted sources only. All adapters are Goose, with no new C glue.

| Target | Build output | Native interfaces and dependencies |
| --- | --- | --- |
| Linux x86-64 | `build/echo`, static ELF | [goose-linux](https://github.com/mewhhaha/goose-linux/tree/83cfb769d43ca0da64b79d6b6a7ad69b26a19f1c/src/linux) TCP, poll and fd helpers. wtime runner socket operation 7 supplies shutdown. [One Goose extension](src/linux_runner.goose) sets TCP_NODELAY and TCP_NOTSENT_LOWAT through the runner's typed socket option binding. The ELF targets wtime’s x86-64-v2 baseline regardless of the build runner. No dynamic section. |
| macOS arm64 | `build/echo.macos.o`, then `build/echo` on Mac | wtime Mach-O writer and fixed Darwin call table, poll and per-socket SO_NOSIGPIPE. The final link uses libSystem. Check `otool -L` on the Mac. |
| Windows x64 | `build/echo.exe`, PE32+ | wtime PE linker and fixed Windows call table, Winsock and WSAPoll. Direct imports are kernel32, shell32, bcrypt, ntdll and ws2_32 DLLs. |

The build registers a fixed Linux operation for accepted streams only in the temporary copy of wtime's linker. It checks the pinned import table before adding the binding. The desktop adapters use wtime's platform slots directly to keep original OS errors that its WASI normalization would collapse. Each live Windows socket holds a Winsock startup reference. The platform selection and toolchain pins live in [build.py](build.py). The build uses disposable sources and keeps verified archives under `build/`.

To repeat CI, copy the target output into `build/` at the same revision on each native machine. On Apple Silicon with the command-line tools installed, link first.

```sh
xcrun ld -arch arm64 -platform_version macos 12.0 12.0 \
  -syslibroot "$(xcrun --show-sdk-path)" -lSystem -e _main \
  -o build/echo build/echo.macos.o
otool -L build/echo
```

Run `python3 tests/contract.py` on Linux and macOS, or `python tests/contract.py` on Windows. The workflow logs each native executable's size, checks the runner architecture, and inspects dependencies with readelf, otool or objdump. The intermediate `echo` artifact contains a Mac object. The `goose-host-macos-arm64` package contains the linked executable.

## Contract

- `listen()`, `accept(listener)` and `wakeup()` yield a `Result` with an owned `handle` on success. `port(listener)` returns the ephemeral port in `value`. All handles belong to one event-loop owner with 64 live slots. No concurrent mutation or close is supported.
- `close(h)` consumes the generation before releasing the OS resources, even on a close error. All copies become stale. Invalidated handles return `CLOSED`. A full table returns `FULL` after cleaning up newly acquired resources.
- `read(h, buf)` and `write(h, bytes, budget = 16384)` return a positive count in `value` on success. Both reject empty buffers. A write offers at most the given positive byte budget in one nonblocking send. Retain the suffix and retry after writable readiness when blocked. `shutdown(h)` half-closes the write side.
- The echo grows its buffer from 4 KiB to 32 KiB and then to 64 KiB only after full reads. It sends the entire suffix before reading again. After a short read the example waits for readiness before receiving again. After a full read it tries another receive immediately. The shared `READ_CHUNK` hint is 64 KiB on all three platforms. Accepted sockets use TCP_NODELAY so a final small fragment can follow an earlier send without waiting for its ACK. Linux also requests a 64 KiB `TCP_NOTSENT_LOWAT` threshold so the server waits sooner when the client stops reading. The threshold controls writability and leaves TCP buffer autotuning enabled. The actual send queue can exceed 64 KiB. Kernels that return `ENOPROTOOPT` keep their default behavior.
- `wait(h, writing, wake, deadline)` validates both handles, checks the absolute monotonic nanosecond deadline from `now()`, then checks the wake before polling one socket. A closed or empty handle returns `CLOSED`, a wrong kind returns `INVALID`, and expiry returns `TIMEOUT`. None consume a pending wake. Interruption retries with the remaining time. Poll rounds up to milliseconds and can return late. Readiness observed **at or after** the deadline returns `TIMEOUT`. OS failures still report their error. Readiness is a hint to retry I/O, including on hangup or error. This lets the caller read buffered bytes before EOF.
- `notify(wake)` sets one pending bit in that handle's generation. A burst before a valid, unexpired wait cancels exactly one such wait with `WOKEN`, even when the socket is already ready. The next wait can observe the unread data. Close discards the bit. All notifications come from the same owner before waiting. A wake allocates no socket or descriptor, and cannot interrupt an already blocking poll from another thread.
- Check `code` before using the payload. `WOULD_BLOCK`, `INTERRUPTED`, `TIMEOUT`, `RESET`, `EOF`, `INVALID` and `FAILED` are distinct. Reset includes broken-pipe and abort errors. `native_error` preserves the positive errno or Windows error for OS failures. Logical outcomes such as an elapsed deadline carry zero.

## Qualification

[The shared client](tests/contract.py) runs the executable against loopback only. It checks ordered binary fragments, FIN, abortive close including the exact native reset code, an idle timeout and a 12 MiB transfer. The client withholds reads until it observes a blocked server write. One test resumes, half-closes the sender and checks every byte through EOF. Two more keep the write blocked and exercise timeout and abort, checking the normalized result and OS code. The write fixture sends a known 32,769-byte pattern, checks the default 16 KiB bound and feeds the suffix through the echo loop with a 1,023-byte budget. This exercises partial progress independently of OS segmentation. The suite also checks both sides of the buffer and budget boundaries. The priority fixture holds one byte unread for 1,024 rounds of single and burst notifications, then checks for a quiet timeout. `build/echo --check` exercises would-block, deadline expiry, queued cancellation, pending wake reuse and isolation, double close, table exhaustion and recovery. Linux CI repeats it under a 72-descriptor limit.

## Paired measurements

Pushes to `main` build the [previously qualified echo](https://github.com/mewhhaha/goose-host/commit/060d64a4d73f1b9ba87e38118053e2e41b6fe9d3) from its own pinned sources alongside the current build. On each native runner the shared suite runs first. The comparison uses one client and ten rounds, alternating which executable runs first. Each job's summary shows the two commit IDs, measurements and percentage changes. To repeat locally, put the original executable in `build/baseline/` and run `python3 tests/bench.py build/baseline` (use `python` on Windows).

- Round trips use a persistent connection, a TCP_NODELAY client, two warm-ups per size and a byte check after each timed reply. The script reports pooled median, p95 and p99 latency for 5, 16,385 and 65,536 bytes over 5,120, 2,560 and 2,560 timed exchanges per build respectively.
- Each memory probe starts a fresh process and echoes a single 5-byte or 16,385-byte payload.
- A separate 256 MiB transfer sends concurrently with a verifying receiver. The report includes median end-to-end throughput, median whole-server CPU time for that transfer, median peak resident memory and executable size. Linux reads VmHWM before teardown, macOS uses wait4 and Windows reads peak working set. Timer resolution and memory accounting differ by OS.
- Compare builds within a job. Hosted scheduling and the Python client affect timings, so the suite checks correctness without imposing a speed threshold.

## Scope

File access, durability, locking, DNS, TLS, subprocesses, worker orchestration and production deployment are later work.
