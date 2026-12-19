#!/usr/bin/env bash
#==============================================================================
# NakedHyper Mandatory 9-Gate Formal, TCB & Bare-Metal Verification Suite
#   1. NakedCore Freestanding SMP Runtimes (x86_64-elf & aarch64-elf)
#   2. SPARK proof of 16 units in production + diagnostic profiles (0 unproved,
#      0 justified) + specification mutation / non-vacuity tests
#   3. TLA+ model checking via TLC (5 specs, safety + liveness)
#   4. Host unit, property, fuzz, lease-race, fractional-scheduler & fault-injection suite
#   5. Multi-arch bare-metal build + W^X ELF audit + key audit + signing
#   6. Machine-code ISA proofs over the compiled assembly objects (Z3 / cvc5)
#   7. tcb-minimization trusted-boundary ratchet + gate self-test
#   8. Unmocked 4-core QEMU ARM64 (EL2 + VTTBR_EL2) production/diagnostic/stress
#   9. Unmocked 4-core QEMU x86-64 (AMD-V SVM + NPT) production/diagnostic/stress
#==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" == "Darwin" ]]; then
  export MACOSX_DEPLOYMENT_TARGET=15.0
fi

if [[ -d "${HOME}/.alire/bin" ]]; then
  export PATH="${HOME}/.alire/bin:${PATH}"
fi
if [[ -d "${HOME}/.local/share/alire/toolchains" ]]; then
  GNAT_NATIVE_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_native*" | sort | tail -n 1)"
  GPRBUILD_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gprbuild*" | sort | tail -n 1)"
  [[ -n "${GNAT_NATIVE_DIR}" ]] && export PATH="${GNAT_NATIVE_DIR}/bin:${PATH}"
  [[ -n "${GPRBUILD_DIR}" ]] && export PATH="${GPRBUILD_DIR}/bin:${PATH}"
fi
if [[ -d "${HOME}/.local/share/alire/releases" ]]; then
  GNATPROVE_DIR="$(find "${HOME}/.local/share/alire/releases" -maxdepth 1 -name "gnatprove*" | sort | tail -n 1)"
  [[ -n "${GNATPROVE_DIR}" ]] && export PATH="${GNATPROVE_DIR}/bin:${PATH}"
fi
TLA_JAR="${TLA_JAR:-${HOME}/tla-cache/tla2tools.jar}"
if [[ ! -f "${TLA_JAR}" && -f "${HOME}/.vertx-formal-tools/tlaplus/tla2tools.jar" ]]; then
  TLA_JAR="${HOME}/.vertx-formal-tools/tlaplus/tla2tools.jar"
fi
if [[ -z "${JAVA_BIN:-}" ]]; then
  if command -v java >/dev/null 2>&1; then
    JAVA_BIN="java"
  elif [[ -x "${HOME}/.sdkman/candidates/java/current/bin/java" ]]; then
    JAVA_BIN="${HOME}/.sdkman/candidates/java/current/bin/java"
  else
    JAVA_BIN="java"
  fi
fi
gate() { echo "======================================================================"; echo " [GATE $1/9] $2"; echo "======================================================================"; }

gate 1 "NakedCore Freestanding SMP Runtimes (x86_64 & aarch64)"
"${REPO_ROOT}/vendor/nakedcore/tools/build_rts.sh" all

gate 2 "SPARK proof (both profiles, 0 unproved, 0 justified) + mutation tests"
gprbuild -p -P "${REPO_ROOT}/verification/spark/sparknacl_build.gpr" -j0
for prof in diagnostic production; do
  gnatprove -P "${REPO_ROOT}/verification/spark/nakedhyper_spark.gpr" -XNAKEDHYPER_PROFILE=${prof} -j0 --report=fail
  head -n 20 "${REPO_ROOT}/verification/spark/obj/gnatprove/gnatprove.out"
  awk '/^Total/ { if ($(NF-1) != "." || $NF != ".") { print "ERROR: Unproved or justified VCs!"; exit 1 } }' \
    "${REPO_ROOT}/verification/spark/obj/gnatprove/gnatprove.out"
done
python3 "${REPO_ROOT}/verification/spark/test_proof_mutations.py"

gate 3 "TLA+ model checking (5 specifications, TLC)"
if [[ ! -f "${TLA_JAR}" ]]; then echo "ERROR: TLA_JAR not found at ${TLA_JAR}"; exit 1; fi
(
  cd "${REPO_ROOT}/verification/tla"
  for spec in SpatialIsolation CellLifecycleAndRestart NakedBusIPC MultiCoreRestartAndExecution TemporalPartitioningAndPreemption; do
    "${JAVA_BIN}" -XX:+UseParallelGC -cp "${TLA_JAR}" tlc2.TLC -workers auto -cleanup -config "${spec}.cfg" "${spec}.tla"
  done
  rm -rf states
)

gate 4 "Host unit, property, fuzz, lease-race, fractional-scheduler & fault-injection suite"
gprbuild -p -P "${REPO_ROOT}/tests/nakedhyper_host_tests.gpr" -j0
"${REPO_ROOT}/tests/bin/test_nakedhyper_suite"
"${REPO_ROOT}/tests/bin/test_fractional_sched"

gate 5 "Signed bare-metal x86-64 & ARM64 W^X ELFs + key audit"
"${REPO_ROOT}/tools/build_baremetal.sh"

gate 6 "Machine-code ISA proofs over compiled assembly (Z3 / cvc5)"
python3 "${REPO_ROOT}/verification/asm/verify_assembly_isa.py"

gate 7 "tcb-minimization trusted-boundary ratchet"
python3 "${REPO_ROOT}/tools/tcb_minimization_gate.py"
"${REPO_ROOT}/tools/test_tcb_gate.sh"

gate 8 "4-core QEMU ARM64 (EL2 + VTTBR_EL2): production, stress, diagnostic"
python3 "${REPO_ROOT}/tools/test_baremetal_hypervisor.py" aarch64

gate 9 "4-core QEMU x86-64 (AMD-V SVM + NPT): production, stress, diagnostic"
python3 "${REPO_ROOT}/tools/test_baremetal_hypervisor.py" x86_64

echo "======================================================================"
echo " ALL 9 MANDATORY NAKEDHYPER CI GATES PASSED"
echo "======================================================================"
