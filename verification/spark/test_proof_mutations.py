#!/usr/bin/env python3
"""
NakedHyper Phase G — Specification Non-Vacuity & Negative Proof Mutation Suite

Verifies two critical properties of the SPARK formal specifications:
  1. Non-Vacuity (M1): Injecting `pragma Assert (False);` at the end of core
     verified procedures causes GNATprove to FAIL, proving preconditions and
     callee postconditions are consistent (non-contradictory / non-vacuous).
  2. Soundness / Sensitivity of Security Contracts (M2..M8): Deliberately
     introducing 7 critical hypervisor bugs (including baseline regressions for
     incomplete 64 KiB scrubbing, stale guest-exit epoch races, W^X violations,
     NPT disablement, ARM64 EL2 privilege escalation, and unsigned production
     shutdown leaks) causes GNATprove to REJECT every mutated implementation.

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


MUTATIONS = [
    {
        "id": "M1_NON_VACUITY_WITNESS",
        "expect": r"nakedhyper_runtime_core\.adb:\d+:\d+: medium: assertion might fail",
        "desc": "Inject pragma Assert (False) in Commit_Guest_Step_Exit to prove preconditions are non-vacuous",
        "file": "src/hypervisor/nakedhyper_runtime_core.adb",
        "unit": "nakedhyper_runtime_core.adb",
        "subp": "nakedhyper_runtime_core.ads:308",
        "target": "      pragma Assert (Runtime_Well_Formed (RT));\n   end Commit_Guest_Step_Exit;",
        "replacement": "      pragma Assert (Runtime_Well_Formed (RT));\n      pragma Assert (False);\n   end Commit_Guest_Step_Exit;",
    },
    {
        "id": "M2_HYPERVISOR_FRAME_LEAK",
        "expect": r"nakedhyper_s2mmu\.adb:\d+:\d+: medium: .*(Table_Out|postcondition|loop invariant)",
        "desc": "Map hypervisor frame 0 into guest Stage-2 table instead of 0",
        "file": "src/core/nakedhyper_s2mmu.adb",
        "unit": "nakedhyper_s2mmu.adb",
        "subp": "nakedhyper_s2mmu.ads:119",
        "target": "         else\n            Table_Out (F) := 0;\n         end if;",
        "replacement": "         else\n            Table_Out (F) := (if F = 0 then 1 else 0);\n         end if;",
    },
    {
        "id": "M3_STAGE2_WX_VIOLATION",
        "expect": r"nakedhyper_s2mmu\.ad[sb]:\d+:\d+: medium: postcondition might fail, cannot prove not \(ARM64_S2_Is_Writable",
        "desc": "Omit ARM64_S2_XN on writable Stage-2 descriptor (creating RWX guest mapping)",
        "file": "src/core/nakedhyper_s2mmu.adb",
        "unit": "nakedhyper_s2mmu.adb",
        "subp": "nakedhyper_s2mmu.ads:66",
        "target": "      if Perm = Perm_RW then\n         Base := Base or ARM64_S2_AP_RW or ARM64_S2_XN;",
        "replacement": "      if Perm = Perm_RW then\n         Base := Base or ARM64_S2_AP_RW;",
    },
    {
        "id": "M4_PARTIAL_64K_SCRUB_REGRESSION",
        "expect": r"nakedhyper_arch_spec\.(adb|ads):\d+:\d+: medium: postcondition might fail",
        "desc": "Scrub only 16 pages (64 KiB) instead of full 512 pages (2 MiB) of Code_Frame (Baseline Defect B-2)",
        "file": "src/arch/nakedhyper_arch_spec.adb",
        "unit": "nakedhyper_arch_spec.adb",
        "subp": "nakedhyper_arch_spec.ads:165",
        "target": "         Code_Start_Page_4K => 0,\n         Code_Page_Count_4K => Pages_4K_Per_Frame,\n         Data_Frame         => Data_Frame,",
        "replacement": "         Code_Start_Page_4K => 0,\n         Code_Page_Count_4K => 16,\n         Data_Frame         => Data_Frame,",
    },
    {
        "id": "M5_STALE_EPOCH_EXIT_REGRESSION",
        "expect": r"nakedhyper_runtime_core\.(adb|ads):\d+:\d+: medium: postcondition might fail",
        "desc": "Drop Lease_Epoch equality guard in Commit_Guest_Step_Exit (Baseline Defect B-1)",
        "file": "src/hypervisor/nakedhyper_runtime_core.adb",
        "unit": "nakedhyper_runtime_core.adb",
        "subp": "nakedhyper_runtime_core.ads:308",
        "target": "      if RT.H.Cells (Cell).State /= Cell_Running\n        or else RT.H.Cells (Cell).Epoch /= Lease_Epoch\n      then",
        "replacement": "      if RT.H.Cells (Cell).State /= Cell_Running then",
    },
    {
        "id": "M6_X86_NPT_DISABLED_VMCB",
        "expect": r"nakedhyper_arch_spec\.ads:\d+:\d+: medium: postcondition might fail, cannot prove (X86_VMCB_Isolation_Safe|VMCB_Read_U64 .*VMCB_Off_NP_Enable)",
        "desc": "Set VMCB NP_ENABLE = 0 instead of 1 (disabling AMD-V Nested Paging isolation)",
        "file": "src/arch/nakedhyper_arch_spec.adb",
        "unit": "nakedhyper_arch_spec.adb",
        "subp": "nakedhyper_arch_spec.ads:407",
        "target": "      VMCB_Write_U64 (VMCB_Out, VMCB_Off_NP_Enable,       1);",
        "replacement": "      VMCB_Write_U64 (VMCB_Out, VMCB_Off_NP_Enable,       0);",
    },
    {
        "id": "M7_ARM64_EL2_PRIVILEGE_ESCALATION",
        "expect": r"nakedhyper_arch_spec\.ads:\d+:\d+: medium: postcondition might fail, cannot prove \(Ctx \(33\)",
        "desc": "Set guest SPSR_EL2 M[3:0] to EL2h (0x3C9) instead of EL1h (0x3C5)",
        "file": "src/arch/nakedhyper_arch_spec.adb",
        "unit": "nakedhyper_arch_spec.adb",
        "subp": "nakedhyper_arch_spec.ads:230",
        "target": "      Ctx_Out (33) := ARM64_SPSR_EL1h_Masked;",
        "replacement": "      Ctx_Out (33) := 16#0000_03C9#;",
    },
    {
        "id": "M8_UNSIGNED_PROD_POWEROFF_LEAK",
        "expect": r"nakedhyper_runtime_core\.(adb|ads):\d+:\d+: medium: postcondition might fail",
        "desc": "Accept unsigned POWEROFF even when Allow_Unsigned_Diag = False (Baseline Defect B-4)",
        "file": "src/hypervisor/nakedhyper_runtime_core.adb",
        "unit": "nakedhyper_runtime_core.adb",
        "subp": "nakedhyper_runtime_core.ads:151",
        "target": "      elsif Line = \"POWEROFF\" then\n         if not Allow_Unsigned_Diag then\n            Kind_Out := Serial_Cmd_Rejected_Prod_Policy;\n         else\n            Kind_Out := Serial_Cmd_Diag_Poweroff;\n         end if;",
        "replacement": "      elsif Line = \"POWEROFF\" then\n         Kind_Out := Serial_Cmd_Diag_Poweroff;",
    },
]


def main() -> None:
    env = build_env()
    with tempfile.TemporaryDirectory(prefix="nh_spark_mut_") as tmp:
        ws = Path(tmp) / "ws"
        ws.mkdir()
        for sub in ("src", "boot", "crypto", "verification"):
            shutil.copytree(REPO_ROOT / sub, ws / sub, symlinks=True)

        # Ensure sparknacl static lib exists in ws
        lib_dir = ws / "verification" / "spark" / "lib_nacl"
        if not (lib_dir / "libsparknacl.a").exists():
            subprocess.run(
                ["gprbuild", "-p", "-P", str(ws / "verification/spark/sparknacl_build.gpr"), "-j0"],
                env=env,
                check=True,
                stdout=subprocess.DEVNULL,
            )

        gpr = str(ws / "verification" / "spark" / "nakedhyper_spark.gpr")
        out_path = ws / "verification" / "spark" / "obj" / "gnatprove" / "gnatprove.out"

        # Control: every mutated subprogram must prove cleanly UNMUTATED under the same
        # (project) proof switches, otherwise a "catch" could be a spurious failure.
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
