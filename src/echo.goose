import std;
import os;
import host;

fn report(op: const u8[:], r: host::Result) -> bool {
    if r.code == host::OK { return true; }
    var line: u8[>..] = [];
    format(line, op, " code=", r.code, " native=", r.native_error, "\n");
    write_stderr(line);
    return false;
}

fn ready(h: host::Handle, writing: bool, wake: host::Handle, deadline: i64) -> bool {
    let r = host::wait(h, writing, wake, deadline);
    return report("wait", r) && r.handle.id == h.id;
}

struct Transfer {
    peer: host::Handle,
    wake: host::Handle,
    idle: i64,
    deadline: i64,
    blocked: bool = false,
}

// Keep the suffix on a partial send. A writable indication is only a
// hint, so neither that indication nor a failed send extends the deadline.
fn send_all(t: Transfer&, data: const u8[:], budget: i64) -> bool {
    var sent: i64 = 0;
    while sent < data.len {
        let w = host::write(t.peer, data[sent..], budget);
        if w.code == host::WOULD_BLOCK || w.code == host::INTERRUPTED {
            if !t.blocked && w.code == host::WOULD_BLOCK {
                write_stderr("write would block\n");
                t.blocked = true;
            }
            if !ready(t.peer, true, t.wake, t.deadline) { return false; }
            continue;
        }
        if !report("write", w) { return false; }
        if w.value <= 0 || w.value > budget || w.value > data.len-sent {
            write_stderr("write outside offered range\n");
            return false;
        }
        sent += w.value;
        t.deadline = host::now()+t.idle;
    }
    return true;
}

// Grow only after sending the entire previous read. Use the backend's
// streaming size for consecutive full reads. After a gap, let one receive
// take a whole buffer again to avoid splitting a request across sends.
fn exchange(t: Transfer&) -> bool {
    var data: u8[>..] = [];
    data.resize(4096, 0);
    var limit = data.len;
    loop {
        let r = host::read(t.peer, data[..limit]);
        if r.code == host::EOF { return report("shutdown", host::shutdown(t.peer)); }
        if r.code == host::WOULD_BLOCK || r.code == host::INTERRUPTED {
            limit = data.len;
            if !ready(t.peer, false, t.wake, t.deadline) { return false; }
            continue;
        }
        if !report("read", r) { return false; }
        t.deadline = host::now()+t.idle;
        if !send_all(t, data[..r.value], limit) { return false; }
        if r.value < limit {
            // A short read often drains the queue. Poll before retrying.
            limit = data.len;
            if !ready(t.peer, false, t.wake, t.deadline) { return false; }
        } else if data.len < 65536 {
            data.resize(if data.len == 4096 { 32768 } else { 65536 }, 0);
            limit = data.len;
        } else {
            limit = host::READ_CHUNK;
        }
    }
}

// Use a known buffer, independent of how TCP happens to split reads. The
// default cap must leave a suffix. Force several more sends through the
// same loop as the echo using a small, deliberately uneven byte budget.
fn check_writes(t: Transfer&) -> bool {
    var data: u8[32769] = [0;32769];
    for i in data.len { data[i] = i as! u8; }
    if host::write(t.peer, data, 0).code != host::INVALID ||
       host::write(t.peer, data, -1).code != host::INVALID ||
       host::write(t.peer, "").code != host::INVALID { return false; }
    loop {
        let w = host::write(t.peer, data);
        if w.code == host::WOULD_BLOCK || w.code == host::INTERRUPTED {
            if !ready(t.peer, true, t.wake, t.deadline) { return false; }
            continue;
        }
        if !report("default write", w) || w.value <= 0 || w.value > 16384 { return false; }
        t.deadline = host::now()+t.idle;
        return send_all(t, data[w.value..], 1023) && report("shutdown", host::shutdown(t.peer));
    }
}

// Leave a byte unread so the socket is continuously ready, independently
// of the timing of either the client or the notification transport.
fn check_priority(peer: host::Handle, wake: host::Handle) -> bool {
    let deadline = host::now()+10000000000;
    if !ready(peer, false, wake, deadline) { return false; }
    if host::wait(peer, false, wake, host::now()).code != host::TIMEOUT {
        write_stderr("expired deadline lost to a readable socket\n");
        return false;
    }
    for i in 1024 {
        let signals = if i%2 == 0 { 1 } else { 8 };
        for j in signals {
            if !report("notify", host::notify(wake)) { return false; }
        }
        let first = host::wait(peer, false, wake, deadline);
        if first.code != host::WOKEN {
            var line: u8[>..] = [];
            format(line, "wake lost priority at round ", i, " code=", first.code, "\n");
            write_stderr(line);
            return false;
        }
        if !ready(peer, false, wake, deadline) {
            write_stderr("expected unread byte after one wake\n");
            return false;
        }
    }
    var marker: u8[1] = [0];
    if host::read(peer, marker).value != 1 || marker[0] != 33 { return false; }
    // The client keeps the connection open without sending more bytes.
    if host::wait(peer, false, wake, host::now()+100000000).code != host::TIMEOUT {
        write_stderr("unexpected wake after consuming the marker\n");
        return false;
    }
    return report("shutdown", host::shutdown(peer));
}

fn serve(listener: host::Handle, wake: host::Handle, idle: i64, priority: bool, writes: bool) -> bool {
    let port = host::port(listener);
    if !report("port", port) || port.value == 0 { return false; }
    var line: u8[>..] = [];
    format(line, "127.0.0.1:", port.value, "\n");
    write_stdout(line);
    let deadline = host::now()+30000000000;
    loop {
        let a = host::accept(listener);
        if a.code == host::WOULD_BLOCK || a.code == host::INTERRUPTED {
            if !ready(listener, false, wake, deadline) { return false; }
            continue;
        }
        if !report("accept", a) { return false; }
        var t = Transfer { peer: a.handle, wake: wake, idle: idle, deadline: host::now()+idle, .. };
        let ok = if priority { check_priority(a.handle, wake) }
                 else if writes { check_writes(t) }
                 else { exchange(t) };
        return report("close peer", host::close(a.handle)) && ok;
    }
}

fn check(listener: host::Handle, wake: host::Handle) -> bool {
    // Exercise both sides of the post-poll cutoff without relying on a
    // particular clock tick, scheduler delay or millisecond timer rounding.
    if host::observed_ready(listener, 10, 9).code != host::OK ||
       host::observed_ready(listener, 10, 10).code != host::TIMEOUT ||
       host::observed_ready(listener, 10, 11).code != host::TIMEOUT {
        write_stderr("deadline tie policy failed\n");
        return false;
    }
    let empty = host::Handle {};
    let future = host::now()+1000000000;
    if host::wait(empty, false, wake, future).code != host::CLOSED ||
       host::wait(listener, false, empty, future).code != host::CLOSED ||
       host::wait(wake, false, wake, future).code != host::INVALID ||
       host::wait(listener, false, listener, future).code != host::INVALID ||
       host::notify(listener).code != host::INVALID ||
       host::accept(wake).code != host::INVALID {
        write_stderr("empty or wrong-kind handle accepted\n");
        return false;
    }
    let a = host::accept(listener);
    if a.code != host::WOULD_BLOCK || a.native_error == 0 {
        write_stderr("expected would block with native error\n");
        return false;
    }
    let deadline = host::now()+30000000;
    if host::wait(listener, false, wake, deadline).code != host::TIMEOUT || host::now() < deadline {
        write_stderr("early deadline\n");
        return false;
    }
    if !report("notify", host::notify(wake)) { return false; }
    let cancelled = host::wait(listener, false, wake, host::now()+2000000000);
    if cancelled.code != host::WOKEN {
        write_stderr("expected wake\n");
        return false;
    }
    if host::wait(listener, false, wake, host::now()+20000000).code != host::TIMEOUT { return false; }

    // A burst on an idle socket cancels one valid wait. A rejected or
    // already expired wait must leave that cancellation pending.
    for i in 256 {
        if !report("burst", host::notify(wake)) { return false; }
    }
    let other = host::wakeup();
    if !report("another wake", other) { return false; }
    let isolated = host::wait(listener, false, other.handle, host::now()+10000000);
    if !report("close other", host::close(other.handle)) || isolated.code != host::TIMEOUT {
        write_stderr("wakes were not isolated\n");
        return false;
    }
    if host::wait(listener, false, other.handle, host::now()+1000000000).code != host::CLOSED ||
       host::wait(listener, true, wake, host::now()+1000000000).code != host::INVALID ||
       host::wait(listener, false, wake, host::now()).code != host::TIMEOUT ||
       host::wait(listener, false, wake, host::now()+2000000000).code != host::WOKEN {
        write_stderr("lost pending burst\n");
        return false;
    }
    if host::wait(listener, false, wake, host::now()+100000000).code != host::TIMEOUT {
        write_stderr("spurious wake after coalesced burst\n");
        return false;
    }

    // Force slot reuse. Closing a pending wake must
    // neither wake its successor nor let a stale reference close it.
    var previous: host::Handle[64] = [host::Handle {};64];
    for i in 128 {
        let next = host::wakeup();
        if !report("create wake", next) { return false; }
        let slot = next.handle.id % host::CAPACITY;
        let old = previous[slot];
        let stale = host::notify(old).code == host::CLOSED &&
                    host::close(old).code == host::CLOSED &&
                    host::wait(listener, false, old, host::now()+1000000).code == host::CLOSED;
        let clean = host::wait(listener, false, next.handle, host::now()+1000000).code == host::TIMEOUT;
        let signalled = report("notify before close", host::notify(next.handle));
        let closed = report("close wake", host::close(next.handle));
        if !stale || !clean || !signalled || !closed || host::close(next.handle).code != host::CLOSED {
            return false;
        }
        previous[slot] = next.handle;
    }
    var many: host::Handle[62] = [host::Handle {};62];
    var count: i64 = 0;
    for i in many.len {
        let r = host::listen();
        if !report("fill", r) { break; }
        many[i] = r.handle;
        count += 1;
    }
    var ok = count == many.len;
    if ok {
        for i in 24 {
            let extra = if i%2 == 0 { host::listen() } else { host::wakeup() };
            if extra.code == host::OK { let _ = host::close(extra.handle); }
            if extra.code != host::FULL { ok = false; break; }
        }
    }
    for i in count {
        if host::close(many[i]).code != host::OK { ok = false; }
    }
    if !ok { write_stderr("capacity check failed\n"); return false; }
    let fresh = host::wakeup();
    if !report("wake after full", fresh) { return false; }
    let quiet = host::wait(listener, false, fresh.handle, host::now()+10000000);
    if !report("close fresh", host::close(fresh.handle)) || quiet.code != host::TIMEOUT { return false; }
    let replacement = host::listen();
    if !report("replacement", replacement) { return false; }
    let stale = host::port(many[0]).code == host::CLOSED && host::close(many[0]).code == host::CLOSED;
    return report("close replacement", host::close(replacement.handle)) && stale;
}

fn main() {
    let argv = args();
    let checking = argv.len == 2 && argv[1] == "--check";
    let short = argv.len == 2 && argv[1] == "--short-idle";
    let priority = argv.len == 2 && argv[1] == "--check-priority";
    let writes = argv.len == 2 && argv[1] == "--check-writes";
    if argv.len > 1 && !checking && !short && !priority && !writes {
        write_stderr("usage: echo [--check | --check-priority | --check-writes | --short-idle]\n");
        exit(2);
    }
    let listener = host::listen();
    if !report("listen", listener) { exit(1); }
    let wake = host::wakeup();
    if !report("wake", wake) {
        let _ = host::close(listener.handle);
        exit(1);
    }
    let ok = if checking { check(listener.handle, wake.handle) }
             else { serve(listener.handle, wake.handle, if short { 150000000 } else { 30000000000 }, priority, writes) };
    let a = report("close wake", host::close(wake.handle));
    let b = report("close listener", host::close(listener.handle));
    if !ok || !a || !b { exit(1); }
    if checking { write_stdout("lifetime, deadline, cancellation and wake passed\n"); }
}
