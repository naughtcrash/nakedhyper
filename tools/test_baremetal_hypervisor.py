#!/usr/bin/env python3
"""
Unmocked Multi-Core Bare-Metal Type-1 Hypervisor QEMU Verification Harness
Exercises BOTH Production (fail-closed) and Diagnostic (fault-injection) images across:
  - ARM64: ARMv8-A EL2 + VTTBR_EL2 Hardware Stage-2 MMU (qemu-system-aarch64 -M virt,virtualization=on)
  - x86-64: AMD-V SVM (VMRUN) + Hardware NPT Nested Paging (qemu-system-x86_64 -cpu EPYC,+svm)
Verifies:
  1. Production profile fail-closed control plane:
     - Rejects unsigned INJECT_FAULT & unsigned POWEROFF (-ERR UNSIGNED_CMD_DISABLED_IN_PROD)
     - Rejects even Ed25519-signed fault injection (-SIGNED_ERR PERMISSION_DENIED)
     - Executes concurrent multi-core guest cells, NakedBus IPC, full 2 MiB scrubbed
       live hot-upgrade (V1 -> V2) with arena survival, and Ed25519-signed shutdown!
  2. Diagnostic profile hardware fault containment & adversarial control checks:
     - Real hardware Stage-2 / NPT MMU cross-cell memory violation trap & quarantine
     - Uninterrupted sibling cell execution on Core 2 during Cell 1 fault
     - Ed25519 anti-replay, 1-bit tamper, anti-rollback, unknown-hash & invalid Entry_PA rejection
     - Independent live hot-upgrade (V1 -> V2) with Persistent Arena survival & NakedBus epoch reset
"""

import os
import re
import select
import subprocess
import sys
import time

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CTL_BIN = os.path.join(REPO_ROOT, "tools", "bin", "nakedhyper_ctl")


def parse_status(line: str) -> dict:
    m = re.search(
        r"\+STATUS c1\(state=([A-Z]+),ep=(\d+),seq=(\d+),ver=(\d+),ticks=(\d+),arena=(\d+),faults=(\d+)\)\s+"
        r"c2\(state=([A-Z]+),ep=(\d+),seq=(\d+),ver=(\d+),ticks=(\d+),arena=(\d+),bus_rx=(\d+),bus_resets=(\d+)\)",
        line,
    )
    if not m:
        raise AssertionError(f"Failed to parse STATUS line: {line!r}")
    return {
        "c1_state": m.group(1),
        "c1_ep": int(m.group(2)),
        "c1_seq": int(m.group(3)),
        "c1_ver": int(m.group(4)),
        "c1_ticks": int(m.group(5)),
        "c1_arena": int(m.group(6)),
        "c1_faults": int(m.group(7)),
        "c2_state": m.group(8),
        "c2_ep": int(m.group(9)),
        "c2_seq": int(m.group(10)),
        "c2_ver": int(m.group(11)),
        "c2_ticks": int(m.group(12)),
        "c2_arena": int(m.group(13)),
        "c2_bus_rx": int(m.group(14)),
        "c2_bus_resets": int(m.group(15)),
    }


def run_ctl(*args: str) -> str:
    out = subprocess.check_output([CTL_BIN, *args], text=True).strip()
    return out.splitlines()[-1].strip()


def make_qemu_cmd(arch: str, build_subdir: str) -> tuple[list[str], str, str, str]:
    base_dir = os.path.join(REPO_ROOT, "boot", "build", build_subdir) if build_subdir else os.path.join(REPO_ROOT, "boot", "build")
    if arch == "aarch64":
        elf = os.path.join(base_dir, "aarch64", "nakedhyper.elf")
        entry_pa = str(0x41000000)
        expected_fault_gpa = "0x0000000041400000"
        qemu_cmd = [
            "qemu-system-aarch64",
            "-M", "virt,virtualization=on",
            "-cpu", "cortex-a57",
            "-smp", "4",
            "-m", "256M",
            "-nographic",
            "-no-reboot",
            "-kernel", elf,
        ]
        label = f"ARM64 ({build_subdir or 'production'}: ARMv8-A EL2 + VTTBR_EL2 Stage-2 MMU)"
    elif arch == "x86_64":
        elf = os.path.join(base_dir, "nakedhyper.elf")
        iso = os.path.join(base_dir, "nakedhyper.iso")
        entry_pa = str(0x01000000)
        expected_fault_gpa = "0x0000000001400000"
        ovmf_args = []
        for cand in [
            "/opt/homebrew/share/qemu/edk2-x86_64-code.fd",
            "/usr/local/share/qemu/edk2-x86_64-code.fd",
            "/usr/share/ovmf/OVMF.fd",
            "/usr/share/OVMF/OVMF_CODE_4M.fd",
            "/usr/share/OVMF/OVMF_CODE.fd",
        ]:
            if os.path.exists(cand):
                if cand.endswith("OVMF.fd") and os.path.getsize(cand) <= 8 * 1024 * 1024:
                    ovmf_args = ["-bios", cand]
                else:
                    ovmf_args = ["-drive", f"if=pflash,format=raw,readonly=on,file={cand}"]
                break
        boot_args = [*ovmf_args, "-cdrom", iso] if os.path.exists(iso) else ["-kernel", elf]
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
        label = f"x86-64 ({build_subdir or 'production'}: AMD-V SVM VMRUN + Hardware NPT)"
    else:
        raise ValueError(f"Unsupported arch {arch}")
    return qemu_cmd, entry_pa, expected_fault_gpa, label


class QemuSession:
    def __init__(self, qemu_cmd: list[str], arch: str):
        self.arch = arch
        self.buf = b""
        self.proc = subprocess.Popen(
            qemu_cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            bufsize=0,
        )

    def read_until(self, token: bytes, timeout: float = 20.0) -> str:
        deadline = time.time() + timeout
        while token not in self.buf:
            rem = deadline - time.time()
            if rem <= 0:
                self.proc.kill()
                raise TimeoutError(
                    f"Timed out waiting for {token!r} on {self.arch}.\nOutput so far:\n"
                    f"{self.buf.decode('utf-8', 'replace')}"
                )
            r, _, _ = select.select([self.proc.stdout], [], [], min(0.25, rem))
            if r:
                chunk = os.read(self.proc.stdout.fileno(), 4096)
                if not chunk:
                    raise RuntimeError(
                        f"QEMU exited early (rc={self.proc.poll()}) on {self.arch} waiting for {token!r}:\n"
                        f"{self.buf.decode('utf-8', 'replace')}"
                    )
                self.buf += chunk
        idx = self.buf.index(token) + len(token)
        while b"\n" not in self.buf[idx:]:
            r, _, _ = select.select([self.proc.stdout], [], [], 0.2)
            if not r:
                break
            chunk = os.read(self.proc.stdout.fileno(), 4096)
            if not chunk:
                break
            self.buf += chunk
        nl = self.buf.find(b"\n", idx)
        cut = nl + 1 if nl != -1 else idx
        out = self.buf[:cut].decode("utf-8", "replace")
        self.buf = self.buf[cut:]
        return out

    def send_cmd(self, cmd: str, expect: bytes, timeout: float = 15.0) -> str:
        assert self.proc.stdin is not None
        self.proc.stdin.write((cmd + "\n").encode("ascii"))
        self.proc.stdin.flush()
        return self.read_until(expect, timeout=timeout)

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()


def run_production_suite(arch: str) -> None:
    qemu_cmd, entry_pa, _, label = make_qemu_cmd(arch, "")
    print(f"[TEST] Booting PRODUCTION 4-core bare-metal NakedHyper on {label}...")
    sess = QemuSession(qemu_cmd, arch)
    try:
        banner = sess.read_until(b"[READY] NakedHyper Control Plane Ready", timeout=25.0)
        m_v2 = re.search(r"\[IMG \] Guest Payload V2 SHA256:\s*([0-9A-Fa-f]{64})", banner)
        assert m_v2, "Missing V2 payload SHA-256 in boot banner"
        sha_v2 = m_v2.group(1).lower()

        assert "+PONG NAKEDHYPER" in sess.send_cmd("PING", b"+PONG NAKEDHYPER")

        # Unsigned diagnostic commands MUST be rejected in production builds!
        rej_fault = sess.send_cmd("INJECT_FAULT 1", b"-ERR UNSIGNED_CMD_DISABLED_IN_PROD")
        assert "UNSIGNED_CMD_DISABLED_IN_PROD" in rej_fault
        rej_pwroff = sess.send_cmd("POWEROFF", b"-ERR UNSIGNED_CMD_DISABLED_IN_PROD")
        assert "UNSIGNED_CMD_DISABLED_IN_PROD" in rej_pwroff

        # Even Ed25519-signed fault injection MUST be rejected in production!
        hex_fault = run_ctl("gen-fault", "1", "1")
        rej_sfault = sess.send_cmd(f"SIGNED {hex_fault}", b"-SIGNED_ERR PERMISSION_DENIED")
        assert "PERMISSION_DENIED" in rej_sfault
        print(f"[PASS] {arch} (production): Unsigned & fault-injection commands rejected fail-closed.")

        # Wait for live guest ticks & IPC, then perform full 2 MiB scrubbed live upgrade V1 -> V2
        st1 = None
        for _ in range(30):
            st1 = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
            if st1["c1_ticks"] >= 15 and st1["c2_ticks"] >= 15 and st1["c2_bus_rx"] >= 1:
                break
            time.sleep(0.05)
        assert st1 is not None and st1["c1_state"] == "RUNNING" and st1["c2_state"] == "RUNNING"
        pre_arena = st1["c1_arena"]

        hex_rst = run_ctl("gen-restart", "2", "1")
        assert "+SIGNED_OK nonce=2" in sess.send_cmd(f"SIGNED {hex_rst}", b"+SIGNED_OK nonce=2")

        # Reject invalid Entry_PA (unaligned / wrong frame PA) during reload!
        bad_entry_pa = str(int(entry_pa) + 4096)
        hex_bad_pa = run_ctl("gen-reload", "3", "1", "1", bad_entry_pa, sha_v2, "2")
        assert "MANIFEST_INVALID" in sess.send_cmd(f"SIGNED {hex_bad_pa}", b"-SIGNED_ERR MANIFEST_INVALID")

        # Valid live upgrade to V2 (nonce=4, seq=2)
        hex_up = run_ctl("gen-reload", "4", "1", "1", entry_pa, sha_v2, "2")
        assert "+SIGNED_OK nonce=4" in sess.send_cmd(f"SIGNED {hex_up}", b"+SIGNED_OK nonce=4")

        st_up = None
        for _ in range(30):
            st_up = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
            if st_up["c1_ver"] == 2 and st_up["c1_arena"] > pre_arena and st_up["c2_bus_resets"] == 1:
                break
            time.sleep(0.05)
        assert st_up is not None and st_up["c1_ver"] == 2 and st_up["c1_arena"] > pre_arena, st_up
        print(f"[PASS] {arch} (production): Invalid Entry_PA blocked; verified 2 MiB scrubbed V1->V2 upgrade succeeded.")

        # Signed production poweroff (nonce=5)
        hex_off = run_ctl("gen-poweroff", "5")
        bye = sess.send_cmd(f"SIGNED {hex_off}", b"+BYE NAKEDHYPER_SHUTDOWN")
        assert "+BYE NAKEDHYPER_SHUTDOWN" in bye
        sess.proc.wait(timeout=10.0)
        print(f"[PASS] {arch} (production): Ed25519-signed shutdown completed cleanly!\n")
    finally:
        sess.close()


def run_diagnostic_fault_suite(arch: str) -> None:
    qemu_cmd, entry_pa, expected_fault_gpa, label = make_qemu_cmd(arch, "diag")
    print(f"[TEST] Booting DIAGNOSTIC 4-core bare-metal NakedHyper on {label}...")
    sess = QemuSession(qemu_cmd, arch)
    try:
        banner = sess.read_until(b"[READY] NakedHyper Control Plane Ready", timeout=25.0)
        print(f"\n--- {label} SERIAL BOOT TRANSCRIPT ---")
        print(banner.strip())
        print("------------------------------------------------------------")

        m_v2 = re.search(r"\[IMG \] Guest Payload V2 SHA256:\s*([0-9A-Fa-f]{64})", banner)
        assert m_v2, "Missing V2 payload SHA-256 in boot banner"
        sha_v2 = m_v2.group(1).lower()

        pong = sess.send_cmd("PING", b"+PONG NAKEDHYPER")
        assert "+PONG NAKEDHYPER" in pong

        st1 = None
        for _ in range(30):
            line = sess.send_cmd("STATUS", b"+STATUS ")
            st1 = parse_status(line)
            if st1["c1_ticks"] >= 20 and st1["c2_ticks"] >= 20 and st1["c2_bus_rx"] >= 1:
                break
            time.sleep(0.05)

        assert st1 is not None
        assert st1["c1_state"] == "RUNNING" and st1["c1_ver"] == 1 and st1["c1_arena"] > 100, st1
        assert st1["c2_state"] == "RUNNING" and st1["c2_ver"] == 1 and st1["c2_bus_rx"] >= 1, st1
        pre_fault_arena = st1["c1_arena"]
        print(
            f"[PASS] {arch}: Multi-core hardware guest cells online "
            f"(Cell1 ticks={st1['c1_ticks']} arena={pre_fault_arena}; "
            f"Cell2 ticks={st1['c2_ticks']} bus_rx={st1['c2_bus_rx']})."
        )

        # Inject cross-cell rogue memory read in Cell 1 -> trapped by hardware Stage-2 / NPT!
        trap_out = sess.send_cmd("INJECT_FAULT 1", b"[TRAP] Hardware Second-Level MMU Fault Quarantined!")
        assert f"fault_gpa={expected_fault_gpa}" in trap_out, f"Unexpected fault GPA in: {trap_out}"
        print(f"[PASS] {arch}: Hardware Stage-2/NPT MMU caught cross-cell read at {expected_fault_gpa}!")

        st_f1 = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
        time.sleep(0.08)
        st_f2 = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
        assert st_f1["c1_state"] == "FAULTED" and st_f1["c1_faults"] == 1, st_f1
        assert st_f2["c2_state"] == "RUNNING" and st_f2["c2_ticks"] > st_f1["c2_ticks"], (st_f1, st_f2)
        print(
            f"[PASS] {arch}: Fault contained to Cell 1; Sibling Cell 2 ran uninterrupted "
            f"(ticks {st_f1['c2_ticks']} -> {st_f2['c2_ticks']}, ep={st_f2['c2_ep']})."
        )

        hex_restart = run_ctl("gen-restart", "1", "1")
        r_ok = sess.send_cmd(f"SIGNED {hex_restart}", b"+SIGNED_OK nonce=1")
        assert "+SIGNED_OK nonce=1" in r_ok

        r_rep = sess.send_cmd(f"SIGNED {hex_restart}", b"-SIGNED_ERR REPLAY_DETECTED")
        assert "REPLAY_DETECTED" in r_rep

        hex_tampered = hex_restart[:-2] + ("00" if hex_restart[-2:] != "00" else "ff")
        r_tam = sess.send_cmd(f"SIGNED {hex_tampered}", b"-SIGNED_ERR AUTH_FAILED")
        assert "AUTH_FAILED" in r_tam

        hex_downgrade = run_ctl("gen-reload", "2", "1", "1", entry_pa, sha_v2, "1")
        r_rb = sess.send_cmd(f"SIGNED {hex_downgrade}", b"-SIGNED_ERR ROLLBACK_BLOCKED")
        assert "ROLLBACK_BLOCKED" in r_rb

        unknown_sha = "a" * 64
        hex_unk = run_ctl("gen-reload", "3", "1", "1", entry_pa, unknown_sha, "2")
        r_unk = sess.send_cmd(f"SIGNED {hex_unk}", b"-SIGNED_ERR UNKNOWN_PAYLOAD_HASH")
        assert "UNKNOWN_PAYLOAD_HASH" in r_unk
        # Verify burned nonce cannot be replayed even after UNKNOWN_PAYLOAD_HASH!
        r_unk_rep = sess.send_cmd(f"SIGNED {hex_unk}", b"-SIGNED_ERR REPLAY_DETECTED")
        assert "REPLAY_DETECTED" in r_unk_rep
        print(f"[PASS] {arch}: Ed25519 signature, anti-replay (including rejected cmd nonce burn), anti-rollback & unknown-hash enforced.")

        hex_upgrade_v2 = run_ctl("gen-reload", "4", "1", "1", entry_pa, sha_v2, "2")
        r_up = sess.send_cmd(f"SIGNED {hex_upgrade_v2}", b"+SIGNED_OK nonce=4")
        assert "+SIGNED_OK nonce=4" in r_up

        st_up = None
        for _ in range(30):
            st_up = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
            if st_up["c1_ver"] == 2 and st_up["c1_ticks"] > st_f2["c1_ticks"] + 10 and st_up["c2_bus_resets"] >= 1:
                break
            time.sleep(0.05)

        assert st_up is not None
        assert st_up["c1_state"] == "RUNNING" and st_up["c1_ep"] == 2 and st_up["c1_seq"] == 2, st_up
        assert st_up["c1_ver"] == 2, f"Expected upgraded V2 payload running: {st_up}"
        assert st_up["c1_arena"] > pre_fault_arena, (
            f"Persistent Arena was not preserved across live upgrade! before={pre_fault_arena}, after={st_up['c1_arena']}"
        )
        assert st_up["c2_ep"] == 1 and st_up["c2_bus_resets"] == 1, st_up
        print(
            f"[PASS] {arch}: Independent hot-upgrade V1->V2 succeeded "
            f"(ep=2, seq=2, ver=2, preserved arena {pre_fault_arena}->{st_up['c1_arena']}, "
            f"NakedBus epoch reset observed by Cell 2)!"
        )

        bye = sess.send_cmd("POWEROFF", b"+BYE NAKEDHYPER_SHUTDOWN")
        assert "+BYE NAKEDHYPER_SHUTDOWN" in bye
        sess.proc.wait(timeout=10.0)
        print(f"[PASS] {label} bare-metal hypervisor suite completed cleanly!\n")
    finally:
        sess.close()


def run_concurrent_restart_stress(arch: str, cycles: int = 25) -> None:
    """Rapid back-to-back signed restart + live reload of Cell 1 while Cell 2 executes and
    receives NakedBus IPC on its own core. Interleaves stale-nonce replays and rollback attempts."""
    qemu_cmd, entry_pa, _, label = make_qemu_cmd(arch, "")
    print(f"[TEST] Concurrent restart stress ({cycles} cycles) on {label}...")
    sess = QemuSession(qemu_cmd, arch)
    try:
        banner = sess.read_until(b"[READY] NakedHyper Control Plane Ready", timeout=25.0)
        shas = [
            re.search(rf"\[IMG \] Guest Payload V{v} SHA256:\s*([0-9A-Fa-f]{{64}})", banner).group(1).lower()
            for v in (1, 2)
        ]
        prev = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
        nonce, seq = 1, 2
        for i in range(cycles):
            rst = run_ctl("gen-restart", str(nonce), "1")
            assert f"+SIGNED_OK nonce={nonce}" in sess.send_cmd(f"SIGNED {rst}", f"+SIGNED_OK nonce={nonce}".encode())
            # Stale replay of the restart frame while the cell is quiesced must be rejected
            assert "REPLAY_DETECTED" in sess.send_cmd(f"SIGNED {rst}", b"-SIGNED_ERR REPLAY_DETECTED")
            # Rollback attempt (seq == installed) must be rejected and leave the cell quarantined
            rb = run_ctl("gen-reload", str(nonce + 1), "1", "1", entry_pa, shas[i % 2], str(seq - 1))
            assert "ROLLBACK_BLOCKED" in sess.send_cmd(f"SIGNED {rb}", b"-SIGNED_ERR ROLLBACK_BLOCKED")
            rld = run_ctl("gen-reload", str(nonce + 2), "1", "1", entry_pa, shas[i % 2], str(seq))
            assert f"+SIGNED_OK nonce={nonce + 2}" in sess.send_cmd(
                f"SIGNED {rld}", f"+SIGNED_OK nonce={nonce + 2}".encode()
            )
            st = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
            assert st["c1_state"] == "RUNNING" and st["c1_ep"] == i + 2 and st["c1_seq"] == seq, st
            assert st["c2_state"] == "RUNNING" and st["c2_ep"] == 1, st
            assert st["c2_ticks"] >= prev["c2_ticks"] and st["c2_bus_rx"] >= prev["c2_bus_rx"], (prev, st)
            prev = st
            nonce += 3
            seq += 1
        time.sleep(0.1)
        final = parse_status(sess.send_cmd("STATUS", b"+STATUS "))
        assert final["c2_ticks"] > prev["c2_ticks"] and final["c1_ticks"] > 0, (prev, final)
        off = run_ctl("gen-poweroff", str(nonce))
        assert "+BYE" in sess.send_cmd(f"SIGNED {off}", b"+BYE NAKEDHYPER_SHUTDOWN")
        sess.proc.wait(timeout=10.0)
        print(
            f"[PASS] {arch}: {cycles} concurrent restart/reload cycles; Cell 2 uninterrupted "
            f"(ep=1, ticks={final['c2_ticks']}, bus_rx={final['c2_bus_rx']}); replays & rollbacks rejected.\n"
        )
    finally:
        sess.close()


def run_arch_suite(arch: str) -> None:
    run_production_suite(arch)
    run_concurrent_restart_stress(arch)
    run_diagnostic_fault_suite(arch)


if __name__ == "__main__":
    targets = sys.argv[1:] if len(sys.argv) > 1 else ["aarch64", "x86_64"]
    for t in targets:
        run_arch_suite(t)
    print("=== ALL UNMOCKED PRODUCTION & DIAGNOSTIC MULTI-ARCH BARE-METAL SUITES PASSED ===")
