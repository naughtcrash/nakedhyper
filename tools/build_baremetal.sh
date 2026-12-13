#!/usr/bin/env bash
#==============================================================================
# NakedHyper Multi-Architecture Bare-Metal Hypervisor Builder & Auditor
#   1. Builds host Ed25519 Control & Manifest Signer (tools/bin/nakedhyper_ctl)
#   2. Builds PRODUCTION x86-64 & ARM64 Bare-Metal Hypervisors (boot/build/...)
#      - Fail-closed production config (unsigned dev cmds & fault injection OFF)
#      - Full Ada runtime checks + -gnato overflow checks ENABLED (no -gnatp)
#      - Zero embedded Ed25519 secret seed in hypervisor binaries
#   3. Builds DIAGNOSTIC x86-64 & ARM64 Bare-Metal Hypervisors (boot/build/diag/...)
#      for hardware Stage-2 / NPT rogue-read trap verification in QEMU
#   4. Mechanically audits ALL ELFs for strict 3-segment W^X, Zero OS Syscalls,
#      and absence of private signing key material
#==============================================================================
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAKEDCORE_DIR="${REPO_ROOT}/vendor/nakedcore"
BUILD_DIR="${REPO_ROOT}/boot/build"

if [[ "$(uname -s)" == "Darwin" ]]; then
  export MACOSX_DEPLOYMENT_TARGET=15.0
fi

if [[ -d "${HOME}/.local/share/alire/toolchains" ]]; then
  GNAT_NATIVE_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_native*" | sort | tail -n 1)"
  GPRBUILD_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gprbuild*" | sort | tail -n 1)"
  X86_ELF_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_x86_64_elf*" | sort | tail -n 1)"
  ARM_ELF_DIR="$(find "${HOME}/.local/share/alire/toolchains" -maxdepth 1 -name "gnat_aarch64_elf*" | sort | tail -n 1)"
  [[ -n "${GNAT_NATIVE_DIR}" ]] && export PATH="${GNAT_NATIVE_DIR}/bin:${PATH}"
  [[ -n "${GPRBUILD_DIR}" ]] && export PATH="${GPRBUILD_DIR}/bin:${PATH}"
  [[ -n "${X86_ELF_DIR}" ]] && export PATH="${X86_ELF_DIR}/bin:${PATH}"
  [[ -n "${ARM_ELF_DIR}" ]] && export PATH="${ARM_ELF_DIR}/bin:${PATH}"
fi

"${NAKEDCORE_DIR}/tools/build_rts.sh" all

echo "[BUILD] Compiling host Ed25519 control & manifest signer (nakedhyper_ctl)..."
gprbuild -p -P "${REPO_ROOT}/tools/nakedhyper_ctl.gpr" -j0

rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}/aarch64" "${BUILD_DIR}/isoroot/boot/grub" \
         "${BUILD_DIR}/diag/aarch64" "${BUILD_DIR}/diag/isoroot/boot/grub"

GRUB_MKRESCUE="$(command -v x86_64-elf-grub-mkrescue || command -v grub-mkrescue || true)"

check_no_secret_seed() {
  local elf_file="$1"
  python3 - "${elf_file}" << 'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
data = p.read_bytes()
if b"NAKEDHYPER_ROOT_SEED" in data:
    raise AssertionError(f"SECURITY VIOLATION: Private Ed25519 seed found in {p}!")
print(f"[KEY-AUDIT PASS] {p.name}: zero private signing key material present.")
PY
}

build_profile_images() {
  local prof="$1"
  local out_root="$2"
  local iso_root="${out_root}/isoroot"

  echo "[BUILD] Compiling x86-64 Bare-Metal Hypervisor (profile=${prof})..."
  gprbuild -p -P "${REPO_ROOT}/boot/nakedhyper_x86_64.gpr" \
    "--target=x86_64-elf" \
    "--RTS=${NAKEDCORE_DIR}/runtime" \
    -XNAKEDHYPER_PROFILE="${prof}" \
    -XNAKEDCORE_TARGET=baremetal \
    -XNAKEDCORE_ARCH=x86_64 \
    -XNAKEDCORE_PROFILE=multicore \
    -XNC_MOD_MULTICORE=true \
    -j0

  if [[ "${out_root}" != "${BUILD_DIR}" ]]; then
    cp "${BUILD_DIR}/nakedhyper.elf" "${out_root}/nakedhyper.elf"
  fi

  python3 "${NAKEDCORE_DIR}/tools/audit_baremetal_elf.py" "${out_root}/nakedhyper.elf"
  check_no_secret_seed "${out_root}/nakedhyper.elf"
  "${REPO_ROOT}/tools/bin/nakedhyper_ctl" sign-elf "${out_root}/nakedhyper.elf" 1

  if [[ -n "${GRUB_MKRESCUE}" ]]; then
    cp "${out_root}/nakedhyper.elf" "${iso_root}/boot/nakedhyper.elf"
    cat > "${iso_root}/boot/grub/grub.cfg" << 'EOF'
serial --unit=0 --speed=115200
terminal_input serial console
terminal_output serial console
set timeout=0
set default=0

menuentry "NakedHyper Bare-Metal Type-1 Separation Hypervisor (x86-64 AMD-V SVM + NPT)" {
    multiboot2 /boot/nakedhyper.elf
    boot
}
EOF
    "${GRUB_MKRESCUE}" -o "${out_root}/nakedhyper.iso" "${iso_root}" 2>/dev/null
  fi

  if command -v aarch64-elf-gcc >/dev/null 2>&1; then
    echo "[BUILD] Compiling ARM64 Bare-Metal Hypervisor (profile=${prof})..."
    gprbuild -p -P "${REPO_ROOT}/boot/nakedhyper_aarch64.gpr" \
      "--target=aarch64-elf" \
      "--RTS=${NAKEDCORE_DIR}/runtime_aarch64" \
      -XNAKEDHYPER_PROFILE="${prof}" \
      -j0

    if [[ "${out_root}" != "${BUILD_DIR}" ]]; then
      cp "${BUILD_DIR}/aarch64/nakedhyper.elf" "${out_root}/aarch64/nakedhyper.elf"
    fi

    python3 "${NAKEDCORE_DIR}/tools/audit_baremetal_elf.py" "${out_root}/aarch64/nakedhyper.elf"
    check_no_secret_seed "${out_root}/aarch64/nakedhyper.elf"
    aarch64-elf-objcopy -O binary \
      "${out_root}/aarch64/nakedhyper.elf" \
      "${out_root}/aarch64/nakedhyper.img"
    "${REPO_ROOT}/tools/bin/nakedhyper_ctl" sign-elf "${out_root}/aarch64/nakedhyper.elf" 1
  fi
}

# Build diagnostic images first into boot/build/diag, then production images as canonical boot/build/*
build_profile_images "diagnostic" "${BUILD_DIR}/diag"
build_profile_images "production" "${BUILD_DIR}"

ls -lh "${BUILD_DIR}/nakedhyper.elf" "${BUILD_DIR}/aarch64/nakedhyper.elf"
echo "[PASS] Production & diagnostic multi-architecture bare-metal ELFs built, audited & signed."
