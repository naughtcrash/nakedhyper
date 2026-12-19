#!/usr/bin/env python3
"""
NakedHyper Phase G — Specification Non-Vacuity & Negative Proof Mutation Suite

Verifies two critical properties of the SPARK formal specifications:
  1. Non-Vacuity (M1): Injecting `pragma Assert (False);` at the end of core
     verified procedures causes GNATprove to FAIL, proving preconditions and
     callee postconditions are consistent (non-contradictory / non-vacuous).
  2. Soundness / Sensitivity of Security & Temporal Partitioning Contracts (M2..M12):
     Deliberately introducing 11 critical hypervisor & fractional-scheduler bugs
     (incomplete 64 KiB scrubbing, stale guest-exit epoch races, W^X violations,
     NPT disablement, ARM64 EL2 privilege escalation, unsigned production
     shutdown leaks, CPU share overcommitment > 100%, strict-mode slack theft,
     omitted AMD-V INTR preemption intercept, and mixing fractional sharing onto
     a Dedicated core) causes GNATprove to REJECT every mutated implementation.

Runs in an isolated temporary directory so the working tree is never modified.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]


def build_env() -> dict:
    env = os.environ.copy()
    if sys.platform == "darwin":
        env.setdefault("MACOSX_DEPLOYMENT_TARGET", "15.0")
    home = Path.home()
    paths = [str(home / ".alire" / "bin"), str(home / ".local" / "bin")]
    tc_root = home / ".local" / "share" / "alire" / "toolchains"
    if tc_root.is_dir():
        for pat in ("gnat_native*", "gprbuild*"):
            matches = sorted(tc_root.glob(pat))
            if matches:
                paths.append(str(matches[-1] / "bin"))
    rel_root = home / ".local" / "share" / "alire" / "releases"
    if rel_root.is_dir():
        matches = sorted(rel_root.glob("gnatprove*"))
        if matches:
            paths.append(str(matches[-1] / "bin"))
    env["PATH"] = ":".join(paths + [env.get("PATH", "")])
    return env


def resolve_subp_spec(ws: Path, spec_rel: str, subp_name: str) -> str:
    """Locate the exact declaration line of `procedure/function <subp_name>` in `spec_rel`."""
    spec_path = ws / spec_rel
    pat = re.compile(rf"^\s*(?:procedure|function)\s+{re.escape(subp_name)}\b", re.I)
    for lineno, line in enumerate(spec_path.read_text(encoding="utf-8").splitlines(), start=1):
        if pat.match(line):
            return f"{spec_path.name}:{lineno}"
    raise RuntimeError(f"Could not find declaration of {subp_name} in {spec_rel}")


MUTATIONS = [
    {
        "id": "M1_NON_VACUITY_WITNESS",
        "expect": r"nakedhyper_runtime_core\.adb:\d+:\d+: medium: assertion might fail",
        "desc": "Inject pragma Assert (False) in Commit_Scheduled_Step_Exit to prove preconditions are non-vacuous",
        "file": "src/hypervisor/nakedhyper_runtime_core.adb",
        "spec_file": "src/hypervisor/nakedhyper_runtime_core.ads",
        "subp_name": "Commit_Scheduled_Step_Exit",
        "target": "            end if;\n         end;\n      end if;\n   end Commit_Scheduled_Step_Exit;",
        "replacement": "            end if;\n         end;\n      end if;\n      pragma Assert (False);\n   end Commit_Scheduled_Step_Exit;",
    },
    {
        "id": "M2_HYPERVISOR_FRAME_LEAK",
        "expect": r"nakedhyper_s2mmu\.adb:\d+:\d+: medium: .*(Table_Out|postcondition|loop invariant)",
        "desc": "Map hypervisor frame 0 into guest Stage-2 table instead of 0",
        "file": "src/core/nakedhyper_s2mmu.adb",
        "spec_file": "src/core/nakedhyper_s2mmu.ads",
        "subp_name": "Build_Cell_S2_Table",
        "target": "         else\n            Table_Out (F) := 0;\n         end if;",
        "replacement": "         else\n            Table_Out (F) := (if F = 0 then 1 else 0);\n         end if;",
    },
    {
        "id": "M3_STAGE2_WX_VIOLATION",
        "expect": r"nakedhyper_s2mmu\.ad[sb]:\d+:\d+: medium: postcondition might fail, cannot prove not \(ARM64_S2_Is_Writable",
        "desc": "Omit ARM64_S2_XN on writable Stage-2 descriptor (creating RWX guest mapping)",
        "file": "src/core/nakedhyper_s2mmu.adb",
        "spec_file": "src/core/nakedhyper_s2mmu.ads",
        "subp_name": "Encode_ARM64_S2_Block",
        "target": "      if Perm = Perm_RW then\n         Base := Base or ARM64_S2_AP_RW or ARM64_S2_XN;",
        "replacement": "      if Perm = Perm_RW then\n         Base := Base or ARM64_S2_AP_RW;",
    },
    {
        "id": "M4_PARTIAL_64K_SCRUB_REGRESSION",
        "expect": r"nakedhyper_arch_spec\.(adb|ads):\d+:\d+: medium: postcondition might fail",
        "desc": "Scrub only 16 pages (64 KiB) instead of full 512 pages (2 MiB) of Code_Frame (Baseline Defect B-2)",
        "file": "src/arch/nakedhyper_arch_spec.adb",
        "spec_file": "src/arch/nakedhyper_arch_spec.ads",
        "subp_name": "Compute_Cell_Scrub_Plan",
        "target": "         Code_Start_Page_4K => 0,\n         Code_Page_Count_4K => Pages_4K_Per_Frame,\n         Data_Frame         => Data_Frame,",
        "replacement": "         Code_Start_Page_4K => 0,\n         Code_Page_Count_4K => 16,\n         Data_Frame         => Data_Frame,",
    },
    {
        "id": "M5_STALE_EPOCH_EXIT_REGRESSION",
        "expect": r"nakedhyper_runtime_core\.(adb|ads):\d+:\d+: medium: postcondition might fail",
        "desc": "Drop Lease_Epoch equality guard in Commit_Scheduled_Step_Exit (Baseline Defect B-1)",
        "file": "src/hypervisor/nakedhyper_runtime_core.adb",
        "spec_file": "src/hypervisor/nakedhyper_runtime_core.ads",
        "subp_name": "Commit_Scheduled_Step_Exit",
        "target": "      if RT.H.Cells (Cell).State /= Cell_Running\n        or else RT.H.Cells (Cell).Epoch /= Lease_Epoch\n      then",
        "replacement": "      if RT.H.Cells (Cell).State /= Cell_Running then",
    },
    {
        "id": "M6_X86_NPT_DISABLED_VMCB",
        "expect": r"nakedhyper_arch_spec\.ads:\d+:\d+: medium: postcondition might fail, cannot prove (X86_VMCB_Isolation_Safe|VMCB_Read_U64 .*VMCB_Off_NP_Enable)",
        "desc": "Set VMCB NP_ENABLE = 0 instead of 1 (disabling AMD-V Nested Paging isolation)",
        "file": "src/arch/nakedhyper_arch_spec.adb",
        "spec_file": "src/arch/nakedhyper_arch_spec.ads",
        "subp_name": "Build_X86_Initial_VMCB",
        "target": "      VMCB_Write_U64 (VMCB_Out, VMCB_Off_NP_Enable,       1);",
        "replacement": "      VMCB_Write_U64 (VMCB_Out, VMCB_Off_NP_Enable,       0);",
    },
    {
        "id": "M7_ARM64_EL2_PRIVILEGE_ESCALATION",
        "expect": r"nakedhyper_arch_spec\.ads:\d+:\d+: medium: postcondition might fail, cannot prove",
        "desc": "Set guest SPSR_EL2 M[3:0] to EL2h (0x3C9) instead of EL1h (0x3C5)",
        "file": "src/arch/nakedhyper_arch_spec.adb",
        "spec_file": "src/arch/nakedhyper_arch_spec.ads",
        "subp_name": "Build_ARM64_Initial_Context",
        "target": "      Ctx_Out (33) := ARM64_SPSR_EL1h_Masked;",
        "replacement": "      Ctx_Out (33) := 16#0000_03C9#;",
    },
    {
        "id": "M8_UNSIGNED_PROD_POWEROFF_LEAK",
        "expect": r"nakedhyper_runtime_core\.(adb|ads):\d+:\d+: medium: postcondition might fail",
        "desc": "Accept unsigned POWEROFF even when Allow_Unsigned_Diag = False (Baseline Defect B-4)",
        "file": "src/hypervisor/nakedhyper_runtime_core.adb",
        "spec_file": "src/hypervisor/nakedhyper_runtime_core.ads",
        "subp_name": "Parse_Serial_Line",
        "target": "      elsif Line = \"POWEROFF\" then\n         if not Allow_Unsigned_Diag then\n            Kind_Out := Serial_Cmd_Rejected_Prod_Policy;\n         else\n            Kind_Out := Serial_Cmd_Diag_Poweroff;\n         end if;",
        "replacement": "      elsif Line = \"POWEROFF\" then\n         Kind_Out := Serial_Cmd_Diag_Poweroff;",
    },
    {
        "id": "M9_SCHED_OVERCOMMIT_ADMISSION",
        "expect": r"nakedhyper_sched\.(adb|ads):\d+:\d+: medium: (range check|postcondition) might fail",
        "desc": "Allow fractional CPU share admission exceeding 100% physical core capacity (Violates P1)",
        "file": "src/core/nakedhyper_sched.adb",
        "spec_file": "src/core/nakedhyper_sched.ads",
        "subp_name": "Admit_Cell",
        "target": "      if S.Allocated_Share + Share + S.Reserve_Share > Max_CPU_Share_Units\n        or else S.Allocated_Quota_Ticks + Q_Ticks + S.Reserve_Ticks > S.Period_Ticks\n      then",
        "replacement": "      if S.Allocated_Quota_Ticks + Q_Ticks + S.Reserve_Ticks > S.Period_Ticks then",
    },
    {
        "id": "M10_STRICT_MODE_SLACK_THEFT",
        "expect": r"nakedhyper_sched\.(adb|ads):\d+:\d+: medium: postcondition might fail",
        "desc": "Allow throttled cell to consume idle slack when Work_Conserving = False (Violates P2 / Strict Mode)",
        "file": "src/core/nakedhyper_sched.adb",
        "spec_file": "src/core/nakedhyper_sched.ads",
        "subp_name": "Dispatch_Next_Cell",
        "target": "      if S.Work_Conserving\n        and then Now_Tick < S.Next_Replenish_Tick\n        and then S.Next_Replenish_Tick - Now_Tick > S.Reserve_Ticks\n      then",
        "replacement": "      if Now_Tick < S.Next_Replenish_Tick\n        and then S.Next_Replenish_Tick - Now_Tick > S.Reserve_Ticks\n      then",
    },
    {
        "id": "M11_X86_PREEMPT_INTR_OMITTED",
        "expect": r"nakedhyper_arch_spec\.ads:\d+:\d+: medium: postcondition might fail, cannot prove (X86_VMCB_Isolation_Safe|VMCB_Read_U32 .*VMCB_Off_Intercept_Misc1)",
        "desc": "Omit INTERCEPT_INTR bit 0 in VMCB control area (allowing CLI guest to evade timer preemption)",
        "file": "src/arch/nakedhyper_arch_spec.adb",
        "spec_file": "src/arch/nakedhyper_arch_spec.ads",
        "subp_name": "Build_X86_Initial_VMCB",
        "target": "      VMCB_Write_U32 (VMCB_Out, VMCB_Off_Intercept_Misc1, X86_VMCB_Intercept_Misc1_Preempt);",
        "replacement": "      VMCB_Write_U32 (VMCB_Out, VMCB_Off_Intercept_Misc1, 16#8100_0000#);",
    },
    {
        "id": "M12_DEDICATED_FRACTIONAL_CORE_MIX",
        "expect": r"nakedhyper_partitions\.(adb|ads):\d+:\d+: medium: postcondition might fail",
        "desc": "Permit assigning a fractional cell onto an exclusively pinned Core_Dedicated physical core",
        "file": "src/core/nakedhyper_partitions.adb",
        "spec_file": "src/core/nakedhyper_partitions.ads",
        "subp_name": "Assign_Fractional_Core",
        "target": "      if P.Core_Modes (Core) = Core_Dedicated\n        or else P.Cell_Cores (Cell) /= No_Core\n      then",
        "replacement": "      if P.Cell_Cores (Cell) /= No_Core then",
    },
]


def main() -> None:
    env = build_env()
    with tempfile.TemporaryDirectory(prefix="nh_spark_mut_") as tmp:
        ws = Path(tmp) / "ws"
        ws.mkdir()
        for sub in ("src", "boot", "crypto", "verification"):
            shutil.copytree(REPO_ROOT / sub, ws / sub, symlinks=True)

        for mut in MUTATIONS:
            mut["subp"] = resolve_subp_spec(ws, mut["spec_file"], mut["subp_name"])

        lib_dir = ws / "verification" / "spark" / "lib_nacl"
        if not (lib_dir / "libsparknacl.a").exists():
            subprocess.run(
                ["gprbuild", "-p", "-P", str(ws / "verification/spark/sparknacl_build.gpr"), "-j0"],
                env=env,
                check=True,
                stdout=subprocess.DEVNULL,
            )

        gpr = str(ws / "verification" / "spark" / "nakedhyper_spark.gpr")
        obj_dir = ws / "verification" / "spark" / "obj"

        for subp in sorted({m["subp"] for m in MUTATIONS}):
            shutil.rmtree(obj_dir, ignore_errors=True)
            ctl = subprocess.run(
                ["gnatprove", "-P", gpr, f"--limit-subp={subp}", "-j0", "--report=fail"],
                env=env,
                capture_output=True,
                text=True,
            )
            ctl_out = (ctl.stdout or "") + (ctl.stderr or "")
            if ctl.returncode != 0 or "medium:" in ctl_out or "high:" in ctl_out:
                print(f"[FAIL] Control proof of unmutated {subp} is not clean:\n{ctl_out}")
                sys.exit(1)
            print(f"[CONTROL] {subp}: proves cleanly unmutated", flush=True)

        for mut in MUTATIONS:
            shutil.rmtree(obj_dir, ignore_errors=True)
            fpath = ws / mut["file"]
            orig_text = fpath.read_text(encoding="utf-8")
            if mut["target"] not in orig_text:
                raise RuntimeError(f"Target snippet not found for {mut['id']} in {mut['file']}")
            fpath.write_text(orig_text.replace(mut["target"], mut["replacement"], 1), encoding="utf-8")

            try:
                res = subprocess.run(
                    [
                        "gnatprove",
                        "-P", gpr,
                        f"--limit-subp={mut['subp']}",
                        "-j0",
                        "--report=fail",
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                )
                combined = (res.stdout or "") + "\n" + (res.stderr or "")
                diags = [ln.strip() for ln in combined.splitlines() if "medium:" in ln or "high:" in ln]
                hit = [d for d in diags if re.search(mut["expect"], d)]
                if not hit:
                    print(f"[FAIL] Mutation {mut['id']} not caught by the EXPECTED check ({mut['expect']}).\n"
                          + "\n".join(diags or [combined]))
                    sys.exit(1)
                first_diag = hit[0]
                print(f"[CAUGHT] {mut['id']:34s} -> {first_diag}", flush=True)
            finally:
                fpath.write_text(orig_text, encoding="utf-8")

    print(f"=== [PASS] All {len(MUTATIONS)}/{len(MUTATIONS)} SPARK non-vacuity & security-mutation checks caught! ===")


if __name__ == "__main__":
    main()
