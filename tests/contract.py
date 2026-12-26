"""Run against the actual Goose executable. The client only uses IPv4 loopback."""
import contextlib
import os
import platform
import socket
import struct
import subprocess
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

WINDOWS = platform.system() == "Windows"
EXE = Path("build/echo.exe" if WINDOWS else "build/echo").resolve()
LIMIT = 25
PRESSURE_BYTES = 12 * 1024 * 1024


@contextlib.contextmanager
def server(*args, expected=0, small_window=False, exe=EXE):
    with subprocess.Popen([exe, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        watchdog = threading.Timer(LIMIT, proc.kill)
        watchdog.start()
        try:
            address = proc.stdout.readline().strip().decode()
            host, sep, port = address.partition(":")
            if host != "127.0.0.1" or not sep or not 0 < int(port) < 65536:
                raise AssertionError(f"invalid endpoint {address!r}")
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as client:
                client.settimeout(15)
                if small_window:
                    client.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 32768)
                client.connect((host, int(port)))
                yield client, proc
            if proc.wait(timeout=5) != expected:
                raise AssertionError(f"exit {proc.returncode}, expected {expected}")
        except BaseException:
            proc.kill()
            proc.wait()
            print(proc.stderr.read().decode(errors="replace"), flush=True)
            raise
        finally:
            watchdog.cancel()


def receive(client, count):
    data = bytearray()
    while len(data) < count:
        block = client.recv(min(count - len(data), 32749))
        if not block:
            raise AssertionError(f"EOF after {len(data)} of {count} bytes")
        data.extend(block)
    return data


def abort(client):
    linger = struct.pack("HH" if WINDOWS else "ii", 1, 0)
    client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, linger)
    client.close()


def fill_window(client, payload):
    # Hold off all reads. Bound the send so the reset test can close the
    # socket without racing an outstanding client send on Windows.
    client.settimeout(0.5)
    try:
        client.sendall(payload)
    except (TimeoutError, ConnectionError):
        # The sender can stall too, or see the server's idle close. The
        # required evidence is a real blocked write from the server.
        pass


class Contract(unittest.TestCase):
    def test_deadline_wake_cancel_reuse_and_exhaustion(self):
        started = time.monotonic()
        result = subprocess.run([EXE, "--check"], capture_output=True, timeout=LIMIT)
        self.assertEqual(result.returncode, 0, (result.stdout, result.stderr))
        self.assertIn(b"lifetime, deadline, cancellation and wake passed", result.stdout)
        self.assertGreaterEqual(time.monotonic() - started, 0.05)

    def test_wake_precedes_readable_stream_and_coalesces(self):
        with server("--check-priority") as (client, _):
            client.sendall(b"!")
            # Do not half-close. After the server consumes the marker it
            # must observe a quiet wait before shutting down its write side.
            self.assertEqual(client.recv(1), b"")

    def test_write_budget_preserves_suffix(self):
        with server("--check-writes") as (client, _):
            self.assertEqual(receive(client, 32769), bytes(range(256))*128 + b"\0")
            self.assertEqual(client.recv(1), b"")

    def test_buffer_boundaries(self):
        with server() as (client, _):
            for boundary in (4096, 16384, 32768, 49152, 65536, 131072, 5):
                for size in (boundary - 1, boundary, boundary + 1):
                    with self.subTest(size=size):
                        data = os.urandom(size)
                        client.sendall(data)
                        self.assertTrue(receive(client, size) == data)
            client.shutdown(socket.SHUT_WR)
            self.assertEqual(client.recv(1), b"")

    def test_split_binary_order_and_fin(self):
        with server() as (client, _):
            for part in (b"x", b"\0\xff", bytes(range(256))*257, os.urandom(174263)):
                client.sendall(part)
                self.assertEqual(receive(client, len(part)), part)
            client.sendall(b"trailing bytes")
            client.shutdown(socket.SHUT_WR)
            self.assertEqual(receive(client, 14), b"trailing bytes")
            self.assertEqual(client.recv(1), b"")

    def test_backpressure_and_resume(self):
        # Do not drain until the nonblocking write actually reports EAGAIN.
        # Let the sender run concurrently to avoid a full-duplex deadlock.
        data = os.urandom(PRESSURE_BYTES)

        def send_and_finish():
            client.sendall(data)
            # FIN can arrive while there is still a suffix to echo.
            client.shutdown(socket.SHUT_WR)

        with server(small_window=True) as (client, proc), ThreadPoolExecutor(1) as pool:
            sent = pool.submit(send_and_finish)
            self.assertEqual(proc.stderr.readline().strip(), b"write would block")
            echo = receive(client, len(data))
            sent.result(timeout=5)
            self.assertTrue(echo == data, "payload corrupted after writable notification")
            self.assertEqual(client.recv(1), b"")

    def test_blocked_write_deadline(self):
        data = bytes(PRESSURE_BYTES)
        with server("--short-idle", expected=1, small_window=True) as (client, proc):
            with ThreadPoolExecutor(1) as pool:
                started = time.monotonic()
                sent = pool.submit(fill_window, client, data)
                self.assertEqual(proc.stderr.readline().strip(), b"write would block")
                self.assertEqual(proc.stderr.readline().strip(), b"wait code=2 native=0")
                elapsed = time.monotonic() - started
                self.assertGreater(elapsed, 0.08)
                self.assertLess(elapsed, 4)
                sent.result(timeout=2)

    def test_reset_while_blocked_on_write(self):
        data = bytes(PRESSURE_BYTES)
        with server(expected=1, small_window=True) as (client, proc):
            fill_window(client, data)
            self.assertEqual(proc.stderr.readline().strip(), b"write would block")
            abort(client)
            # An abort can surface as a reset, broken pipe or aborted send.
            errors = {"Windows": (10054, 10058, 10053), "Linux": (104, 32, 103),
                      "Darwin": (54, 32, 53)}[platform.system()]
            self.assertIn(proc.stderr.readline().strip(),
                          {f"write code=3 native={err}".encode() for err in errors})

    def test_idle_deadline(self):
        with server("--short-idle", expected=1) as (client, proc):
            started = time.monotonic()
            client.sendall(b"go")
            self.assertEqual(receive(client, 2), b"go")
            self.assertEqual(client.recv(1), b"")
            self.assertGreater(time.monotonic() - started, 0.08)
            self.assertLess(time.monotonic() - started, 4)
            self.assertIn(b"wait code=2 native=0", proc.stderr.readline())

    def test_reset_preserves_native_error(self):
        with server(expected=1) as (client, proc):
            client.sendall(b"rst")
            self.assertEqual(receive(client, 3), b"rst")
            abort(client)
            native = {"Windows": 10054, "Linux": 104, "Darwin": 54}[platform.system()]
            self.assertEqual(proc.stderr.readline().strip(), f"read code=3 native={native}".encode())


if __name__ == "__main__":
    print(platform.system(), platform.machine(), EXE.stat().st_size, "bytes", flush=True)
    unittest.main(verbosity=2)
