#!/usr/bin/env bash
# Negative self-test for the tcb-minimization gate: every injected TCB expansion
# MUST be rejected. The working tree is restored after each probe.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"
GATE="python3 tools/tcb_minimization_gate.py"
PROBE=src/hypervisor/zz_tcb_probe.adb
HW=src/arch/x86_64/nakedhyper_hw.adb
GPR=boot/nakedhyper_x86_64.gpr
fail=0
cp "${HW}" /tmp/nh_hw.bak; cp "${GPR}" /tmp/nh_gpr.bak
cleanup() { rm -f "${PROBE}" src/arch/x86_64/zz_probe.S; cp /tmp/nh_hw.bak "${HW}"; cp /tmp/nh_gpr.bak "${GPR}"; }
trap cleanup EXIT

expect_reject() {
  local name="$1"
  if ${GATE} > /dev/null 2>&1; then echo "[FAIL] gate ACCEPTED: ${name}"; fail=1; else echo "[PASS] gate rejected: ${name}"; fi
  cleanup
}

${GATE} > /dev/null || { echo "[FAIL] gate does not pass on clean tree"; exit 1; }

printf 'pragma SPARK_Mode (Off);\nprocedure ZZ is begin null; end ZZ;\n' > "${PROBE}"; expect_reject "new SPARK_Mode Off unit"
printf 'procedure ZZ is begin null; end ZZ;\n' > "${PROBE}"; expect_reject "unit without explicit SPARK_Mode"
printf 'pragma SPARK_Mode (On);\nprocedure ZZ is begin pragma Assume (True); end ZZ;\n' > "${PROBE}"; expect_reject "pragma Assume"
printf 'pragma SPARK_Mode (On);\nprocedure ZZ is begin null; pragma Annotate (GNATprove, False_Positive, "x", "y"); end ZZ;\n' > "${PROBE}"; expect_reject "pragma Annotate (GNATprove)"
printf 'pragma SPARK_Mode (On);\nprocedure ZZ is S : constant String := "NAKEDHYPER_ROOT_SEED"; begin null; end ZZ;\n' > "${PROBE}"; expect_reject "embedded private seed"
printf '.text\nnop\n' > src/arch/x86_64/zz_probe.S; expect_reject "new assembly file"
echo 'procedure Q with Import, Convention => C;' >> "${HW}"; expect_reject "new imported routine"
echo 'function UC is new Ada.Unchecked_Conversion (Integer, Integer);' >> "${HW}"; expect_reject "new Unchecked_Conversion"
python3 -c 'from pathlib import Path; p = Path("'"${GPR}"'"); p.write_text(p.read_text().replace("(\"-gnat2022\"", "(\"-gnatp\", \"-gnat2022\""))'; expect_reject "global -gnatp"

if [[ ${fail} -eq 0 ]]; then
  ${GATE} > /dev/null || { echo "[FAIL] final clean gate check failed"; exit 1; }
  echo "[tcb-minimization self-test PASS] all injected TCB expansions rejected"
fi
exit ${fail}
