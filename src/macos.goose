namespace native;

import binary;
import platform.call;
import platform.files;
import desktop;

const WINDOWS = false;
const WIDTH: i64 = 4;
const NVAL: u16 = 32;
const BAD: i64 = 9;
const INTR: i64 = 4;
const AGAIN: i64 = 35;
const RESET: i64 = 54;
const ABORT: i64 = 53;
const PIPE: i64 = 32;
const TIMEOUT: i64 = 60;

let BIND = wosapi::DARWIN_bind;
let LISTEN = wosapi::DARWIN_listen;
let LOCAL = wosapi::DARWIN_getsockname;
let RECV = wosapi::DARWIN_recvfrom;
let SEND = wosapi::DARWIN_sendto;
let SHUTDOWN = wosapi::DARWIN_shutdown;
let POLL = wosapi::DARWIN_poll;

// The private linker snapshots errno as -1000-errno.
fn checked(rc: i64) -> i64 { if rc < 0 { rc + 1000 } else { rc } }
fn close(fd: i64) -> i64 { checked(wosapi::call(wosapi::DARWIN_close, fd)) }
fn prepare(fd: i64) -> i64 {
    if fd < 0 { return fd; }
    var on: u8[4] = [1,0,0,0];
    var rc = checked(wosapi::call(wosapi::DARWIN_fcntl, fd, 2, 1)); // FD_CLOEXEC
    if rc == 0 { rc = checked(wosapi::call(wosapi::DARWIN_fcntl, fd, 4, 4)); } // O_NONBLOCK
    if rc == 0 {
        rc = checked(wosapi::call(wosapi::DARWIN_setsockopt, fd, 65535, 0x1022, wosapi::address(on), 4));
    }
    if rc < 0 {
        let _ = close(fd);
        return rc;
    }
    return fd;
}
fn create() -> i64 { prepare(checked(wosapi::call(wosapi::DARWIN_socket, 2, 1, 0))) }
fn accept(fd: i64) -> i64 { prepare(checked(wosapi::call(wosapi::DARWIN_accept, fd, 0, 0))) }
fn pair() -> i64,i64 {
    var data: u8[8] = [0;8];
    let rc = checked(wosapi::call(wosapi::DARWIN_socketpair, 1, 1, 0, wosapi::address(data)));
    if rc < 0 { return rc, -1; }
    let a = prepare(binary::u32le(data, 0));
    let b = prepare(binary::u32le(data, 4));
    if a >= 0 && b >= 0 { return a, b; }
    if a >= 0 { let _ = close(a); }
    if b >= 0 { let _ = close(b); }
    return if a < 0 { a } else { b }, -1;
}
