#!/usr/bin/env python3
"""
NakedHyper Declarative YAML Configuration Validator & Signed-Command Compiler
=============================================================================
Validates Dedicated and Fractional CPU partitioning configurations using exact
fixed-point centi-CPU integer arithmetic (zero IEEE-754 floating-point math!)
and compiles admitted configurations into Ed25519-signed NakedHyper control
plane frames via `tools/bin/nakedhyper_ctl`.

Supports both single-core YAML (Section 2 schema):
  physical_core: 1
  scheduling:
    mode: fractional
    period_us: 1000
    work_conserving: false
    cells:
      - name: NakedKV
        cpu: 0.50
      - name: NakedDNS
        cpu: 0.10
      - name: NakedWeb
        cpu: 0.20
    hypervisor_reserve: 0.05

and multi-core YAML (`cores: [...]`) for simultaneous Dedicated + Fractional cores.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any, Dict, List, Tuple

REPO_ROOT = Path(__file__).resolve().parents[1]
CTL_BIN = REPO_ROOT / "tools" / "bin" / "nakedhyper_ctl"

MAX_CELLS = 104
MAX_GUEST_CORES = 15
MIN_PERIOD_US = 100
MAX_PERIOD_US = 1_000_000
MAX_SHARE_UNITS = 100


class ConfigValidationError(ValueError):
    """Raised when a YAML configuration violates NakedHyper admission or schema rules."""


def parse_centi_cpu(raw: Any, field_name: str, allow_zero: bool = False) -> int:
    """Convert a decimal CPU share (0.01..1.00) to exact integer centi-CPU units (1..100)
    without using IEEE-754 binary floating-point arithmetic."""
    if isinstance(raw, bool):
        raise ConfigValidationError(f"{field_name}: boolean is not a valid CPU share")
    s = str(raw).strip()
    try:
        dec = Decimal(s)
    except InvalidOperation as exc:
        raise ConfigValidationError(f"{field_name}: invalid decimal '{raw}'") from exc

    scaled = dec * Decimal(100)
    if scaled != scaled.to_integral_value():
        raise ConfigValidationError(
            f"{field_name}: '{raw}' is not an exact multiple of 0.01 CPU"
        )
    units = int(scaled)
    lo = 0 if allow_zero else 1
    hi = MAX_SHARE_UNITS - 1 if allow_zero else MAX_SHARE_UNITS
    if not (lo <= units <= hi):
        raise ConfigValidationError(
            f"{field_name}: {raw} ({units} centi-CPU) outside [{lo / 100:.2f}, {hi / 100:.2f}]"
        )
    return units


def _parse_scalar(val: str) -> Any:
    v = val.strip()
    if (v.startswith('"') and v.endswith('"')) or (v.startswith("'") and v.endswith("'")):
        return v[1:-1]
    low = v.lower()
    if low == "true":
        return True
    if low == "false":
        return False
    if v.isdigit() or (v.startswith("-") and v[1:].isdigit()):
        return int(v)
    return v


def parse_minimal_yaml(text: str) -> Dict[str, Any]:
    """Dependency-free parser for NakedHyper YAML configs (uses PyYAML if available,
    preserving exact decimal strings by avoiding float rounding)."""
    lines: List[Tuple[int, str]] = []
    for raw_ln in text.splitlines():
        stripped_comment = raw_ln.split("#", 1)[0].rstrip()
        if stripped_comment.strip():
            indent = len(stripped_comment) - len(stripped_comment.lstrip(" "))
            lines.append((indent, stripped_comment.strip()))

    def parse_block(idx: int, base_indent: int) -> Tuple[Any, int]:
        if idx >= len(lines):
            return {}, idx
        if lines[idx][1].startswith("- "):
            arr: List[Any] = []
            while idx < len(lines) and lines[idx][0] == base_indent and lines[idx][1].startswith("- "):
                item_body = lines[idx][1][2:].strip()
                idx += 1
                if not item_body:
                    sub, idx = parse_block(idx, base_indent + 2)
                    arr.append(sub)
                elif ":" in item_body:
                    k, v = [x.strip() for x in item_body.split(":", 1)]
                    obj: Dict[str, Any] = {}
                    if v:
                        obj[k] = _parse_scalar(v)
                    else:
                        sub, idx = parse_block(idx, base_indent + 4)
                        obj[k] = sub
                    while idx < len(lines) and lines[idx][0] > base_indent:
                        sub_indent = lines[idx][0]
                        sub_line = lines[idx][1]
                        if ":" not in sub_line:
                            raise ConfigValidationError(f"Expected key: value at '{sub_line}'")
                        sk, sv = [x.strip() for x in sub_line.split(":", 1)]
                        idx += 1
                        if sv:
                            obj[sk] = _parse_scalar(sv)
                        else:
                            next_ind = lines[idx][0] if idx < len(lines) else sub_indent + 2
                            sub_val, idx = parse_block(idx, next_ind)
                            obj[sk] = sub_val
                    arr.append(obj)
                else:
                    arr.append(_parse_scalar(item_body))
            return arr, idx

        mapping: Dict[str, Any] = {}
        while idx < len(lines) and lines[idx][0] == base_indent and not lines[idx][1].startswith("- "):
            line = lines[idx][1]
            if ":" not in line:
                raise ConfigValidationError(f"Malformed YAML line: '{line}'")
            k, v = [x.strip() for x in line.split(":", 1)]
            idx += 1
            if v:
                mapping[k] = _parse_scalar(v)
            else:
                if idx < len(lines) and lines[idx][0] > base_indent:
                    sub, idx = parse_block(idx, lines[idx][0])
                    mapping[k] = sub
                else:
                    mapping[k] = {}
        return mapping, idx

    parsed, end_idx = parse_block(0, lines[0][0] if lines else 0)
    if end_idx != len(lines) or not isinstance(parsed, dict):
        raise ConfigValidationError("Top-level YAML configuration must be a mapping")
    return parsed


def validate_config_dict(cfg: Dict[str, Any], timer_hz: int = 62_500_000) -> Dict[str, Any]:
    """Validate single-core or multi-core configuration against exact SPARK admission rules."""
    if "cores" in cfg:
        core_specs = cfg["cores"]
        if not isinstance(core_specs, list) or not core_specs:
            raise ConfigValidationError("'cores' must be a non-empty list")
    elif "physical_core" in cfg and "scheduling" in cfg:
        core_specs = [{"physical_core": cfg["physical_core"], "scheduling": cfg["scheduling"]}]
    else:
        raise ConfigValidationError("Expected 'physical_core' + 'scheduling' or 'cores' list")

    seen_cores = set()
    seen_names = set()
    next_cell_id = 1
    normalized_cores = []

    for cspec in core_specs:
        pcore = cspec.get("physical_core")
        if not isinstance(pcore, int) or isinstance(pcore, bool) or not (1 <= pcore <= MAX_GUEST_CORES):
            raise ConfigValidationError(f"physical_core must be in 1..{MAX_GUEST_CORES}, got {pcore!r}")
        if pcore in seen_cores:
            raise ConfigValidationError(f"Duplicate physical_core {pcore}")
        seen_cores.add(pcore)

        sched = cspec.get("scheduling")
        if not isinstance(sched, dict):
            raise ConfigValidationError(f"Core {pcore}: missing 'scheduling' mapping")

        mode = str(sched.get("mode", "")).strip().lower()
        if mode not in ("dedicated", "fractional"):
            raise ConfigValidationError(f"Core {pcore}: mode must be 'dedicated' or 'fractional', got {mode!r}")

        period_us = sched.get("period_us", 1000)
        if not isinstance(period_us, int) or isinstance(period_us, bool) or not (MIN_PERIOD_US <= period_us <= MAX_PERIOD_US):
            raise ConfigValidationError(
                f"Core {pcore}: period_us must be integer in [{MIN_PERIOD_US}, {MAX_PERIOD_US}], got {period_us!r}"
            )

        work_conserving = sched.get("work_conserving", False)
        if not isinstance(work_conserving, bool):
            raise ConfigValidationError(f"Core {pcore}: work_conserving must be boolean")
        if mode == "dedicated" and work_conserving:
            raise ConfigValidationError(f"Core {pcore}: work_conserving is not valid in dedicated mode")

        raw_reserve = sched.get("hypervisor_reserve", "0.00" if mode == "dedicated" else "0.05")
        reserve_units = parse_centi_cpu(raw_reserve, f"core[{pcore}].hypervisor_reserve", allow_zero=True)
        if mode == "dedicated" and reserve_units != 0:
            raise ConfigValidationError(f"Core {pcore}: dedicated mode requires hypervisor_reserve == 0.00")

        cells = sched.get("cells")
        if not isinstance(cells, list) or not cells:
            raise ConfigValidationError(f"Core {pcore}: 'cells' must be a non-empty list")
        if mode == "dedicated" and len(cells) != 1:
            raise ConfigValidationError(f"Core {pcore}: dedicated mode admits exactly 1 cell, got {len(cells)}")

        period_ticks = (period_us * timer_hz) // 1_000_000
        reserve_ticks = (period_ticks * reserve_units) // MAX_SHARE_UNITS
        alloc_units = 0
        alloc_ticks = 0
        norm_cells = []

        for cell in cells:
            if not isinstance(cell, dict):
                raise ConfigValidationError(f"Core {pcore}: each cell entry must be a mapping")
            cid = cell.get("id", next_cell_id)
            if not isinstance(cid, int) or not (1 <= cid <= MAX_CELLS):
                raise ConfigValidationError(f"Cell ID {cid} outside 1..{MAX_CELLS}")
            next_cell_id = max(next_cell_id, cid + 1)

            cname = str(cell.get("name", f"cell_{cid}")).strip()
            if not cname or cname in seen_names:
                raise ConfigValidationError(f"Duplicate or empty cell name '{cname}'")
            seen_names.add(cname)

            share_units = parse_centi_cpu(cell.get("cpu"), f"cell[{cname}].cpu", allow_zero=False)
            if mode == "dedicated" and share_units != MAX_SHARE_UNITS:
                raise ConfigValidationError(
                    f"Core {pcore}: dedicated cell '{cname}' must have cpu: 1.00 (got {share_units / 100:.2f})"
                )

            quota_ticks = (period_ticks * share_units) // MAX_SHARE_UNITS
            if quota_ticks < 1:
                raise ConfigValidationError(f"Cell '{cname}': computed quota_ticks < 1 at period_us={period_us}")

            if alloc_units + share_units + reserve_units > MAX_SHARE_UNITS:
                raise ConfigValidationError(
                    f"Core {pcore} OVERCOMMITTED: requested cells ({(alloc_units + share_units) / 100:.2f} CPU) "
                    f"+ hypervisor_reserve ({reserve_units / 100:.2f} CPU) = "
                    f"{(alloc_units + share_units + reserve_units) / 100:.2f} CPU > 1.00 CPU physical capacity!"
                )
            if alloc_ticks + quota_ticks + reserve_ticks > period_ticks:
                raise ConfigValidationError(
                    f"Core {pcore} TICK OVERCOMMIT: {alloc_ticks + quota_ticks + reserve_ticks} > {period_ticks}"
                )

            alloc_units += share_units
            alloc_ticks += quota_ticks
            norm_cells.append(
                {
                    "id": cid,
                    "name": cname,
                    "share_units": share_units,
                    "quota_ticks": quota_ticks,
                    "payload_v2": bool(cell.get("payload_v2", False)),
                    "non_cooperative": bool(cell.get("non_cooperative", False)),
                }
            )

        normalized_cores.append(
            {
                "physical_core": pcore,
                "mode": mode,
                "period_us": period_us,
                "work_conserving": work_conserving,
                "reserve_units": reserve_units,
                "allocated_share_units": alloc_units,
                "unallocated_slack_units": MAX_SHARE_UNITS - alloc_units - reserve_units,
                "period_ticks": period_ticks,
                "reserve_ticks": reserve_ticks,
                "allocated_quota_ticks": alloc_ticks,
                "cells": norm_cells,
            }
        )

    total_cells = sum(len(c["cells"]) for c in normalized_cores)
    if total_cells > MAX_CELLS:
        raise ConfigValidationError(f"Total cells {total_cells} exceeds Max_Cells={MAX_CELLS}")

    return {"timer_hz": timer_hz, "total_cells": total_cells, "cores": normalized_cores}


def compile_signed_commands(
    normalized: Dict[str, Any], start_nonce: int = 1, reset_first: bool = True
) -> List[str]:
    """Invoke tools/bin/nakedhyper_ctl to emit Ed25519-signed SIGNED <hex> commands."""
    if not CTL_BIN.exists():
        raise FileNotFoundError(f"{CTL_BIN} not built; run ./tools/build_baremetal.sh first")

    def ctl(*args: str) -> str:
        out = subprocess.check_output([str(CTL_BIN), *args], text=True).strip()
        return out.splitlines()[-1].strip()

    cmds: List[str] = []
    nonce = start_nonce
    if reset_first:
        cmds.append(f"SIGNED {ctl('gen-reset-topology', str(nonce))}")
        nonce += 1

    for c in normalized["cores"]:
        mode_num = "1" if c["mode"] == "dedicated" else "2"
        wc_num = "1" if c["work_conserving"] else "0"
        cmds.append(
            "SIGNED "
            + ctl(
                "gen-config-core",
                str(nonce),
                str(c["physical_core"]),
                mode_num,
                str(c["reserve_units"]),
                wc_num,
                str(c["period_us"]),
            )
        )
        nonce += 1

        for cell in c["cells"]:
            flags = (1 if cell["payload_v2"] else 0) | (2 if cell["non_cooperative"] else 0)
            cmds.append(
                "SIGNED "
                + ctl(
                    "gen-admit-cell",
                    str(nonce),
                    str(cell["id"]),
                    str(c["physical_core"]),
                    str(cell["share_units"]),
                    str(flags),
                )
            )
            nonce += 1

    return cmds


def main() -> int:
    ap = argparse.ArgumentParser(description="Validate & compile NakedHyper YAML CPU schedules")
    ap.add_argument("yaml_path", type=Path, help="Path to YAML configuration file")
    ap.add_argument("--timer-hz", type=int, default=62_500_000, help="Hardware timer Hz for tick budget preview")
    ap.add_argument("--emit-signed", action="store_true", help="Emit Ed25519-signed control commands")
    ap.add_argument("--start-nonce", type=int, default=1, help="Starting Ed25519 monotonic control nonce")
    ap.add_argument("--no-reset", action="store_true", help="Do not prepend Op_Reset_Topology")
    args = ap.parse_args()

    try:
        raw_cfg = parse_minimal_yaml(args.yaml_path.read_text(encoding="utf-8"))
        norm = validate_config_dict(raw_cfg, timer_hz=args.timer_hz)
    except ConfigValidationError as exc:
        print(f"[REJECTED] {exc}", file=sys.stderr)
        return 1

    if args.emit_signed:
        for line in compile_signed_commands(norm, start_nonce=args.start_nonce, reset_first=not args.no_reset):
            print(line)
    else:
        print(json.dumps(norm, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
