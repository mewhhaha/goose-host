namespace native;

import linux.fd;
import linux.tcp;
import linux.poll;
import linux.socket;

// Stay below the 64 KiB boundary on Linux loopback while keeping the
// number of sends low. This is a buffer sizing hint, not an I/O limit.
const READ_CHUNK: i64 = 49152;
const AGAIN: i64 = 11;
const INTR: i64 = 4;
const RESET: i64 = 104;
const ABORT: i64 = 103;
const PIPE: i64 = 32;
const TIMEOUT: i64 = 110;

extern fn no_delay(fd: i64) -> i64 = "gh_nodelay";

fn listen() -> i64 { linux::listen(linux::LOOPBACK, 0, 8) }
fn port(fd: i64) -> i64 { linux::local_port(fd) }
fn accept(fd: i64) -> i64 { linux::accept(fd) }
fn read(fd: i64, data: u8[:]) -> i64 { linux::read(fd, data) }
fn write(fd: i64, data: const u8[:]) -> i64 { linux::write(fd, data) }
fn close(fd: i64) -> i64 { linux::close(fd) }
fn shutdown(fd: i64) -> i64 {
    var empty: u8[0] = [];
    return linuxabi::socket(7, fd, 1, empty);
}

// Report HUP/ERR as readiness so the next operation can distinguish
// buffered data, an orderly FIN and a reset.
fn poll(fd: i64, writing: bool, ms: i64) -> i64 {
    let mask = linux::wait_one(fd, if writing { linux::WRITE } else { linux::READ }, ms);
    if mask <= 0 { return mask; }
    return if (mask & linux::NVAL) != 0 { -9 } else { 1 };
}
