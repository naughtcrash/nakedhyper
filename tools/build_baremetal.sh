#!/usr/bin/env bash
#==============================================================================
# NakedHyper Multi-Architecture Bare-Metal Hypervisor Builder & Auditor
#   1. Builds host Ed25519 Control & Manifest Signer (tools/bin/nakedhyper_ctl)
#   2. Builds x86-64 AMD-V SVM + NPT Bare-Metal Hypervisor (boot/build/nakedhyper.elf + ISO)
#   3. Builds ARM64 ARMv8-A EL2 + VTTBR_EL2 Bare-Metal Hypervisor (boot/build/aarch64/nakedhyper.elf)
#   4. Mechanically audits BOTH ELFs for strict 3-segment W^X & Zero OS Syscalls
#   5. Generates Multiboot2 ISO + raw ARM64 boot image + Ed25519-signed manifests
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
mkdir -p "${BUILD_DIR}/aarch64" "${BUILD_DIR}/isoroot/boot/grub"

echo "[BUILD] Compiling x86-64 Bare-Metal Type-1 Hypervisor (AMD-V SVM + NPT)..."
gprbuild -p -P "${REPO_ROOT}/boot/nakedhyper_x86_64.gpr" \
  "--target=x86_64-elf" \
  "--RTS=${NAKEDCORE_DIR}/runtime" \
  -XNAKEDCORE_TARGET=baremetal \
  -XNAKEDCORE_ARCH=x86_64 \
  -XNAKEDCORE_PROFILE=multicore \
  -XNC_MOD_MULTICORE=true \
  -j0

python3 "${NAKEDCORE_DIR}/tools/audit_baremetal_elf.py" "${BUILD_DIR}/nakedhyper.elf"
"${REPO_ROOT}/tools/bin/nakedhyper_ctl" sign-elf "${BUILD_DIR}/nakedhyper.elf" 1

GRUB_MKRESCUE="$(command -v x86_64-elf-grub-mkrescue || command -v grub-mkrescue || true)"
if [[ -n "${GRUB_MKRESCUE}" ]]; then
  cp "${BUILD_DIR}/nakedhyper.elf" "${BUILD_DIR}/isoroot/boot/nakedhyper.elf"
  cat > "${BUILD_DIR}/isoroot/boot/grub/grub.cfg" << 'EOF'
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
  "${GRUB_MKRESCUE}" -o "${BUILD_DIR}/nakedhyper.iso" "${BUILD_DIR}/isoroot" 2>/dev/null
fi

if command -v aarch64-elf-gcc >/dev/null 2>&1; then
  echo "[BUILD] Compiling ARM64 Bare-Metal Type-1 Hypervisor (ARMv8-A EL2 + VTTBR_EL2)..."
  gprbuild -p -P "${REPO_ROOT}/boot/nakedhyper_aarch64.gpr" \
    "--target=aarch64-elf" \
    "--RTS=${NAKEDCORE_DIR}/runtime_aarch64" \
    -j0

  python3 "${NAKEDCORE_DIR}/tools/audit_baremetal_elf.py" "${BUILD_DIR}/aarch64/nakedhyper.elf"
  aarch64-elf-objcopy -O binary \
    "${BUILD_DIR}/aarch64/nakedhyper.elf" \
    "${BUILD_DIR}/aarch64/nakedhyper.img"
  "${REPO_ROOT}/tools/bin/nakedhyper_ctl" sign-elf "${BUILD_DIR}/aarch64/nakedhyper.elf" 1
fi

ls -lh "${BUILD_DIR}/nakedhyper.elf" "${BUILD_DIR}/aarch64/nakedhyper.elf"
echo "[PASS] Multi-architecture NakedHyper bare-metal ELFs built, audited & signed."
