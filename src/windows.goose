namespace native;

import platform.call;
import platform.files;
import desktop;

const WINDOWS = true;
const WIDTH: i64 = 8;
const NVAL: u16 = 4;
const BAD: i64 = 10038;
const INTR: i64 = 10004;
const AGAIN: i64 = 10035;
const RESET: i64 = 10054;
const ABORT: i64 = 10053;
const PIPE: i64 = 10058;
const TIMEOUT: i64 = 10060;

let SETOPT = wosapi::WINDOWS_setsockopt;
let BIND = wosapi::WINDOWS_bind;
let LISTEN = wosapi::WINDOWS_listen;
let LOCAL = wosapi::WINDOWS_getsockname;
let RECV = wosapi::WINDOWS_recvfrom;
let SEND = wosapi::WINDOWS_sendto;
let SHUTDOWN = wosapi::WINDOWS_shutdown;
let POLL = wosapi::WINDOWS_WSAPoll;

fn last() -> i64 { -(wosapi::call(wosapi::WINDOWS_WSAGetLastError) & 0xffffffff) }
fn checked(rc: i64) -> i64 {
    return if (rc & 0xffffffff) == 0xffffffff { last() } else { rc & 0xffffffff };
}

// One successful startup per owned socket, including accepted sockets.
// Socket results are pointer-sized, unlike the int results above.
fn start() -> i64 {
    var raw: u8[415] = [0;415];
    let off = (8 - (wosapi::address(raw) & 7)) & 7;
    return -(wosapi::call(wosapi::WINDOWS_WSAStartup, 0x202, wosapi::address(raw[off..])) & 0xffffffff);
}
fn cleanup(rc: i64) -> i64 {
    let done = checked(wosapi::call(wosapi::WINDOWS_WSACleanup));
    return if rc < 0 { rc } else { done };
}
fn close(fd: i64) -> i64 { cleanup(checked(wosapi::call(wosapi::WINDOWS_closesocket, fd))) }
fn prepare(fd: i64, accepted: bool) -> i64 {
    if fd == -1 { return cleanup(last()); }
    var on: u8[4] = [1,0,0,0];
    var rc = checked(wosapi::call(wosapi::WINDOWS_ioctlsocket, fd, 0x8004667e, wosapi::address(on)));
    if rc == 0 && !accepted {
        // SO_EXCLUSIVEADDRUSE before binding the listener.
        rc = checked(wosapi::call(SETOPT, fd, 65535, 0xfffffffb, wosapi::address(on), 4));
    }
    if rc == 0 && accepted && (wosapi::call(wosapi::WINDOWS_SetHandleInformation, fd, 1, 0) & 0xffffffff) == 0 {
        rc = -(wosapi::call(wosapi::WINDOWS_GetLastError) & 0xffffffff);
    }
    if rc < 0 {
        let _ = close(fd);
        return rc;
    }
    return fd;
}
fn create() -> i64 {
    let rc = start();
    if rc < 0 { return rc; }
    return prepare(wosapi::call(wosapi::WINDOWS_WSASocketW, 2, 1, 0, 0, 0, 0x81), false);
}
fn accept(fd: i64) -> i64 {
    // The listener's reference covers accept, including WOULD_BLOCK.
    // Only a new socket needs its own reference.
    let peer = wosapi::call(wosapi::WINDOWS_accept, fd, 0, 0);
    if peer == -1 { return last(); }
    let rc = start();
    if rc < 0 {
        let _ = wosapi::call(wosapi::WINDOWS_closesocket, peer);
        return rc;
    }
    return prepare(peer, true);
}
