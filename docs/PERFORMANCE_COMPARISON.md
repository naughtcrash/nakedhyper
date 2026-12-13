# NakedHyper — Performance Comparison (Baseline `f7c7fc5` vs. TCB-Minimized)

> [!IMPORTANT]
> **All guest-side numbers are QEMU 10.2.1 TCG (software emulation), 4 vCPUs, on a Linux x86-64 host.** TCG timing does not represent physical AMD-V or Armv8 hardware: world switches are emulated and serial I/O goes over a host pipe. **No physical-hardware measurements were made** (no hardware available). Host numbers are native host-process micro-benchmarks of the SPARK core logic. Each QEMU figure is a single 40-sample run per configuration, so differences under about 10% are within run-to-run noise.

Reproduce:

```bash
./tools/build_baremetal.sh
python3 tools/benchmark_hypervisor.py results.json
```

The host benchmark (`host_bench.adb`, same source before and after) is kept in the engineering scratch area and is described in §3.

## 1. Executable footprint (production images)

| Metric | x86-64 baseline | x86-64 final | Δ | ARM64 baseline | ARM64 final | Δ |
|---|---:|---:|---:|---:|---:|---:|
| ELF file size | 191,544 | 205,936 | +7.5% | 137,800 | 152,608 | +10.7% |
| `.text` + `.rodata` (`size` text) | 58,822 | 71,110 | +20.9% | 43,304 | 55,600 | +28.4% |
| `.data` | 106,496 | 106,496 | 0 | 73,728 | 73,728 | 0 |
| `.bss` | 1,589,248 | 1,589,248 | 0 | 1,146,880 | 1,146,880 | 0 |
| Static RAM (`PT_LOAD` memsz) | 1,757,184 | 1,769,472 | +0.7% | 1,265,664 | 1,277,952 | +1.0% |

The code growth comes from three sources: enabled runtime checks (`-gnato`, `-gnatp` removed), the verified codecs and policy that replace ad-hoc code, and contract-preserving data construction. Static RAM is essentially unchanged.

## 2. QEMU TCG guest-side performance (40 samples each)

### Throughput

| Metric | x86-64 baseline | x86-64 final | Δ | ARM64 baseline | ARM64 final | Δ |
|---|---:|---:|---:|---:|---:|---:|
| Cell 1 hypercalls/s (guest execution rate) | 27,239.6 | 30,110.7 | +10.5% | 12,213.0 | 12,721.3 | +4.2% |
| Cell 2 hypercalls/s | 14,258.0 | 15,982.4 | +12.1% | 6,179.3 | 6,704.0 | +8.5% |
| NakedBus IPC msgs/s | 1,701.2 | 1,881.9 | +10.6% | 763.9 | 794.2 | +4.0% |
| Boot to READY (ms) | 874.6 | 869.2 | −0.6% | 83.7 | 66.1 | −21.1% |

No throughput regression was measured. The positive deltas are within TCG noise and should **not** be read as a speed-up.

### Latency: p50 / p95 / p99 / p99.9 (ms)

| Operation | Arch | Baseline | Final | Δ p50 |
|---|---|---|---|---:|
| Control-plane PING RTT (proxy for hypercall-path latency; not measured separately) | x86-64 | 0.386 / 0.597 / 0.672 / 0.705 | 0.303 / 0.398 / 0.424 / 0.437 | −21.5% |
| | ARM64 | 0.387 / 0.553 / 0.672 / 0.725 | 0.333 / 0.424 / 0.512 / 0.546 | −14.0% |
| Cell restart (signed `Begin_Restart` + quiesce ack) | x86-64 | 18.77 / 24.29 / 25.65 / 25.97 | 27.13 / 34.95 / 37.66 / 39.09 | **+44.5%** |
| | ARM64 | 14.17 / 16.25 / 17.87 / 18.43 | 22.34 / 28.22 / 30.36 / 31.38 | **+57.7%** |
| Live upgrade (signed reload: scrub + load + hash + commit) | x86-64 | 51.90 / 63.31 / 77.05 / 81.37 | 55.87 / 63.26 / 71.83 / 73.82 | +7.7% |
| | ARM64 | 36.36 / 45.32 / 75.38 / 85.03 | 46.34 / 64.49 / 70.32 / 71.05 | **+27.4%** |
| Full restart + upgrade cycle | x86-64 | 71.02 / 84.35 / 97.79 / 102.95 | 84.28 / 95.46 / 106.01 / 107.50 | +18.7% |
| | ARM64 | 50.63 / 59.95 / 88.89 / 97.42 | 69.44 / 88.79 / 100.07 / 100.50 | +37.1% |

With N = 40, p99 and p99.9 are interpolated from the top two samples and are indicative only.

**Explained regressions.** All of these are security fixes and were kept deliberately:

1. **Restart** now waits for the target core to exit its in-flight guest step (lease quiescence, fix for Defect B-1) before acknowledging. The baseline acknowledged immediately while the guest could still be running.
2. **Live upgrade** now scrubs the full 2 MiB code frame plus the full (or 511-page) data frame, i.e. ≈4 MiB instead of 128 KiB (fix for B-2). It also hashes the loaded RAM before commit (B-3) and cleans the D-cache over the payload before the I-cache invalidate (B-8).

## 3. Host micro-benchmarks (native, same harness and inputs before/after)

| Metric | Baseline p50 | Final p50 | Final p95 / p99 / p99.9 | Δ p50 |
|---|---:|---:|---|---:|
| NakedBus IPC throughput (msgs/s) | 106,116 | 102,700 | — | −3.2% |
| IPC send+recv pair latency (ns) | 9,293 | 9,505 | 10,081 / 16,414 / 26,569 | +2.3% |
| Stage-2 table build (µs) | 54.18 | 54.08 | 54.82 / 64.02 / 136.82 | −0.2% |
| State-level cell restart (µs) | 34.16 | 35.87 | 36.34 / 36.66 / 40.80 | +5.0% |
| Ed25519 control-frame verify (ms) | 17.51 | 17.47 | 18.41 / 19.95 / 28.02 | −0.2% |

The host harness compiles with the same switches before and after (`-O2 -gnato -gnata`), so these numbers isolate the algorithmic changes in `src/core`. The small restart increase comes from the additional anti-rollback, epoch and policy checks.

## 4. Physical hardware validation runbook (not executed)

**Hardware**
- AMD EPYC or Ryzen with SVM and NPT, IOMMU off. NakedHyper does not program AMD-Vi (see H11).
- Armv8-A board booting at EL2 with PSCI: Raspberry Pi 4/5 with an EL2-capable firmware, or an Ampere Altra.

**Steps**
1. Build: `./tools/build_baremetal.sh`. Record `git rev-parse HEAD` and the toolchain versions from `docs/TCB_BASELINE.md` §1.
2. x86-64: write `boot/build/nakedhyper.iso` to USB and boot with **UEFI CSM / legacy** (Multiboot2 GRUB). Connect COM1 at 115200 8N1. ARM64: load `boot/build/aarch64/nakedhyper.img` as the kernel at `0x4020_0000` (U-Boot `booti`). UART is PL011; adjust the base address in `nakedhyper_hw.adb` if it is not `0x0900_0000`. **That change expands the TCB and must be budgeted.**
3. Point `tools/test_baremetal_hypervisor.py` and `tools/benchmark_hypervisor.py` at the serial device instead of QEMU stdio: replace `QemuSession` with a `pyserial` session. The expect-strings are identical.
4. Run the production suite, the concurrent restart stress test (25 cycles) and the diagnostic fault suite. Then run `benchmark_hypervisor.py` with `cycles=1000` so that p99.9 is meaningful.
5. Record: TSC/CNTPCT-based in-hypervisor timings (recommended addition: instrument `Handle_Signed_Hex` with `Read_CNTPCT` / `rdtsc`), BIOS/firmware versions, microcode, and the core frequency governor setting.
6. **Acceptance:** every functional assertion passes; Stage-2 / NPT rogue read faults at the expected GPA; Cell 2 keeps running; no `-SIGNED_ERR RESOURCE_BUSY` under the cooperative test guests.
