#!/usr/bin/env python3
"""
NakedHyper Fractional CPU Allocation — Reproducible Benchmark Driver
====================================================================

Produces RAW results (JSON/CSV) under benchmarks/results/<run-id>/ from three
clearly separated evidence classes:

  1. qemu_tcg_<arch>.json  — unmocked bare-metal NakedHyper images booted on QEMU
     TCG (ARM64 EL2 / x86-64 AMD-V SVM). FUNCTIONAL emulation: tick values are
     guest-visible emulated time, NOT physical-silicon performance.
  2. model.csv / model_latency.csv — the real SPARK scheduler code executed by a
     host discrete-event MODEL with injected timing parameters (no hardware).
  3. memory_overhead.json — static per-cell memory derived from ELF symbol sizes.

KVM/Firecracker baselines require Linux /dev/kvm. They are recorded as
"not_run" with the reason when unavailable; no numbers are fabricated.

Usage:
  python3 tools/benchmark_fractional_cpu.py [--arch aarch64 x86_64] [--quick]
"""
from __future__ import annotations

import argparse
import csv
import datetime as dt
import io
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "tools"))
from test_baremetal_hypervisor import QemuSession, make_qemu_cmd, run_ctl  # noqa: E402
from test_fractional_qemu import CELL_RE, SCHED_RE, kv  # noqa: E402


# --------------------------------------------------------------------------- QEMU
class Bench:
    def __init__(self, arch: str, mem: str = "512M"):
        cmd, _, _, self.label = make_qemu_cmd(arch, "")
        cmd[cmd.index("-m") + 1] = mem
        self.arch = arch
        self.cmd = cmd
        self.t_boot0 = time.time()
        self.sess = QemuSession(cmd, arch)
        banner = self.sess.read_until(b"[READY] NakedHyper Control Plane Ready", timeout=90.0)
        self.boot_s = time.time() - self.t_boot0
        self.hz = int(re.search(r"\[TIME\] Monotonic HW Timer Hz\s*:\s*(\d+)", banner).group(1))
        self.sha = {
            v: re.search(rf"\[IMG \] Guest Payload V{v} SHA256:\s*([0-9A-Fa-f]{{64}})", banner).group(1).lower()
            for v in (1, 2)
        }
        self.nonce = 1

    def signed(self, *args: str, expect_ok: bool = True, timeout: float = 180.0) -> str:
        hx = run_ctl(args[0], str(self.nonce), *args[1:])
        tok = f"+SIGNED_OK nonce={self.nonce}" if expect_ok else "-SIGNED_ERR"
        out = self.sess.send_cmd(f"SIGNED {hx}", tok.encode(), timeout=timeout)
        self.nonce += 1
        return out

    def cell(self, cid: int) -> dict:
        return kv(CELL_RE.search(self.sess.send_cmd(f"CELL_STATUS {cid}", b"+CELL ")).group(1))

    def sched(self, core: int) -> dict:
        return kv(SCHED_RE.search(self.sess.send_cmd(f"SCHED_STATUS {core}", b"+SCHED ")).group(1))

    def snapshot(self, cells: list[int], core: int) -> dict:
        t = time.time()
        sc = self.sched(core)
        cs = {c: self.cell(c) for c in cells}
        return {"wall": t, "sched": sc, "cells": cs}

    def close(self) -> None:
        try:
            hx = run_ctl("gen-poweroff", str(self.nonce))
            self.sess.send_cmd(f"SIGNED {hx}", b"+BYE NAKEDHYPER_SHUTDOWN", timeout=15)
        except Exception:
            pass
        self.sess.close()


def derive(s0: dict, s1: dict, hz: int, shares: dict[int, int]) -> dict:
    dticks = s1["sched"]["now_ticks"] - s0["sched"]["now_ticks"]
    dwall = s1["wall"] - s0["wall"]
    out = {"window_emulated_ticks": dticks, "window_emulated_s": dticks / hz, "window_host_s": dwall,
           "cells": {}}
    sc0, sc1 = s0["sched"], s1["sched"]
    total_guest = 0
    total_disp = 0
    for c, req in shares.items():
        a, b = s0["cells"][c], s1["cells"][c]
        g = b["guest_ticks"] - a["guest_ticks"]
        total_guest += g
        disp = b["dispatches"] - a["dispatches"]
        total_disp += disp
        out["cells"][c] = {
            "requested_share": req / 100.0,
            "measured_share": g / dticks if dticks else None,
            "guest_ticks": g,
            "dispatches": disp,
            "preempts": b["preempts"] - a["preempts"],
            "throttles": b["throttles"] - a["throttles"],
            "max_overrun_ticks": b["max_overrun"],
            "max_overrun_us": b["max_overrun"] * 1e6 / hz,
            "arena_progress": b["arena"] - a["arena"],
            "arena_rate_per_emulated_s": (b["arena"] - a["arena"]) / (dticks / hz) if dticks else None,
            "simd_ok": b["simd"] == (0x514D0000 | c),
            "state": b["state"],
        }
    ctx = sc1["ctx_ticks"] - sc0["ctx_ticks"]
    sch = sc1["sched_ticks"] - sc0["sched_ticks"]
    idle = sc1["idle_ticks"] - sc0["idle_ticks"]
    out["core"] = {
        "periods": sc1["periods"] - sc0["periods"],
        "period_ticks": sc1["period_ticks"],
        "ctx_switch_ticks": ctx,
        "sched_ticks": sch,
        "idle_ticks": idle,
        "guest_ticks": total_guest,
        "hypervisor_overhead_fraction": (ctx + sch) / dticks if dticks else None,
        "unaccounted_fraction": (dticks - total_guest - ctx - sch - idle) / dticks if dticks else None,
        "avg_ctx_switch_ticks_per_dispatch": ctx / total_disp if total_disp else None,
        "avg_ctx_switch_us_per_dispatch": (ctx / total_disp) * 1e6 / hz if total_disp else None,
    }
    return out


def frac_run(arch: str, name: str, period_us: int, reserve: int, wc: bool,
             cells: list[tuple[int, int]], warm: float, window: float,
             extra_samples: int = 0) -> dict:
    """cells: list of (share_centi, flags). flags: 1=V2 payload, 2=non-cooperative."""
    b = Bench(arch)
    try:
        b.signed("gen-reset-topology")
        b.signed("gen-config-core", "3", "2", str(reserve), "1" if wc else "0", str(period_us))
        t0 = b.sched(3)
        t_adm = time.time()
        ids = []
        for i, (sh, fl) in enumerate(cells, start=1):
            b.signed("gen-admit-cell", str(i), "3", str(sh), str(fl))
            ids.append(i)
        admit_s = time.time() - t_adm
        rej = None
        if sum(sh for sh, _ in cells) + reserve <= 99:
            pass
        else:
            out = b.signed("gen-admit-cell", str(len(cells) + 1), "3", "1", "2", expect_ok=False)
            rej = "OUT_OF_CAPACITY" in out
        time.sleep(warm)
        s0 = b.snapshot(ids, 3)
        samples = []
        for _ in range(extra_samples):
            time.sleep(window / (extra_samples + 1))
            samples.append(b.snapshot(ids, 3))
        time.sleep(window / (extra_samples + 1) if extra_samples else window)
        s1 = b.snapshot(ids, 3)
        d = derive(s0, s1, b.hz, {i: sh for i, (sh, _) in zip(ids, cells)})
        p_ticks = s1["sched"]["period_ticks"]
        expected_periods = (s1["sched"]["now_ticks"] - t0["now_ticks"]) // p_ticks
        d.update({
            "scenario": name, "arch": arch, "evidence": "qemu_tcg_functional",
            "period_us": period_us, "reserve_share": reserve / 100.0, "work_conserving": wc,
            "timer_hz": b.hz, "boot_host_s": b.boot_s, "admit_host_s": admit_s,
            "overcommit_rejected": rej,
            "drift": {"periods_counted_total": s1["sched"]["periods"],
                      "periods_expected_from_clock": expected_periods,
                      "abs_diff": abs(s1["sched"]["periods"] - expected_periods)},
            "raw": {"t0": t0, "s0": s0, "s1": s1, "samples": samples},
        })
        return d
    finally:
        b.close()


def dedicated_baseline(arch: str, window: float) -> dict:
    """Dedicated-mode baseline on unchanged NakedHyper: cell 1 non-cooperative spin
    on exclusive core 1 (zero periodic timer, zero context switches)."""
    b = Bench(arch)
    try:
        b.signed("gen-set-noncoop", "1", "1")
        time.sleep(2.0)
        t0 = time.time(); a = b.cell(1); sa = b.sched(1)
        time.sleep(window)
        t1 = time.time(); c = b.cell(1); sc = b.sched(1)
        dticks = sc["now_ticks"] - sa["now_ticks"]
        return {
            "scenario": "dedicated_baseline_1x1.00", "arch": arch, "evidence": "qemu_tcg_functional",
            "timer_hz": b.hz, "window_emulated_s": dticks / b.hz, "window_host_s": t1 - t0,
            "arena_progress": c["arena"] - a["arena"],
            "arena_rate_per_emulated_s": (c["arena"] - a["arena"]) / (dticks / b.hz),
            "simd_ok": c["simd"] == (0x514D0001), "boot_host_s": b.boot_s,
            "raw": {"a": a, "c": c, "sa": sa, "sc": sc},
        }
    finally:
        b.close()


def simultaneous_modes(arch: str, window: float) -> dict:
    """Dedicated core 1 (cell 1 spinning) AND fractional core 3 operating together."""
    b = Bench(arch)
    try:
        b.signed("gen-set-noncoop", "1", "1")
        b.signed("gen-config-core", "3", "2", "5", "0", "1000")
        for cid, sh in ((3, 50), (4, 10), (5, 20)):
            b.signed("gen-admit-cell", str(cid), "3", str(sh), "2")
        time.sleep(2.0)
        d0 = b.cell(1); s0 = b.snapshot([3, 4, 5], 3)
        time.sleep(window)
        d1 = b.cell(1); s1 = b.snapshot([3, 4, 5], 3)
        out = derive(s0, s1, b.hz, {3: 50, 4: 10, 5: 20})
        dticks = s1["sched"]["now_ticks"] - s0["sched"]["now_ticks"]
        out.update({"scenario": "simultaneous_dedicated_core1_fractional_core3", "arch": arch,
                    "evidence": "qemu_tcg_functional", "timer_hz": b.hz,
                    "dedicated_cell1_arena_rate_per_emulated_s": (d1["arena"] - d0["arena"]) / (dticks / b.hz),
                    "dedicated_cell1_simd_ok": d1["simd"] == 0x514D0001})
        # Crash/restart latency of a spinning fractional cell (signed restart + verified reload)
        t = time.time()
        b.signed("gen-restart", "4")
        t_q = time.time() - t
        pa = (0x40000000 if arch == "aarch64" else 0) + (8 + 3 * 2) * 0x200000
        t = time.time()
        b.signed("gen-reload", "4", "1", str(pa), b.sha[2], "2")
        t_r = time.time() - t
        out["restart"] = {"quiesce_host_s": t_q, "scrub_reload_host_s": t_r, "after": b.cell(4)}
        return out
    finally:
        b.close()


# -------------------------------------------------------------------------- model
def run_model(latency: int, ctx: int, sched: int, periods: int) -> tuple[list[dict], list[dict]]:
    exe = REPO / "tests" / "bin" / "bench_fractional_model"
    out = subprocess.check_output([str(exe), str(latency), str(ctx), str(sched), str(periods)], text=True)
    rows, lat = [], []
    hdr = None
    for line in out.splitlines():
        if line.startswith("#LAT,"):
            f = line.split(",")[1:]
            lat.append(dict(zip(["scenario", "period_us", "wc", "probe_cell", "samples",
                                 "p50", "p95", "p99", "p999", "max"], f)))
        elif line.startswith("scenario,"):
            hdr = line.split(",")
        elif hdr:
            rows.append(dict(zip(hdr, line.split(","))))
    return rows, lat


# ------------------------------------------------------------------ memory (ELF)
def memory_overhead() -> dict:
    res = {}
    tools = {
        "aarch64": ("aarch64-elf-nm", REPO / "boot/build/aarch64/nakedhyper.elf"),
        "x86_64": ("x86_64-elf-nm", REPO / "boot/build/nakedhyper.elf"),
    }
    alire = Path.home() / ".local/share/alire/toolchains"
    for arch, (nm, elf) in tools.items():
        nm_bin = shutil.which(nm) or next((str(p) for p in alire.glob(f"*/bin/{nm}")), None)
        if not nm_bin or not elf.exists():
            res[arch] = {"status": "not_run", "reason": "nm or ELF missing"}
            continue
        out = subprocess.check_output([nm_bin, "-S", "--size-sort", str(elf)], text=True)
        per_cell_syms = {}
        for ln in out.splitlines():
            parts = ln.split()
            if len(parts) != 4:
                continue
            size = int(parts[1], 16)
            name = parts[3].lower()
            if re.search(r"cell_(ctx|ext_ctx|s2_l1|s2_l2|vmcb|gprs|fxsave|npt_pml4|npt_pdpt|npt_pd|s2_ready|load_ready)", name):
                per_cell_syms[parts[3]] = size
            if name.endswith("__rt") or name == "nakedhyper_runtime__rt":
                res.setdefault(arch, {})["runtime_context_bytes"] = size
        total = sum(per_cell_syms.values())
        res.setdefault(arch, {}).update({
            "status": "measured_static",
            "per_cell_hw_state_symbols": per_cell_syms,
            "per_cell_hw_state_bytes": total / 104,
            "max_cells": 104,
            "guest_ram_per_cell_bytes": 2 * 2 * 1024 * 1024,
            "note": "Static .bss sized for Max_Cells=104; per-cell = total / 104. Guest RAM = 2 x 2 MiB frames.",
        })
        if "runtime_context_bytes" in res[arch]:
            res[arch]["runtime_context_bytes_per_cell"] = res[arch]["runtime_context_bytes"] / 104
    return res


def kvm_firecracker_status() -> dict:
    kvm = Path("/dev/kvm")
    fc = shutil.which("firecracker")
    reason = []
    if platform.system() != "Linux":
        reason.append(f"host OS is {platform.system()} (KVM requires Linux)")
    if not kvm.exists():
        reason.append("/dev/kvm not present")
    if not fc:
        reason.append("firecracker binary not installed")
    return {"kvm": "not_run" if reason else "available_not_automated",
            "firecracker": "not_run" if reason else "available_not_automated",
            "reason": "; ".join(reason) or "available; comparison harness not automated in this run"}


def environment() -> dict:
    def ver(cmd):
        try:
            return subprocess.check_output(cmd, text=True, stderr=subprocess.STDOUT).splitlines()[0]
        except Exception:
            return None
    return {
        "utc": dt.datetime.utcnow().isoformat() + "Z",
        "host": platform.platform(), "machine": platform.machine(),
        "python": platform.python_version(),
        "qemu_aarch64": ver(["qemu-system-aarch64", "--version"]),
        "qemu_x86_64": ver(["qemu-system-x86_64", "--version"]),
        "git_rev": ver(["git", "-C", str(REPO), "rev-parse", "HEAD"]),
        "git_dirty": bool(subprocess.run(["git", "-C", str(REPO), "diff", "--quiet"]).returncode),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--arch", nargs="*", default=["aarch64", "x86_64"])
    ap.add_argument("--quick", action="store_true", help="shorter windows (CI smoke)")
    ap.add_argument("--skip-qemu", action="store_true")
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    run_id = dt.datetime.utcnow().strftime("%Y%m%dT%H%M%SZ")
    out_dir = Path(args.out) if args.out else REPO / "benchmarks" / "results" / run_id
    out_dir.mkdir(parents=True, exist_ok=True)
    warm, win = (1.5, 3.0) if args.quick else (2.0, 8.0)

    (out_dir / "environment.json").write_text(json.dumps(environment(), indent=2))
    (out_dir / "baselines_kvm_firecracker.json").write_text(json.dumps(kvm_firecracker_status(), indent=2))
    (out_dir / "memory_overhead.json").write_text(json.dumps(memory_overhead(), indent=2))

    calib = {"latency": 60, "ctx": 50, "sched": 20, "source": "assumed defaults (62.5 MHz ticks)"}

    if not args.skip_qemu:
        for arch in args.arch:
            print(f"[BENCH] QEMU TCG {arch} ...", flush=True)
            res = {"arch": arch, "evidence": "qemu_tcg_functional", "runs": []}
            res["runs"].append(dedicated_baseline(arch, win))
            res["runs"].append(simultaneous_modes(arch, win))
            nc = 2
            plan = [
                ("1x0.95_r5", 1000, 5, False, [(95, nc)]),
                ("2x0.47_r5", 1000, 5, False, [(47, nc)] * 2),
                ("5x0.19_r5", 1000, 5, False, [(19, nc)] * 5),
                ("10x0.09_r5", 1000, 5, False, [(9, nc)] * 10),
                ("10x0.09_r5_p100us", 100, 5, False, [(9, nc)] * 10),
                ("10x0.09_r5_p10ms", 10000, 5, False, [(9, nc)] * 10),
                ("mixed_0.50_0.10_0.20_r5", 1000, 5, False, [(50, nc), (10, nc), (20, nc)]),
                ("noisy_alone_0.20", 1000, 5, False, [(20, nc)]),
                ("noisy_with_4_neighbours_strict", 1000, 5, False, [(20, nc)] + [(18, nc)] * 4),
                ("noisy_coop_victim_strict", 1000, 5, False, [(50, 0), (20, nc)]),
                ("noisy_coop_victim_work_conserving", 1000, 5, True, [(50, 0), (20, nc)]),
                ("interrupt_heavy_5x0.19_cooperative_hypercalls", 1000, 5, False, [(19, 0)] * 5),
                ("100x0.01_r0_p10ms", 10000, 0, False, [(1, nc)] * 100),
            ]
            if not args.quick:
                plan.append(("long_duration_drift_10x0.09_60s", 1000, 5, False, [(9, nc)] * 10))
            for name, p, r, wc, cells in plan:
                w = 60.0 if name.startswith("long_duration") else win
                print(f"  - {name}", flush=True)
                try:
                    res["runs"].append(frac_run(arch, name, p, r, wc, cells, warm, w))
                except Exception as e:  # record, never fabricate
                    res["runs"].append({"scenario": name, "arch": arch, "status": "error", "error": repr(e)[:2000]})
            (out_dir / f"qemu_tcg_{arch}.json").write_text(json.dumps(res, indent=2))
            # Calibrate model from the ARM64 measured context-switch cost (in 62.5 MHz ticks)
            if arch == "aarch64":
                vals = [r["core"]["avg_ctx_switch_ticks_per_dispatch"] for r in res["runs"]
                        if isinstance(r, dict) and r.get("core", {}).get("avg_ctx_switch_ticks_per_dispatch")]
                ovr = [c["max_overrun_ticks"] for r in res["runs"] if isinstance(r, dict) and "cells" in r
                       for c in r["cells"].values() if isinstance(c, dict) and "max_overrun_ticks" in c]
                if vals:
                    calib = {"latency": int(max(ovr) if ovr else 60), "ctx": int(sorted(vals)[len(vals) // 2] / 2),
                             "sched": 20, "source": "calibrated from QEMU TCG aarch64 run (emulated, not silicon)"}

    print(f"[BENCH] host model (calibration={calib}) ...", flush=True)
    rows, lat = run_model(calib["latency"], calib["ctx"], calib["sched"], 2000)
    with open(out_dir / "model.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        w.writeheader(); w.writerows(rows)
    with open(out_dir / "model_latency.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(lat[0].keys()))
        w.writeheader(); w.writerows(lat)
    (out_dir / "model_calibration.json").write_text(json.dumps(calib, indent=2))
    latest = REPO / "benchmarks" / "results" / "LATEST"
    latest.write_text(out_dir.name + "\n")
    print(f"[BENCH] raw results written to {out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
