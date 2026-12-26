// Shared desktop socket operations via wtime's fixed native tool table.
// Keep the original errors. The higher WASI layer folds several into EIO.
namespace native;

import os;
import binary;
import platform.call;
import platform.files;
import backend;

fn bind_local(fd: i64) -> i64 {
    var addr: u8[16] = [0;16];
    addr[0] = if WINDOWS { 2 } else { 16 };
    addr[1] = if WINDOWS { 0 } else { 2 };
    addr[4] = 127;
    addr[7] = 1;
    return checked(wosapi::call(BIND, fd, wosapi::address(addr), 16));
}

fn listen() -> i64 {
    let fd = create();
    if fd < 0 { return fd; }
    var rc = bind_local(fd);
    if rc == 0 { rc = checked(wosapi::call(LISTEN, fd, 8)); }
    if rc < 0 {
        let _ = close(fd);
        return rc;
    }
    return fd;
}

fn endpoint(fd: i64, slot: i64, addr: u8[:]) -> i64 {
    var size: u8[4] = [16,0,0,0];
    return checked(wosapi::call(slot, fd, wosapi::address(addr), wosapi::address(size)));
}

fn port(fd: i64) -> i64 {
    var addr: u8[16] = [0;16];
    let rc = endpoint(fd, LOCAL, addr);
    if rc < 0 { return rc; }
    return (addr[2] as i64)*256 + addr[3];
}

fn read(fd: i64, data: u8[:]) -> i64 {
    return checked(wosapi::call(RECV, fd, wosapi::address(data), data.len, 0, 0, 0));
}
fn write(fd: i64, data: const u8[:]) -> i64 {
    return checked(wosapi::call(SEND, fd, wosapi::address(data), data.len, 0, 0, 0));
}
fn shutdown(fd: i64) -> i64 { checked(wosapi::call(SHUTDOWN, fd, 1)) }

fn notify(fd: i64) -> i64 {
    loop {
        let rc = write(fd, "!");
        if rc == -INTR { continue; }
        if rc == 1 || rc == -AGAIN { return 0; }
        return if rc == 0 { -PIPE } else { rc };
    }
}
fn drain(fd: i64) -> i64 {
    var data: u8[256] = [0;256];
    loop {
        let rc = read(fd, data);
        if rc > 0 || rc == -INTR { continue; }
        if rc == -AGAIN { return 0; }
        return if rc == 0 { -PIPE } else { rc };
    }
}

// Darwin pollfd uses 8 bytes. WSAPOLLFD uses 16, with 4 bytes of padding.
fn record(data: u8[:], fd: i64, writing: bool) {
    for i in WIDTH { data[i] = (fd >> (8*i)) as! u8; }
    if WINDOWS {
        if writing { data[8] = 16; } else { data[9] = 1; }
    } else {
        data[4] = if writing { 4 } else { 1 };
    }
}

fn poll(fd: i64, writing: bool, wake: i64, ms: i64) -> i64 {
    var raw: u8[39] = [0;39];
    let off = (8 - (wosapi::address(raw) & 7)) & 7;
    let data = raw[off..off+32];
    let stride = WIDTH*2;
    record(data, fd, writing);
    if wake >= 0 { record(data[stride..], wake, false); }
    let count = if wake >= 0 { 2 } else { 1 };
    let n = checked(wosapi::call(POLL, wosapi::address(data), count, ms));
    if n <= 0 { return n; }
    let a = binary::u16le(data, WIDTH+2);
    let b = binary::u16le(data, stride+WIDTH+2);
    if ((a | b) & NVAL) != 0 { return -BAD; }
    // Includes HUP and ERR. The actual I/O yields EOF or the native error.
    return if b != 0 { 2 } else { 1 };
}
