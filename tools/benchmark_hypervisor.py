#!/usr/bin/env python3
"""
Reproducible Bare-Metal Hypervisor Performance, Footprint & Latency Benchmark
=============================================================================
Measures on BOTH ARM64 (QEMU Cortex-A57 EL2 + VTTBR_EL2) and x86-64 (QEMU EPYC AMD-V SVM + NPT)
using the production fail-closed hypervisor images (boot/build/...):
  1. Executable file size, ELF PT_LOAD filesz/memsz, and .text/.rodata/.data/.bss static RAM consumption.
  2. Guest execution hypercall rate & NakedBus IPC message throughput under 4-core QEMU TCG emulation.
  3. Control-plane PING RTT, Cell Restart Latency (Begin_Restart + guest core quiesce),
     Hitless Live Hot-Upgrade Latency (Complete_Reload + full 2 MiB scrub + post-load SHA-256 + Ed25519),
     and end-to-end Restart+Upgrade cycle latency (p50, p95, p99, p99.9 across N=40 sequential cycles).
"""
from __future__ import annotations

import json
import math
import os
import re
import select
import shutil
import statistics
import struct
import subprocess
import sys
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
CTL_BIN = REPO_ROOT / "tools" / "bin" / "nakedhyper_ctl"


def percentile(sorted_vals: list[float], pct: float) -> float:
    if not sorted_vals:
        return 0.0
    k = (len(sorted_vals) - 1) * (pct / 100.0)
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return sorted_vals[int(k)]
    return sorted_vals[f] * (c - k) + sorted_vals[c] * (k - f)


def summarize_latencies(samples_ms: list[float]) -> dict:
    s = sorted(samples_ms)
    return {
        "count": len(s),
        "min_ms": round(s[0], 3),
        "mean_ms": round(statistics.mean(s), 3),
        "p50_ms": round(percentile(s, 50.0), 3),
        "p95_ms": round(percentile(s, 95.0), 3),
        "p99_ms": round(percentile(s, 99.0), 3),
        "p999_ms": round(percentile(s, 99.9), 3),
        "max_ms": round(s[-1], 3),
    }


def measure_elf(elf_path: Path, size_tool: str) -> dict:
    raw = elf_path.read_bytes()
    out = subprocess.check_output([size_tool, "-A", str(elf_path)], text=True)
    sections = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].startswith("."):
            try:
                sections[parts[0]] = int(parts[1])
            except ValueError:
                pass
    size_berk = subprocess.check_output([size_tool, str(elf_path)], text=True).splitlines()[-1].split()
    text_b, data_b, bss_b, dec_b = (
        int(size_berk[0]),
        int(size_berk[1]),
        int(size_berk[2]),
        int(size_berk[3]),
    )

    e_phoff, _, _, _, e_phentsize, e_phnum = struct.unpack_from("<QQIHHH", raw, 32)
    pt_filesz = 0
    pt_memsz = 0
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, _, _, _, _, p_fsz, p_msz, _ = struct.unpack_from("<IIQQQQQQ", raw, off)
        if p_type == 1:  # PT_LOAD
            pt_filesz += p_fsz
            pt_memsz += p_msz

    return {
        "file_bytes": len(raw),
        "text_bytes": text_b,
        "data_bytes": data_b,
        "bss_bytes": bss_b,
        "total_dec_bytes": dec_b,
        "pt_load_filesz": pt_filesz,
        "pt_load_memsz": pt_memsz,
        "sections": sections,
    }


def parse_status(line: str) -> dict:
    m = re.search(
        r"\+STATUS c1\(state=([A-Z]+),ep=(\d+),seq=(\d+),ver=(\d+),ticks=(\d+),arena=(\d+),faults=(\d+)\)\s+"
        r"c2\(state=([A-Z]+),ep=(\d+),seq=(\d+),ver=(\d+),ticks=(\d+),arena=(\d+),bus_rx=(\d+),bus_resets=(\d+)\)",
        line,
    )
    if not m:
        raise AssertionError(f"Failed to parse STATUS: {line!r}")
    return {
        "c1_state": m.group(1),
        "c1_ep": int(m.group(2)),
        "c1_seq": int(m.group(3)),
        "c1_ver": int(m.group(4)),
        "c1_ticks": int(m.group(5)),
        "c1_arena": int(m.group(6)),
        "c2_state": m.group(8),
        "c2_ep": int(m.group(9)),
        "c2_ticks": int(m.group(12)),
        "c2_bus_rx": int(m.group(14)),
        "c2_bus_resets": int(m.group(15)),
    }


def run_ctl(*args: str) -> str:
    out = subprocess.check_output([str(CTL_BIN), *args], text=True).strip()
    return out.splitlines()[-1].strip()


def bench_qemu_arch(arch: str, cycles: int = 40) -> dict:
    if arch == "aarch64":
        elf = REPO_ROOT / "boot" / "build" / "aarch64" / "nakedhyper.elf"
        entry_pa = str(0x41000000)
        qemu_cmd = [
            "qemu-system-aarch64",
            "-M", "virt,virtualization=on",
            "-cpu", "cortex-a57",
            "-smp", "4",
            "-m", "256M",
            "-nographic",
            "-no-reboot",
            "-kernel", str(elf),
        ]
    else:
        elf = REPO_ROOT / "boot" / "build" / "nakedhyper.elf"
        iso = REPO_ROOT / "boot" / "build" / "nakedhyper.iso"
        entry_pa = str(0x01000000)
        boot_args = ["-cdrom", str(iso)] if iso.exists() else ["-kernel", str(elf)]
        qemu_cmd = [
            "qemu-system-x86_64",
            "-cpu", "EPYC,+svm",
            "-smp", "4",
            "-m", "256M",
            "-nographic",
            "-no-reboot",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04",
            *boot_args,
        ]

    t_boot0 = time.perf_counter()
    proc = subprocess.Popen(
        qemu_cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        bufsize=0,
    )
    buf = b""

    def read_until(token: bytes, timeout: float = 25.0) -> str:
        nonlocal buf
        deadline = time.time() + timeout
        while token not in buf:
            rem = deadline - time.time()
            if rem <= 0:
                proc.kill()
                raise TimeoutError(f"Timeout waiting for {token!r} on {arch}")
            r, _, _ = select.select([proc.stdout], [], [], min(0.05, rem))
            if r:
                chunk = os.read(proc.stdout.fileno(), 4096)
                if not chunk:
                    raise RuntimeError(f"QEMU exited early on {arch}")
                buf += chunk
        idx = buf.index(token) + len(token)
        while b"\n" not in buf[idx:]:
            r, _, _ = select.select([proc.stdout], [], [], 0.05)
            if not r:
                break
            chunk = os.read(proc.stdout.fileno(), 4096)
            if not chunk:
                break
            buf += chunk
        nl = buf.find(b"\n", idx)
        cut = nl + 1 if nl != -1 else idx
        out = buf[:cut].decode("utf-8", "replace")
        buf = buf[cut:]
        return out

    def send_cmd(cmd: str, expect: bytes) -> tuple[str, float]:
        assert proc.stdin is not None
        payload_bytes = (cmd + "\n").encode("ascii")
        t0 = time.perf_counter()
        proc.stdin.write(payload_bytes)
        proc.stdin.flush()
        resp = read_until(expect)
        dt_ms = (time.perf_counter() - t0) * 1000.0
        return resp, dt_ms

    try:
        banner = read_until(b"[READY] NakedHyper Control Plane Ready", timeout=25.0)
        boot_ms = (time.perf_counter() - t_boot0) * 1000.0
        m_v1 = re.search(r"\[IMG \] Guest Payload V1 SHA256:\s*([0-9A-Fa-f]{64})", banner)
        m_v2 = re.search(r"\[IMG \] Guest Payload V2 SHA256:\s*([0-9A-Fa-f]{64})", banner)
        assert m_v1 and m_v2
        sha_v1 = m_v1.group(1).lower()
        sha_v2 = m_v2.group(1).lower()

        signed_cmds = []
        nonce = 1
        seq = 2
        for i in range(cycles):
            use_sha = sha_v2 if (i % 2 == 0) else sha_v1
            rst_hex = run_ctl("gen-restart", str(nonce), "1")
            rld_hex = run_ctl("gen-reload", str(nonce + 1), "1", "1", entry_pa, use_sha, str(seq))
            signed_cmds.append((nonce, rst_hex, nonce + 1, rld_hex, seq))
            nonce += 2
            seq += 1
        poweroff_hex = run_ctl("gen-poweroff", str(nonce))

        # 1. Measure steady-state guest execution & NakedBus IPC throughput over 0.50 s
        resp0, _ = send_cmd("STATUS", b"+STATUS ")
        t_s0 = time.perf_counter()
        st0 = parse_status(resp0)
        time.sleep(0.50)
        resp1, _ = send_cmd("STATUS", b"+STATUS ")
        t_s1 = time.perf_counter()
        st1 = parse_status(resp1)
        dt_s = t_s1 - t_s0
        c1_ticks_per_sec = (st1["c1_ticks"] - st0["c1_ticks"]) / dt_s
        c2_ticks_per_sec = (st1["c2_ticks"] - st0["c2_ticks"]) / dt_s
        ipc_msgs_per_sec = (st1["c2_bus_rx"] - st0["c2_bus_rx"]) / dt_s

        # 2. Measure PING control-plane round-trip latency (40 samples)
        ping_samples = []
        for _ in range(cycles):
            _, dt = send_cmd("PING", b"+PONG NAKEDHYPER")
            ping_samples.append(dt)

        # 3. Measure Begin_Restart, Live Hot-Upgrade (Complete_Reload + 2 MiB scrub + post-load SHA-256), and Full Cycle
        restart_begin_samples = []
        live_upgrade_samples = []
        full_cycle_samples = []

        for n_rst, rst_hex, n_rld, rld_hex, _seq in signed_cmds:
            t_c0 = time.perf_counter()
            _, dt_rst = send_cmd(f"SIGNED {rst_hex}", f"+SIGNED_OK nonce={n_rst}".encode())
            _, dt_rld = send_cmd(f"SIGNED {rld_hex}", f"+SIGNED_OK nonce={n_rld}".encode())
            dt_full = (time.perf_counter() - t_c0) * 1000.0
            restart_begin_samples.append(dt_rst)
            live_upgrade_samples.append(dt_rld)
            full_cycle_samples.append(dt_full)

        resp_end, _ = send_cmd("STATUS", b"+STATUS ")
        st_end = parse_status(resp_end)
        send_cmd(f"SIGNED {poweroff_hex}", b"+BYE NAKEDHYPER_SHUTDOWN")
        proc.wait(timeout=10.0)

        return {
            "boot_to_ready_ms": round(boot_ms, 2),
            "c1_hypercalls_per_sec_qemu": round(c1_ticks_per_sec, 1),
            "c2_hypercalls_per_sec_qemu": round(c2_ticks_per_sec, 1),
            "ipc_msgs_per_sec_qemu": round(ipc_msgs_per_sec, 1),
            "ping_rtt_ms": summarize_latencies(ping_samples),
            "begin_restart_ms": summarize_latencies(restart_begin_samples),
            "live_upgrade_reload_ms": summarize_latencies(live_upgrade_samples),
            "full_restart_upgrade_cycle_ms": summarize_latencies(full_cycle_samples),
            "final_status": st_end,
        }
    finally:
        if proc.poll() is None:
            proc.kill()


def find_size_tool(name: str, glob_pat: str) -> str:
    found = shutil.which(name)
    if found:
        return found
    alire_tc = Path.home() / ".local" / "share" / "alire" / "toolchains"
    matches = sorted(alire_tc.glob(glob_pat))
    if not matches:
        raise FileNotFoundError(f"Could not locate {name}")
    return str(matches[-1])


def main() -> None:
    x86_size = find_size_tool("x86_64-elf-size", "gnat_x86_64_elf*/bin/x86_64-elf-size")
    arm_size = find_size_tool("aarch64-elf-size", "gnat_aarch64_elf*/bin/aarch64-elf-size")

    results = {
        "environment": "QEMU 10.2.1 TCG 4-core emulation on Linux x86_64 host (production fail-closed EL2 & AMD-V SVM)",
        "runtime_checks": "ENABLED (-gnato overflow checks + full Ada Constraint_Error checks; -gnatp REMOVED)",
        "scrub_coverage": "FULL 2 MiB Code_Frame (512x4K) + FULL 2 MiB Data_Frame (512x4K cold / 511x4K warm) + post-load SHA-256",
        "footprints": {
            "x86_64": measure_elf(REPO_ROOT / "boot" / "build" / "nakedhyper.elf", x86_size),
            "aarch64": measure_elf(REPO_ROOT / "boot" / "build" / "aarch64" / "nakedhyper.elf", arm_size),
        },
        "qemu_benchmarks": {
            "aarch64": bench_qemu_arch("aarch64", cycles=40),
            "x86_64": bench_qemu_arch("x86_64", cycles=40),
        },
    }
    if len(sys.argv) > 1:
        Path(sys.argv[1]).write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()
