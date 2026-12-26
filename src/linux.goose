namespace native;

import linux.fd;
import linux.tcp;
import linux.poll;
import linux.wakeup;
import linux.socket;

const AGAIN: i64 = 11;
const INTR: i64 = 4;
const RESET: i64 = 104;
const ABORT: i64 = 103;
const PIPE: i64 = 32;
const TIMEOUT: i64 = 110;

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

fn pair() -> i64,i64 { return linux::wakeup(), -1; }
fn notify(fd: i64) -> i64 { linux::notify(fd) }
fn drain(fd: i64) -> i64 { linux::drain(fd) }

// The caller retries the actual operation on HUP/ERR. Only that operation
// can distinguish final buffered data, an orderly FIN and a reset.
fn poll(fd: i64, writing: bool, wake: i64, ms: i64) -> i64 {
    var set = linux::PollSet {};
    let slot = linux::watch(set, fd, if writing { linux::WRITE } else { linux::READ });
    if slot < 0 { return slot; }
    let signal = linux::watch(set, wake, linux::READ);
    if signal < 0 { return signal; }
    let n = linux::wait(set, ms);
    if n <= 0 { return n; }
    if ((linux::ready(set, slot) | linux::ready(set, signal)) & linux::NVAL) != 0 { return -9; }
    return if linux::ready(set, signal) != 0 { 2 } else { 1 };
}
