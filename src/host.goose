namespace host;

import os;
import backend;

// Suggested capacity for a streaming reader. Callers may use any valid slice.
const READ_CHUNK: i64 = native::READ_CHUNK;

const OK: i64 = 0;
const WOULD_BLOCK: i64 = 1;
const TIMEOUT: i64 = 2;
const RESET: i64 = 3;
const EOF: i64 = 4;
const CLOSED: i64 = 5;
const INVALID: i64 = 6;
const INTERRUPTED: i64 = 7;
const WOKEN: i64 = 8;
const FAILED: i64 = 9;
const FULL: i64 = 10;

// One event-loop owner. Handles are generation-checked references, never
// native descriptors. Even copies of a consumed handle become invalid.
struct Handle { id: i64 = 0 }
struct Result {
    code: i64 = 0,
    native_error: i64 = 0,
    value: i64 = 0,
    handle: Handle = Handle {},
}
const LISTENER: i64 = 1;
const STREAM: i64 = 2;
const WAKE: i64 = 3;
struct Slot {
    id: i64 = 0,
    kind: i64 = 0,
    fd: i64 = -1,
    pending: bool = false,
}
const CAPACITY = 64;
var slots: Slot[64] = [Slot {}; 64];
var serial: i64 = 0;

fn status(code: i64) -> Result { Result { code: code, .. } }
fn result(rc: i64) -> Result {
    if rc >= 0 { return Result { value: rc, .. }; }
    let e = -rc;
    var code = FAILED;
    if e == native::AGAIN { code = WOULD_BLOCK; }
    if e == native::INTR { code = INTERRUPTED; }
    if e == native::RESET || e == native::ABORT || e == native::PIPE { code = RESET; }
    if e == native::TIMEOUT { code = TIMEOUT; }
    return Result { code: code, native_error: e, .. };
}

fn lookup(h: Handle) -> i64 {
    if h.id <= 0 { return -1; }
    let index = h.id % CAPACITY;
    return if slots[index].id == h.id { index } else { -1 };
}

fn own(kind: i64, fd: i64) -> Result {
    if kind != WAKE && fd < 0 { return result(fd); }
    for i in CAPACITY {
        if serial == 0x7fffffffffffffff { break; }
        serial += 1;
        let index = serial % CAPACITY;
        if slots[index].id != 0 { continue; }
        slots[index] = Slot { id: serial, kind: kind, fd: fd, .. };
        return Result { handle: Handle { id: serial }, .. };
    }
    if fd >= 0 { let _ = native::close(fd); }
    return status(FULL);
}

fn close(h: Handle) -> Result {
    let i = lookup(h);
    if i < 0 { return status(CLOSED); }
    let slot = slots[i];
    slots[i] = Slot {};
    if slot.kind == WAKE { return status(OK); }
    return result(native::close(slot.fd));
}

fn listen() -> Result { own(LISTENER, native::listen()) }
fn port(h: Handle) -> Result {
    let i = lookup(h);
    if i < 0 { return status(CLOSED); }
    if slots[i].kind != LISTENER { return status(INVALID); }
    return result(native::port(slots[i].fd));
}
fn accept(h: Handle) -> Result {
    let i = lookup(h);
    if i < 0 { return status(CLOSED); }
    if slots[i].kind != LISTENER { return status(INVALID); }
    let fd = native::accept(slots[i].fd);
    if fd < 0 { return result(fd); }
    // A reply may straddle reads or require several successful sends.
    // Avoid waiting for an ACK before sending its final short fragment.
    let rc = native::no_delay(fd);
    if rc < 0 {
        let _ = native::close(fd);
        return result(rc);
    }
    return own(STREAM, fd);
}
fn read(h: Handle, data: u8[:]) -> Result {
    let i = lookup(h);
    if i < 0 { return status(CLOSED); }
    if slots[i].kind != STREAM || data.len == 0 || data.len > 2147483647 { return status(INVALID); }
    let n = native::read(slots[i].fd, data);
    return if n == 0 { status(EOF) } else { result(n) };
}
fn write(h: Handle, data: const u8[:], budget: i64 = 16384) -> Result {
    let i = lookup(h);
    if i < 0 { return status(CLOSED); }
    if slots[i].kind != STREAM || data.len == 0 || data.len > 2147483647 { return status(INVALID); }
    // Bound the bytes offered per turn even on a permanently writable stream.
    // The caller retains the suffix on both short sends and WOULD_BLOCK.
    if budget <= 0 { return status(INVALID); }
    let offered = if data.len > budget { budget } else { data.len };
    let n = native::write(slots[i].fd, data[..offered]);
    return if n == 0 { status(FAILED) } else { result(n) };
}
fn shutdown(h: Handle) -> Result {
    let i = lookup(h);
    if i < 0 { return status(CLOSED); }
    if slots[i].kind != STREAM { return status(INVALID); }
    return result(native::shutdown(slots[i].fd));
}
// Only this owner can call notify. Keeping the signal in the generation
// makes it immediately observable and leaves no in-flight bytes to drain.
fn wakeup() -> Result { own(WAKE, -1) }
fn notify(h: Handle) -> Result {
    let i = lookup(h);
    if i < 0 { return status(CLOSED); }
    if slots[i].kind != WAKE { return status(INVALID); }
    slots[i].pending = true;
    return status(OK);
}
fn now() -> i64 { clock_ns() }

// Poll takes milliseconds and can return late even for a ready socket.
// Compare the time readiness was observed, with expiry winning a tie.
fn observed_ready(h: Handle, deadline: i64, observed: i64) -> Result {
    if observed >= deadline { return status(TIMEOUT); }
    return Result { handle: h, .. };
}

// A wake cancels the wait only. There is no retained registration, so a
// subsequent wait always takes a fresh snapshot of both generations.
fn wait(h: Handle, writing: bool, wake: Handle, deadline: i64) -> Result {
    let i = lookup(h);
    let w = lookup(wake);
    if i < 0 || w < 0 { return status(CLOSED); }
    if slots[w].kind != WAKE || slots[i].kind == WAKE ||
       (writing && slots[i].kind != STREAM) { return status(INVALID); }
    loop {
        let start = now();
        if start >= deadline { return status(TIMEOUT); }
        if slots[w].pending {
            slots[w].pending = false;
            return status(WOKEN);
        }
        let left = deadline - start;
        let ms = if left > 2147483647000000 { 2147483647 } else { 1 + (left-1)/1000000 };
        let rc = native::poll(slots[i].fd, writing, ms);
        if rc == 0 || rc == -native::INTR { continue; }
        if rc < 0 { return result(rc); }
        return observed_ready(h, deadline, now());
    }
}
