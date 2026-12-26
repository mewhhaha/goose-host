// Shared desktop socket operations via wtime's fixed native tool table.
// Keep the original errors. The higher WASI layer folds several into EIO.
namespace native;

import binary;
import platform.call;
import platform.files;
import backend;

const READ_CHUNK: i64 = 65536;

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

fn port(fd: i64) -> i64 {
    var addr: u8[16] = [0;16];
    var size: u8[4] = [16,0,0,0];
    let rc = checked(wosapi::call(LOCAL, fd, wosapi::address(addr), wosapi::address(size)));
    if rc < 0 { return rc; }
    return (addr[2] as i64)*256 + addr[3];
}

fn no_delay(fd: i64) -> i64 {
    var on: u8[4] = [1,0,0,0];
    return checked(wosapi::call(SETOPT, fd, 6, 1, wosapi::address(on), 4));
}

fn read(fd: i64, data: u8[:]) -> i64 {
    return checked(wosapi::call(RECV, fd, wosapi::address(data), data.len, 0, 0, 0));
}
fn write(fd: i64, data: const u8[:]) -> i64 {
    return checked(wosapi::call(SEND, fd, wosapi::address(data), data.len, 0, 0, 0));
}
fn shutdown(fd: i64) -> i64 { checked(wosapi::call(SHUTDOWN, fd, 1)) }

// Darwin pollfd uses 8 bytes. WSAPOLLFD uses 16, with 4 bytes of padding.
fn poll(fd: i64, writing: bool, ms: i64) -> i64 {
    var raw: u8[23] = [0;23];
    let off = (8 - (wosapi::address(raw) & 7)) & 7;
    let data = raw[off..off+16];
    for i in WIDTH { data[i] = (fd >> (8*i)) as! u8; }
    if WINDOWS {
        if writing { data[8] = 16; } else { data[9] = 1; }
    } else {
        data[4] = if writing { 4 } else { 1 };
    }
    let n = checked(wosapi::call(POLL, wosapi::address(data), 1, ms));
    if n <= 0 { return n; }
    // Includes HUP and ERR. The actual I/O yields EOF or the native error.
    return if (binary::u16le(data, WIDTH+2) & NVAL) != 0 { -BAD } else { 1 };
}
