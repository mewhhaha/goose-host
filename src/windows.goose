namespace native;

import os;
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
        // SO_EXCLUSIVEADDRUSE before binding either end of a wake channel.
        rc = checked(wosapi::call(wosapi::WINDOWS_setsockopt, fd, 65535, 0xfffffffb, wosapi::address(on), 4));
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
    let rc = start();
    if rc < 0 { return rc; }
    return prepare(wosapi::call(wosapi::WINDOWS_accept, fd, 0, 0), true);
}

// As in wtime's tool/channel.goose, verify both endpoints. A different
// loopback client racing the connect must never become our wake source.
fn connect_pair(listener: i64, sender: i64) -> i64 {
    var src: u8[16] = [0;16];
    var dest: u8[16] = [0;16];
    var addr: u8[16] = [0;16];
    var rc = bind_local(sender);
    if rc == 0 { rc = endpoint(sender, LOCAL, src); }
    if rc == 0 { rc = endpoint(listener, LOCAL, dest); }
    if rc < 0 { return rc; }
    rc = checked(wosapi::call(wosapi::WINDOWS_connect, sender, wosapi::address(dest), 16));
    if rc != 0 && rc != -AGAIN { return rc; }
    let deadline = clock_ns()+2000000000;
    loop {
        let left = deadline-clock_ns();
        if left <= 0 { return -TIMEOUT; }
        let ready = poll(listener, false, -1, 1+(left-1)/1000000);
        if ready == 0 || ready == -INTR { continue; }
        if ready < 0 { return ready; }
        let peer = accept(listener);
        if peer == -AGAIN || peer == -INTR { continue; }
        if peer < 0 { return peer; }
        rc = endpoint(peer, wosapi::WINDOWS_getpeername, addr);
        if rc == 0 && addr[..8] == src[..8] {
            rc = endpoint(sender, wosapi::WINDOWS_getpeername, addr);
            if rc == 0 && addr[..8] == dest[..8] { return peer; }
        }
        let _ = close(peer);
        if rc < 0 { return rc; }
    }
}
fn pair() -> i64,i64 {
    let listener = listen();
    if listener < 0 { return listener, -1; }
    let sender = create();
    let peer = if sender < 0 { sender } else { connect_pair(listener, sender) };
    let _ = close(listener);
    if peer < 0 {
        if sender >= 0 { let _ = close(sender); }
        return peer, -1;
    }
    return peer, sender;
}
