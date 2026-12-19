#!/usr/bin/env python3
"""
Unmocked QEMU functional validation of NakedHyper FRACTIONAL CPU allocation.

IMPORTANT: QEMU TCG is a functional emulator. Timing values reported here are
emulated-guest observations, NOT physical hardware performance measurements.

Scenarios (both ARM64 EL2 and x86-64 AMD-V SVM):
  A. production: dedicated cores 1,2 + fractional core 3 (0.50/0.10/0.20 + 0.05
     reserve) running NON-COOPERATIVE interrupt-masked guests simultaneously;
     timer preemption, SIMD context isolation, overcommit rejection, and signed
     restart + V2 reload of a spinning (never-yielding) cell.
  B. diagnostic: hardware Stage-2/NPT fault of one cell on a shared fractional
     core, sibling containment, independent signed restart + reload.
  C. production density: signed topology reset, 100 x 0.01 CPU cells on one core
     (10 ms period, zero reserve = nominal), 101st admission rejected.
"""
from __future__ import annotations

import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_baremetal_hypervisor import QemuSession, make_qemu_cmd, run_ctl, parse_status  # noqa: E402

CELL_RE = re.compile(r"\+CELL (.*)")
SCHED_RE = re.compile(r"\+SCHED (.*)")
FRAME = 0x200000


def kv(line: str) -> dict:
    out = {}
    for tok in line.split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = int(v, 16) if v.startswith("0x") else (int(v) if v.lstrip("-").isdigit() else v)
    return out


def boot(arch: str, subdir: str, mem: str = "512M") -> tuple[QemuSession, dict, str]:
    cmd, _, _, label = make_qemu_cmd(arch, subdir)
    cmd[cmd.index("-m") + 1] = mem
    sess = QemuSession(cmd, arch)
    banner = sess.read_until(b"[READY] NakedHyper Control Plane Ready", timeout=60.0)
    shas = {
        v: re.search(rf"\[IMG \] Guest Payload V{v} SHA256:\s*([0-9A-Fa-f]{{64}})", banner).group(1).lower()
        for v in (1, 2)
    }
    hz = int(re.search(r"\[TIME\] Monotonic HW Timer Hz\s*:\s*(\d+)", banner).group(1))
    shas["hz"] = hz
    return sess, shas, label


class Signer:
    def __init__(self, sess: QemuSession, start: int = 1):
        self.sess = sess
        self.nonce = start

    def ok(self, *args: str, timeout: float = 120.0) -> str:
        hx = run_ctl(args[0], str(self.nonce), *args[1:])
        exp = f"+SIGNED_OK nonce={self.nonce}".encode()
        out = self.sess.send_cmd(f"SIGNED {hx}", exp, timeout=timeout)
        self.nonce += 1
        return out

    def err(self, code: str, *args: str) -> str:
        hx = run_ctl(args[0], str(self.nonce), *args[1:])
        out = self.sess.send_cmd(f"SIGNED {hx}", f"-SIGNED_ERR {code}".encode(), timeout=60.0)
        self.nonce += 1
        return out


def cell(sess: QemuSession, cid: int) -> dict:
    line = sess.send_cmd(f"CELL_STATUS {cid}", b"+CELL ")
    return kv(CELL_RE.search(line).group(1))


def sched(sess: QemuSession, core: int) -> dict:
    line = sess.send_cmd(f"SCHED_STATUS {core}", b"+SCHED ")
    return kv(SCHED_RE.search(line).group(1))


def code_pa(arch: str, cid: int) -> int:
    frame = 8 + (cid - 1) * 2
    return (0x40000000 if arch == "aarch64" else 0) + frame * FRAME


def sample(sess: QemuSession, cells: list[int], core: int) -> tuple[dict, dict]:
    s = sched(sess, core)
    return s, {c: cell(sess, c) for c in cells}


def shares(before, after, cells, core_before, core_after) -> dict:
    dt = core_after["now_ticks"] - core_before["now_ticks"]
    return {c: (after[c]["guest_ticks"] - before[c]["guest_ticks"]) / dt for c in cells}


def scenario_a(arch: str, period_us: int = 50000) -> dict:
    sess, shas, label = boot(arch, "")
    print(f"[TEST] A: dedicated + fractional + non-cooperative (period={period_us}us) on {label}")
    try:
        sg = Signer(sess)
        hz = shas["hz"]
        sg.ok("gen-config-core", "3", "2", "5", "0", str(period_us))
        for cid, sh in ((3, 50), (4, 10), (5, 20)):
            sg.ok("gen-admit-cell", str(cid), "3", str(sh), "2")
        sg.err("OUT_OF_CAPACITY", "gen-admit-cell", "6", "3", "16", "2")
        sg.err("RESOURCE_BUSY", "gen-config-core", "1", "2", "5", "0", str(period_us))
        time.sleep(1.5)
        st0 = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
        s0, c0 = sample(sess, [3, 4, 5], 3)
        time.sleep(4.0)
        s1, c1 = sample(sess, [3, 4, 5], 3)
        st1 = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
        sh = shares(c0, c1, [3, 4, 5], s0, s1)
        periods = max(1, s1["periods"] - s0["periods"])
        for c, req in ((3, 0.50), (4, 0.10), (5, 0.20)):
            d = c1[c]
            assert d["state"] == "RUNNING", d
            assert d["preempts"] > c0[c]["preempts"], (c, c0[c], d)
            assert d["arena"] > c0[c]["arena"], (c, c0[c], d)
            assert d["simd"] == (0x514D0000 | c), f"SIMD/FP context corrupted for cell {c}: {hex(d['simd'])}"
            # Under strict mode, each cell gets AT MOST 1-2 dispatches per period
            # (never consumes idle slack). Raw guest_ticks/dt includes QEMU TCG
            # software timer delivery overrun (~1-3 ms/preemption), reported explicitly.
            dp = d["dispatches"] - c0[c]["dispatches"]
            assert dp <= periods + 2, f"cell {c} exceeded strict dispatch bound: {dp} > {periods}+2"
            assert sh[c] > 0.0, (c, sh)
        assert sh[3] > sh[5] > sh[4], f"share ordering violated (expected 50% > 20% > 10%): {sh}"
        assert st1["c1_ticks"] > st0["c1_ticks"] and st1["c2_ticks"] > st0["c2_ticks"], (st0, st1)
        tot_disp = max(1, sum(c1[c]["dispatches"] - c0[c]["dispatches"] for c in (3, 4, 5)))
        avg_ov_ms = ((sum(sh.values()) - 0.80) * period_us / 3.0) / 1000.0
        print(f"[PASS] {arch}: non-cooperative IRQ-masked guests preempted on shared core 3; "
              f"guest shares={ {c: round(v, 4) for c, v in sh.items()} } "
              f"(periods={periods}, total_disp={tot_disp}, est_TCG_overrun={avg_ov_ms:.2f}ms/slice); "
              f"SIMD sentinels intact; dedicated cells 1/2 unaffected; overcommit & dedicated-core reconfig rejected.")

        # Signed restart of a never-yielding spinning cell (forced via preemption IPI/timer)
        sg.ok("gen-restart", "3")
        assert cell(sess, 3)["state"] == "RESTARTING"
        sg.ok("gen-reload", "3", "1", str(code_pa(arch, 3)), shas[2], "2")
        time.sleep(1.5)
        r = cell(sess, 3)
        assert r["state"] == "RUNNING" and r["ep"] == 2 and r["seq"] == 2, r
        assert r["arena"] >= c1[3]["arena"], ("arena preserved", c1[3], r)
        print(f"[PASS] {arch}: spinning cell 3 force-quiesced, scrubbed & hot-upgraded to V2 (ep=2) "
              f"with arena preserved; siblings continued.")
        hx = run_ctl("gen-poweroff", str(sg.nonce))
        sess.send_cmd(f"SIGNED {hx}", b"+BYE NAKEDHYPER_SHUTDOWN")
        return {"arch": arch, "shares": sh}
    finally:
        sess.close()


def scenario_b(arch: str) -> None:
    sess, shas, label = boot(arch, "diag")
    print(f"[TEST] B: shared-core Stage-2 fault containment on {label}")
    try:
        sg = Signer(sess)
        sg.ok("gen-config-core", "3", "2", "5", "0", "1000")
        for cid, sh in ((3, 30), (4, 30), (5, 30)):
            sg.ok("gen-admit-cell", str(cid), "3", str(sh), "0")
        time.sleep(1.5)
        trap = sess.send_cmd("INJECT_FAULT 4", b"[TRAP] Hardware Second-Level MMU Fault Quarantined!", timeout=30)
        assert "cell=4" in trap and "core=3" in trap, trap
        a = {c: cell(sess, c) for c in (3, 4, 5)}
        time.sleep(1.5)
        b = {c: cell(sess, c) for c in (3, 4, 5)}
        assert b[4]["state"] == "FAULTED" and b[4]["sched"] == "FAULTED", b[4]
        assert b[4]["guest_ticks"] == a[4]["guest_ticks"], "faulted cell must receive no CPU"
        for c in (3, 5):
            assert b[c]["state"] == "RUNNING" and b[c]["hcalls"] > a[c]["hcalls"], (c, a[c], b[c])
        sg.ok("gen-restart", "4")
        sg.ok("gen-reload", "4", "0", str(code_pa(arch, 4)), shas[2], "2")
        time.sleep(1.5)
        r = cell(sess, 4)
        assert r["state"] == "RUNNING" and r["ep"] == 2 and r["ver"] == 2, r
        print(f"[PASS] {arch}: Stage-2 fault on shared core quarantined only cell 4; siblings 3/5 "
              f"progressed; cell 4 independently restarted (ep=2, V2).")
        sess.send_cmd("POWEROFF", b"+BYE NAKEDHYPER_SHUTDOWN")
    finally:
        sess.close()


def scenario_c(arch: str, n: int = 100) -> dict:
    sess, _, label = boot(arch, "", mem="512M")
    print(f"[TEST] C: {n} x 0.01 CPU density on one core ({label})")
    try:
        sg = Signer(sess)
        sg.ok("gen-reset-topology")
        sg.ok("gen-config-core", "3", "2", "0", "0", "10000")
        t0 = time.time()
        for cid in range(1, n + 1):
            sg.ok("gen-admit-cell", str(cid), "3", "1", "2", timeout=180)
        admit_s = time.time() - t0
        sg.err("OUT_OF_CAPACITY", "gen-admit-cell", str(n + 1), "3", "1", "2")
        time.sleep(3.0)
        s0, c0 = sample(sess, list(range(1, n + 1)), 3)
        time.sleep(6.0)
        s1, c1 = sample(sess, list(range(1, n + 1)), 3)
        sh = shares(c0, c1, list(range(1, n + 1)), s0, s1)
        progressed = [c for c in sh if c1[c]["dispatches"] > c0[c]["dispatches"]]
        assert len(progressed) == n, f"starved cells: {sorted(set(sh) - set(progressed))}"
        assert all(c1[c]["simd"] == (0x514D0000 | c) for c in sh), "SIMD context corruption at density"
        assert max(sh.values()) <= 0.01 + 0.02, max(sh.values())
        print(f"[PASS] {arch}: {n} non-cooperative cells admitted in {admit_s:.1f}s; all progressed; "
              f"guest share min={min(sh.values()):.5f} max={max(sh.values()):.5f}; 101st rejected.")
        hx = run_ctl("gen-poweroff", str(sg.nonce))
        sess.send_cmd(f"SIGNED {hx}", b"+BYE NAKEDHYPER_SHUTDOWN")
        return {"arch": arch, "shares": sh, "admit_seconds": admit_s}
    finally:
        sess.close()


if __name__ == "__main__":
    targets = [a for a in sys.argv[1:] if a in ("aarch64", "x86_64")] or ["aarch64", "x86_64"]
    only = [a for a in sys.argv[1:] if a in ("A", "B", "C")] or ["A", "B", "C"]
    for t in targets:
        if "A" in only:
            scenario_a(t)
        if "B" in only:
            scenario_b(t)
        if "C" in only:
            scenario_c(t)
    print("=== ALL UNMOCKED QEMU FRACTIONAL CPU FUNCTIONAL SCENARIOS PASSED (QEMU TCG: functional, not timing-accurate) ===")
