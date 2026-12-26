"""Pair the two native executables on one runner, with one client at a time."""
import ctypes
import math
import os
import platform
import random
import socket
import statistics
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from contract import EXE, WINDOWS, receive, server

ROUNDS = 10
SAMPLES = {5: 512, 16385: 256, 65536: 256}
PROBES = (5, 16385)
BLOCK = random.Random(42).randbytes(256 * 1024)
BLOCKS = 1024  # 256 MiB
MIB = BLOCKS * len(BLOCK) // (1024 * 1024)


def latency(exe, samples):
    with server(exe=exe) as (client, _):
        # Use the same client-side send policy for both builds.
        client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        for size, count in SAMPLES.items():
            payload = BLOCK[:size]
            for i in range(count + 2):
                start = time.perf_counter_ns()
                client.sendall(payload)
                reply = receive(client, size)
                elapsed = time.perf_counter_ns() - start
                if reply != payload:
                    raise AssertionError(f"corrupt {size}-byte echo")
                if i >= 2:
                    samples[size].append(elapsed / 1000)
        finish(client)


def finish(client):
    client.shutdown(socket.SHUT_WR)
    if client.recv(1):
        raise AssertionError("unexpected bytes before EOF")


def usage(proc, client):
    # Sample the child's own high-water mark. On Linux wait4's ru_maxrss
    # can include the Python parent's address space before exec.
    if WINDOWS:
        from ctypes import wintypes

        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        handle = wintypes.HANDLE(int(proc._handle))  # borrowed from CPython
        # PROCESS_MEMORY_COUNTERS starts with two DWORDs and eight SIZE_Ts.
        class Counters(ctypes.Structure):
            _fields_ = [("size", wintypes.DWORD), ("faults", wintypes.DWORD),
                        ("peak", ctypes.c_size_t), ("rest", ctypes.c_size_t * 7)]

        counters = Counters()
        counters.size = ctypes.sizeof(counters)
        if not kernel.K32GetProcessMemoryInfo(handle, ctypes.byref(counters), counters.size):
            raise ctypes.WinError(ctypes.get_last_error())
        finish(client)
        proc.wait(timeout=5)
        times = [ctypes.c_uint64() for _ in range(4)]
        if not kernel.GetProcessTimes(handle, *(ctypes.byref(t) for t in times)):
            raise ctypes.WinError(ctypes.get_last_error())
        return (times[2].value + times[3].value) / 10000, counters.peak / 1024

    if sys.platform == "linux":
        lines = Path(f"/proc/{proc.pid}/status").read_text().splitlines()
        peak_kib = int(next(line.split()[1] for line in lines if line.startswith("VmHWM:")))
    finish(client)
    _, status, info = os.wait4(proc.pid, 0)
    proc.returncode = os.waitstatus_to_exitcode(status)
    if sys.platform == "darwin":
        peak_kib = info.ru_maxrss / 1024
    return (info.ru_utime + info.ru_stime) * 1000, peak_kib


def footprint(exe, size):
    with server(exe=exe) as (client, proc):
        payload = BLOCK[:size]
        client.sendall(payload)
        if receive(client, size) != payload:
            raise AssertionError(f"corrupt {size}-byte memory probe")
        _, peak = usage(proc, client)
        return peak


def stream(exe):
    def send():
        for _ in range(BLOCKS):
            client.sendall(BLOCK)

    with server(exe=exe) as (client, proc), ThreadPoolExecutor(1) as pool:
        buf = bytearray(len(BLOCK))
        view = memoryview(buf)
        start = time.perf_counter()
        sender = pool.submit(send)
        for _ in range(BLOCKS):
            pos = 0
            while pos < len(buf):
                n = client.recv_into(view[pos:])
                if not n:
                    raise AssertionError("early EOF in stream")
                pos += n
            if buf != BLOCK:
                raise AssertionError("corrupt stream")
        sender.result(timeout=5)
        elapsed = time.perf_counter() - start
        cpu_ms, peak_kib = usage(proc, client)
        return MIB / elapsed, cpu_ms, peak_kib


def measurements(exe, samples, peaks, bulk):
    yield "Executable bytes", exe.stat().st_size
    for size, data in samples.items():
        data.sort()
        yield f"{size:,} B median RTT (us)", statistics.median(data)
        for percentile in (95, 99):
            rank = math.ceil(percentile * len(data) / 100)
            yield f"{size:,} B p{percentile} RTT (us)", data[rank - 1]
    for size, data in peaks.items():
        yield f"{size:,} B peak (KiB)", statistics.median(data)
    rate, cpu, peak = map(statistics.median, zip(*bulk))
    yield f"{MIB} MiB throughput (MiB/s)", rate
    yield f"{MIB} MiB server CPU (ms)", cpu
    yield f"{MIB} MiB peak (KiB)", peak


def compare(baseline):
    builds = [baseline, EXE]
    if baseline == EXE:
        raise SystemExit("use a separate baseline directory")
    samples = {exe: {size: [] for size in SAMPLES} for exe in builds}
    peaks = {exe: {size: [] for size in PROBES} for exe in builds}
    bulk = {exe: [] for exe in builds}
    for i in range(ROUNDS):
        for exe in builds if i % 2 == 0 else reversed(builds):
            for size in PROBES:
                peaks[exe][size].append(footprint(exe, size))
            latency(exe, samples[exe])
            bulk[exe].append(stream(exe))

    before, after = [dict(measurements(e, samples[e], peaks[e], bulk[e])) for e in builds]
    counts = ", ".join(f"{size:,} B x {ROUNDS * n:,}" for size, n in SAMPLES.items())
    old = os.environ.get("BASELINE", "baseline")[:10]
    new = os.environ.get("GITHUB_SHA", "candidate")[:10]
    lines = [
        f"### {platform.system()} {platform.machine()} loopback",
        "",
        f"One client, {ROUNDS} alternating pairs. Timed round trips per build are {counts}.",
        "",
        f"| Metric | {old} | {new} | Change |",
        "| --- | ---: | ---: | ---: |",
    ]
    for key, a in before.items():
        b = after[key]
        delta = f"{b / a - 1:+.1%}" if a else "n/a"
        digits = 0 if key.endswith(("bytes", "(KiB)")) else 2
        lines.append(f"| {key} | {a:,.{digits}f} | {b:,.{digits}f} | {delta} |")
    table = "\n".join(lines)
    print(table)
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a", encoding="utf-8") as summary:
            print(table, file=summary)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: python tests/bench.py BASELINE_DIRECTORY")
    compare((Path(sys.argv[1]) / EXE.name).resolve())
