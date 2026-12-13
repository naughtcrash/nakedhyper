#!/usr/bin/env python3
"""
NakedHyper `tcb-minimization` CI gate
=====================================
Inventories the trusted computing base of the NakedHyper bare-metal images (and the
linked NakedCore subset) and REJECTS any unauthorized expansion relative to the
committed, reviewed budget in verification/tcb_budget.json.

Checks (each violation fails the gate):
  1. Every Ada unit under src/ and boot/ declares an explicit SPARK_Mode.
  2. Every SPARK_Mode => On unit under src/ and boot/ is inside a GNATprove project
     source dir (no silent proof exclusion).
  3. Every unverified file (SPARK_Mode Off, outside the proof project, assembly) is
     listed in the budget with a non-empty justification AND security review, and
     does not exceed its budgeted ELOC / Import / address-overlay / inline-Asm /
     Unchecked_Conversion counts.
  4. Zero `pragma Assume`, zero `pragma Annotate (GNATprove, ...)` and zero
     `SPARK_Mode (Off)` inside proved units (proof suppressions).
  5. No new assembly files; no new imported routines (counted per file).
  6. No global `-gnatp` runtime-check suppression in bare-metal image projects.
  7. No Ed25519 private signing seed material in hypervisor image sources.
  8. Verified Ada ELOC does not fall below the ratchet floor; unverified totals do
     not exceed the budgeted ceilings.
  9. If a GNATprove summary is present: zero Unproved and zero Justified VCs.

Equivalent per-file ratchets are applied to the linked NakedCore dependency subset.

Outputs: build/tcb/tcb_report.json (machine-readable) + build/tcb/tcb_report.md (human).

Usage:
  tools/tcb_minimization_gate.py                # enforce
  tools/tcb_minimization_gate.py --write-budget # regenerate budget skeleton (keeps
                                                # existing justifications; new entries
                                                # get TODO and are rejected until reviewed)
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
BUDGET = REPO / "verification" / "tcb_budget.json"
PROOF_GPR = REPO / "verification" / "spark" / "nakedhyper_spark.gpr"
GNATPROVE_OUT = REPO / "verification" / "spark" / "obj" / "gnatprove" / "gnatprove.out"
OUT_DIR = REPO / "build" / "tcb"

HYP_ROOTS = ["src", "boot"]
IMAGE_GPRS = ["boot/nakedhyper_x86_64.gpr", "boot/nakedhyper_aarch64.gpr"]
NAKEDCORE_LINKED = [
    "vendor/nakedcore/runtime/adainclude",
    "vendor/nakedcore/runtime_aarch64/adainclude",
    "vendor/nakedcore/src/core",
    "vendor/nakedcore/profiles/multicore",
    "vendor/nakedcore/src/arch",
    "vendor/nakedcore/src/drivers/serial",
    "vendor/nakedcore/src/boot",
    "vendor/nakedcore/src/cpu",
    "vendor/nakedcore/src/synchronization",
]
NAKEDCORE_GPR_GLOBS = ["vendor/nakedcore/runtime*/*.gpr", "vendor/nakedcore/*.gpr"]
METRICS = ["eloc", "imports", "addr_overlays", "inline_asm", "unchecked_conv"]
# Actual development root-seed literals (ASCII form and Ada byte-aggregate form "NAKEDHYP...").
# Identifiers such as the host-side signing API parameter `Provider_Seed` are not key material.
SECRET_PATTERNS = [
    rb"NAKEDHYPER_ROOT_SEED",
    rb"16#4E#\s*,\s*16#41#\s*,\s*16#4B#\s*,\s*16#45#\s*,\s*16#44#\s*,\s*16#48#\s*,\s*16#59#\s*,\s*16#50#",
]

RE_ON = re.compile(r"\bSPARK_Mode\s*(\(\s*On\s*\)|=>\s*On)", re.I)
RE_OFF = re.compile(r"\bSPARK_Mode\s*(\(\s*Off\s*\)|=>\s*Off)", re.I)


def strip_ada_comments(txt: str) -> str:
    out = []
    for line in txt.splitlines():
        # remove comments outside string literals (sufficient for this codebase)
        in_str = False
        cut = len(line)
        i = 0
        while i < len(line) - 1:
            c = line[i]
            if c == '"':
                in_str = not in_str
            elif not in_str and line[i:i + 2] == "--":
                cut = i
                break
            i += 1
        out.append(line[:cut])
    return "\n".join(out)


def ada_metrics(p: Path) -> dict:
    raw = p.read_text(encoding="utf-8", errors="replace")
    code = strip_ada_comments(raw)
    return {
        "eloc": sum(1 for ln in code.splitlines() if ln.strip()),
        "spark_on": bool(RE_ON.search(code)),
        "spark_off": bool(RE_OFF.search(code)),
        "imports": len(re.findall(r"\bImport\b\s*(=>|,|;)|\bpragma\s+Import\b|\bwith\s+Import\b", code)),
        "addr_overlays": len(re.findall(r"\bAddress\s*=>|'Address\s+use\b|\bTo_Address\b", code)),
        "inline_asm": len(re.findall(r"\bAsm\s*\(", code)),
        "unchecked_conv": len(re.findall(r"\bUnchecked_Conversion\b", code)),
        "pragma_assume": len(re.findall(r"\bpragma\s+Assume\b", code, re.I)),
        "pragma_annotate_gnatprove": len(re.findall(r"\bpragma\s+Annotate\s*\(\s*GNATprove", code, re.I)),
    }


def asm_metrics(p: Path) -> dict:
    txt = p.read_text(encoding="utf-8", errors="replace")
    txt = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), txt, flags=re.S)
    eloc = 0
    for ln in txt.splitlines():
        s = ln.strip()
        if s and not s.startswith(("//", "#", ";")):
            eloc += 1
    return {"eloc": eloc, "imports": 0, "addr_overlays": 0, "inline_asm": 0, "unchecked_conv": 0}


def proof_source_dirs() -> set[Path]:
    txt = PROOF_GPR.read_text()
    m = re.search(r"for\s+Source_Dirs\s+use\s*\((.*?)\);", txt, re.S)
    dirs: set[Path] = set()
    if not m:
        return dirs
    for entry in re.findall(r'"([^"]+)"(\s*&\s*Profile)?', m.group(1)):
        base, has_profile = entry
        profiles = ["production", "diagnostic"] if has_profile else [""]
        for prof in profiles:
            dirs.add((PROOF_GPR.parent / (base + prof)).resolve())
    return dirs


def iter_sources(roots: list[str]):
    for r in roots:
        base = REPO / r
        if not base.exists():
            continue
        for p in sorted(base.rglob("*")):
            if not p.is_file():
                continue
            rel = p.relative_to(REPO)
            if any(part.startswith("obj") or part in ("build", "bin") for part in rel.parts):
                continue
            if p.suffix in (".ads", ".adb", ".S", ".s"):
                yield p


def classify(p: Path, proof_dirs: set[Path], scope: str) -> dict:
    rel = str(p.relative_to(REPO))
    if p.suffix in (".S", ".s"):
        m = asm_metrics(p)
        guest_fixture = "guest_cells" in p.name
        return {"path": rel, "scope": scope, "lang": "asm", **m,
                "status": "untrusted_guest_payload" if guest_fixture else "unverified_asm"}
    m = ada_metrics(p)
    in_proof = scope == "nakedhyper" and p.parent.resolve() in proof_dirs
    if m["spark_off"]:
        status = "unverified_ada"
    elif m["spark_on"] and in_proof:
        status = "verified"
    elif m["spark_on"] and scope == "nakedhyper":
        status = "silently_excluded"
    elif scope == "nakedhyper":
        status = "missing_spark_mode"
    else:
        status = "unverified_ada"  # NakedCore units are not in the NakedHyper proof project
    return {"path": rel, "scope": scope, "lang": "ada", **m, "status": status}


def contract_only_interfaces(files: list[dict]) -> list[str]:
    """Verified SPARK specs whose (one or more) bodies are SPARK_Mode Off."""
    by_unit: dict[str, list[dict]] = {}
    for f in files:
        if f["lang"] == "ada" and f["scope"] == "nakedhyper":
            by_unit.setdefault(Path(f["path"]).stem, []).append(f)
    out = []
    for unit, fs in by_unit.items():
        specs = [f for f in fs if f["path"].endswith(".ads") and f["status"] == "verified"]
        bodies_off = [f for f in fs if f["path"].endswith(".adb") and f["status"] == "unverified_ada"]
        if specs and bodies_off:
            out.append(specs[0]["path"])
    return sorted(out)


def gpr_checks() -> tuple[list[str], list[dict]]:
    violations, findings = [], []
    gprs = [REPO / g for g in IMAGE_GPRS]
    for g in NAKEDCORE_GPR_GLOBS:
        gprs.extend(sorted(REPO.glob(g)))
    for g in gprs:
        if not g.exists():
            continue
        code = strip_ada_comments(g.read_text())
        hits = re.findall(r'"-gnatp"', code)
        findings.append({"gpr": str(g.relative_to(REPO)), "gnatp": len(hits)})
        if hits:
            violations.append(f"Global runtime-check suppression -gnatp in image project {g.relative_to(REPO)}")
    return violations, findings


def secret_checks() -> list[str]:
    v = []
    for p in iter_sources(HYP_ROOTS):
        data = p.read_bytes()
        for pat in SECRET_PATTERNS:
            if re.search(pat, data):
                v.append(f"Private signing seed material pattern {pat.decode()} in {p.relative_to(REPO)}")
    return v


def gnatprove_checks() -> tuple[list[str], dict | None]:
    if not GNATPROVE_OUT.exists():
        return [], None
    txt = GNATPROVE_OUT.read_text()
    m = re.search(r"^Total\s+(\d+)\s+.*?\s+(\S+)\s+(\S+)\s*$", txt, re.M)
    if not m:
        return ["Could not parse GNATprove summary Total line"], None
    total, justified, unproved = m.group(1), m.group(2), m.group(3)
    info = {"total_vcs": int(total), "justified": justified, "unproved": unproved}
    v = []
    if unproved != ".":
        v.append(f"GNATprove reports unproved VCs: {unproved}")
    if justified != ".":
        v.append(f"GNATprove reports justified (suppressed) VCs: {justified}")
    return v, info


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--write-budget", action="store_true")
    args = ap.parse_args()

    proof_dirs = proof_source_dirs()
    files = [classify(p, proof_dirs, "nakedhyper") for p in iter_sources(HYP_ROOTS)]
    # NakedCore's own src/**/aarch64 units are NOT linked into either image (the ARM64 image
    # uses NakedHyper's el2_boot.S + runtime_aarch64 only), so they are out of scope.
    files += [classify(p, proof_dirs, "nakedcore") for p in iter_sources(NAKEDCORE_LINKED)
              if not (str(p.relative_to(REPO)).startswith("vendor/nakedcore/src/") and "aarch64" in p.parts)]

    verified = [f for f in files if f["status"] == "verified"]
    unverified = [f for f in files if f["status"] in ("unverified_ada", "unverified_asm")]
    totals = {
        "nakedhyper_verified_ada_eloc": sum(f["eloc"] for f in verified),
        "nakedhyper_unverified_ada_eloc": sum(f["eloc"] for f in unverified if f["scope"] == "nakedhyper" and f["lang"] == "ada"),
        "nakedhyper_unverified_asm_eloc": sum(f["eloc"] for f in unverified if f["scope"] == "nakedhyper" and f["lang"] == "asm"),
        "nakedhyper_untrusted_guest_payload_asm_eloc": sum(f["eloc"] for f in files if f["status"] == "untrusted_guest_payload"),
        "nakedhyper_imports": sum(f["imports"] for f in files if f["scope"] == "nakedhyper"),
        "nakedhyper_addr_overlays": sum(f["addr_overlays"] for f in files if f["scope"] == "nakedhyper"),
        "nakedhyper_inline_asm": sum(f["inline_asm"] for f in files if f["scope"] == "nakedhyper"),
        "nakedhyper_unchecked_conv": sum(f["unchecked_conv"] for f in files if f["scope"] == "nakedhyper"),
        "nakedcore_unverified_ada_eloc": sum(f["eloc"] for f in unverified if f["scope"] == "nakedcore" and f["lang"] == "ada"),
        "nakedcore_unverified_asm_eloc": sum(f["eloc"] for f in unverified if f["scope"] == "nakedcore" and f["lang"] == "asm"),
        "nakedhyper_spark_off_units": sum(1 for f in files if f["scope"] == "nakedhyper" and f.get("spark_off")),
        "nakedhyper_contract_only_interfaces": len(contract_only_interfaces(files)),
    }

    budget = json.loads(BUDGET.read_text()) if BUDGET.exists() else {"schema": 1, "files": {}, "totals": {}}

    if args.write_budget:
        old = budget.get("files", {})
        newf = {}
        for f in unverified:
            prev = old.get(f["path"], {})
            newf[f["path"]] = {
                "scope": f["scope"],
                **{f"max_{k}": f[k] for k in METRICS},
                "justification": prev.get("justification", "TODO"),
                "security_review": prev.get("security_review", "TODO"),
            }
        budget = {
            "schema": 1,
            "description": budget.get("description", "Reviewed NakedHyper trusted-boundary budget. Every increase requires justification + security review."),
            "totals": {
                "min_nakedhyper_verified_ada_eloc": totals["nakedhyper_verified_ada_eloc"],
                "max_nakedhyper_unverified_ada_eloc": totals["nakedhyper_unverified_ada_eloc"],
                "max_nakedhyper_unverified_asm_eloc": totals["nakedhyper_unverified_asm_eloc"],
                "max_nakedcore_unverified_ada_eloc": totals["nakedcore_unverified_ada_eloc"],
                "max_nakedcore_unverified_asm_eloc": totals["nakedcore_unverified_asm_eloc"],
                "max_nakedhyper_spark_off_units": totals["nakedhyper_spark_off_units"],
            },
            "files": newf,
        }
        BUDGET.write_text(json.dumps(budget, indent=2) + "\n")
        print(f"[tcb-minimization] Budget skeleton written to {BUDGET.relative_to(REPO)}")
        return 0

    violations: list[str] = []
    for f in files:
        if f["status"] == "missing_spark_mode":
            violations.append(f"{f['path']}: no explicit SPARK_Mode (implicitly outside proof)")
        if f["status"] == "silently_excluded":
            violations.append(f"{f['path']}: SPARK_Mode On but not in any GNATprove source dir (silent exclusion)")
        if f["lang"] == "ada" and f["scope"] == "nakedhyper":
            if f["pragma_assume"]:
                violations.append(f"{f['path']}: pragma Assume x{f['pragma_assume']} (forbidden)")
            if f["pragma_annotate_gnatprove"]:
                violations.append(f"{f['path']}: pragma Annotate (GNATprove) x{f['pragma_annotate_gnatprove']} (forbidden)")
            if f["status"] == "verified" and f["spark_off"]:
                violations.append(f"{f['path']}: local SPARK_Mode Off inside proved unit")
            if f["status"] == "verified" and (f["imports"] or f["addr_overlays"] or f["inline_asm"] or f["unchecked_conv"]):
                violations.append(f"{f['path']}: proved unit contains Import/Address/Asm/Unchecked_Conversion")

    bfiles = budget.get("files", {})
    for f in unverified:
        entry = bfiles.get(f["path"])
        if entry is None:
            violations.append(f"{f['path']}: NEW unverified {f['lang']} file not in reviewed TCB budget")
            continue
        for k in ("justification", "security_review"):
            if not str(entry.get(k, "")).strip() or entry.get(k) == "TODO":
                violations.append(f"{f['path']}: budget entry missing {k}")
        for k in METRICS:
            if f[k] > entry.get(f"max_{k}", 0):
                violations.append(f"{f['path']}: {k}={f[k]} exceeds budget {entry.get(f'max_{k}', 0)}")
    for path in bfiles:
        if not any(f["path"] == path for f in unverified):
            # Stale entry: TCB shrank or file became verified -> require budget tightening
            violations.append(f"{path}: budget entry is stale (file removed or now verified) - tighten budget")

    bt = budget.get("totals", {})
    if totals["nakedhyper_verified_ada_eloc"] < bt.get("min_nakedhyper_verified_ada_eloc", 0):
        violations.append(
            f"Verified Ada ELOC {totals['nakedhyper_verified_ada_eloc']} fell below ratchet floor "
            f"{bt['min_nakedhyper_verified_ada_eloc']}"
        )
    for key in ("nakedhyper_unverified_ada_eloc", "nakedhyper_unverified_asm_eloc",
                "nakedcore_unverified_ada_eloc", "nakedcore_unverified_asm_eloc", "nakedhyper_spark_off_units"):
        lim = bt.get(f"max_{key}")
        if lim is not None and totals[key] > lim:
            violations.append(f"{key}={totals[key]} exceeds budget ceiling {lim}")

    gv, gpr_findings = gpr_checks()
    violations += gv
    violations += secret_checks()
    pv, prove_info = gnatprove_checks()
    violations += pv

    report = {
        "gate": "tcb-minimization",
        "passed": not violations,
        "totals": totals,
        "contract_only_interfaces": contract_only_interfaces(files),
        "gnatprove": prove_info,
        "gpr_runtime_check_audit": gpr_findings,
        "unverified_files": [{k: f[k] for k in ("path", "scope", "lang", "status", *METRICS)} for f in unverified],
        "verified_files": [f["path"] for f in verified],
        "violations": violations,
    }
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    (OUT_DIR / "tcb_report.json").write_text(json.dumps(report, indent=2) + "\n")

    md = ["# tcb-minimization report", "", f"**Result:** {'PASS' if not violations else 'FAIL'}", "",
          "| Metric | Value |", "|---|---|"]
    md += [f"| {k} | {v} |" for k, v in totals.items()]
    if prove_info:
        md += [f"| gnatprove_total_vcs | {prove_info['total_vcs']} |",
               f"| gnatprove_unproved | {prove_info['unproved']} |",
               f"| gnatprove_justified | {prove_info['justified']} |"]
    md += ["", "## Unverified (trusted) files", "", "| File | Scope | Lang | ELOC | Imports | Addr | Asm | UC |", "|---|---|---|---|---|---|---|---|"]
    md += [f"| {f['path']} | {f['scope']} | {f['lang']} | {f['eloc']} | {f['imports']} | {f['addr_overlays']} | {f['inline_asm']} | {f['unchecked_conv']} |" for f in unverified]
    md += ["", "## Contract-only interfaces", ""] + [f"- {c}" for c in report["contract_only_interfaces"]]
    md += ["", "## Violations", ""] + ([f"- {v}" for v in violations] or ["- none"])
    (OUT_DIR / "tcb_report.md").write_text("\n".join(md) + "\n")

    print("[tcb-minimization] " + ", ".join(f"{k}={v}" for k, v in totals.items()))
    if violations:
        print(f"[tcb-minimization FAIL] {len(violations)} violation(s):")
        for v in violations:
            print("   - " + v)
        return 1
    print(f"[tcb-minimization PASS] Trusted boundary within reviewed budget. Reports: {OUT_DIR.relative_to(REPO)}/")
    return 0


if __name__ == "__main__":
    sys.exit(main())
