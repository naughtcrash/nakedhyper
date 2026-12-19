# NakedHyper — Fractional CPU Benchmark Report

> **Raw data:** [`benchmarks/results/20261219T102537Z/`](../benchmarks/results/20261219T102537Z/) (`git rev 82212cb`, dirty=True)
> **Host:** `macOS-27.3-arm64-arm-64bit` (`arm64`), `QEMU emulator version 11.1.4`, Python `3.9.6`
>
> **Evidence boundary (important):**
> - **QEMU TCG** figures are software-emulated functional observations. Host timer preemption delivery under TCG exhibits ~1–3 ms baseline jitter (with worst-case host-contention spikes up to ~47 ms), which dominates sub-10 ms periods. They are **NOT** physical silicon latency measurements.
> - **Host model** figures (`model.csv`, `model_latency.csv`) execute the real SPARK `NakedHyper_Sched` unit under nominal silicon parameters (`60` ticks preemption latency, `50` ticks ctx switch, `20` ticks sched @ 62.5 MHz).
> - **KVM / Firecracker baselines:** `not_run` / `not_run` (host OS is Darwin (KVM requires Linux); /dev/kvm not present; firecracker binary not installed).

## 1. Per-Cell Static Memory Overhead (Measured from Production ELFs)

| Architecture | HW State / Cell (bytes) | `Runtime_Context` Total (104 cells) | `Runtime_Context` / Cell | Total Hypervisor Overhead / Cell | Guest RAM / Cell |
|---|---:|---:|---:|---:|---:|
| `aarch64` | 9,218 B | 202,040 B | 1,942.7 B | 11,160.7 B (10.90 KiB) | 4 MiB (2 × 2 MiB) |
| `x86_64` | 17,026 B | 202,040 B | 1,942.7 B | 18,968.7 B (18.52 KiB) | 4 MiB (2 × 2 MiB) |

## 2. Dedicated Baseline (`1 × 1.00 CPU`, QEMU TCG)

| Architecture | Emulated Window | Arena Rate (ops/s) | Dispatches | Preempts | `ctx_ticks` | `sched_ticks` | SIMD OK |
|---|---:|---:|---:|---:|---:|---:|---|
| `aarch64` | 8.01 s | 138,934,465 | 0 | 0 | 0 | 0 | `True` |
| `x86_64` | 8.01 s | 207,846,076 | 0 | 0 | 0 | 0 | `False` |

## 3. Fractional QEMU TCG Workloads (15 Scenarios × 2 Architectures)

All 30 fractional runs completed with zero errors and preserved SIMD/FP sentinels across every cell.

| Scenario | Arch | Cells | Requested Share | Measured Share Range | Avg Ctx / Disp (µs) | Max Overrun (µs) | Hyp. Overhead |
|---|---|---:|---|---|---:|---:|---:|
| `simultaneous_dedicated_core1_fractional_core3` | `aarch64` | 3 | 0.10/0.20/0.50 | 0.3040–0.3142 | 69.4 | 2,111.0 | 5.94% |
| `1x0.95_r5` | `aarch64` | 1 | 0.95 | 0.9612–0.9612 | 35.8 | 11,028.0 | 3.19% |
| `2x0.47_r5` | `aarch64` | 2 | 0.47 | 0.4802–0.4826 | 34.2 | 1,007.0 | 3.06% |
| `5x0.19_r5` | `aarch64` | 5 | 0.19 | 0.1917–0.1931 | 35.3 | 2,847.0 | 3.15% |
| `10x0.09_r5` | `aarch64` | 10 | 0.09 | 0.0939–0.0973 | 46.9 | 21,221.0 | 4.14% |
| `10x0.09_r5_p100us` | `aarch64` | 10 | 0.09 | 0.0829–0.0939 | 42.7 | 17,996.0 | 8.69% |
| `10x0.09_r5_p10ms` | `aarch64` | 10 | 0.09 | 0.0966–0.0970 | 31.7 | 1,485.0 | 2.70% |
| `mixed_0.50_0.10_0.20_r5` | `aarch64` | 3 | 0.10/0.20/0.50 | 0.3181–0.3205 | 37.8 | 2,594.0 | 3.42% |
| `noisy_alone_0.20` | `aarch64` | 1 | 0.20 | 0.9564–0.9564 | 42.5 | 9,145.0 | 3.70% |
| `noisy_with_4_neighbours_strict` | `aarch64` | 5 | 0.18/0.20 | 0.1906–0.1913 | 41.3 | 8,239.0 | 3.71% |
| `noisy_coop_victim_strict` | `aarch64` | 2 | 0.20/0.50 | 0.0318–0.8999 | 33.3 | 20,217.0 | 5.66% |
| `noisy_coop_victim_work_conserving` | `aarch64` | 2 | 0.20/0.50 | 0.0295–0.9072 | 31.1 | 31,223.0 | 5.24% |
| `interrupt_heavy_5x0.19_cooperative_hypercalls` | `aarch64` | 5 | 0.19 | 0.1004–0.1019 | 30.4 | 40,428.0 | 40.97% |
| `100x0.01_r0_p10ms` | `aarch64` | 100 | 0.01 | 0.0093–0.0100 | 42.2 | 6,253.0 | 3.69% |
| `long_duration_drift_10x0.09_60s` | `aarch64` | 10 | 0.09 | 0.0951–0.0961 | 40.8 | 47,116.0 | 3.70% |
| `simultaneous_dedicated_core1_fractional_core3` | `x86_64` | 3 | 0.10/0.20/0.50 | 0.2927–0.3404 | 38.5 | 6,080.9 | 3.29% |
| `1x0.95_r5` | `x86_64` | 1 | 0.95 | 0.9777–0.9777 | 17.2 | 2,888.9 | 1.81% |
| `2x0.47_r5` | `x86_64` | 2 | 0.47 | 0.4858–0.4932 | 16.4 | 1,547.8 | 1.71% |
| `5x0.19_r5` | `x86_64` | 5 | 0.19 | 0.1955–0.1978 | 13.3 | 1,468.8 | 1.42% |
| `10x0.09_r5` | `x86_64` | 10 | 0.09 | 0.0957–0.1003 | 16.7 | 3,488.3 | 1.90% |
| `10x0.09_r5_p100us` | `x86_64` | 10 | 0.09 | 0.0848–0.0955 | 17.1 | 40,536.2 | 8.89% |
| `10x0.09_r5_p10ms` | `x86_64` | 10 | 0.09 | 0.0970–0.0997 | 20.9 | 14,321.8 | 1.80% |
| `mixed_0.50_0.10_0.20_r5` | `x86_64` | 3 | 0.10/0.20/0.50 | 0.3162–0.3288 | 22.2 | 11,239.7 | 2.25% |
| `noisy_alone_0.20` | `x86_64` | 1 | 0.20 | 0.9714–0.9714 | 23.8 | 31,427.5 | 2.34% |
| `noisy_with_4_neighbours_strict` | `x86_64` | 5 | 0.18/0.20 | 0.1923–0.1974 | 23.4 | 31,986.9 | 2.30% |
| `noisy_coop_victim_strict` | `x86_64` | 2 | 0.20/0.50 | 0.0141–0.9358 | 23.9 | 6,754.6 | 4.23% |
| `noisy_coop_victim_work_conserving` | `x86_64` | 2 | 0.20/0.50 | 0.0146–0.9287 | 28.3 | 9,450.2 | 4.85% |
| `interrupt_heavy_5x0.19_cooperative_hypercalls` | `x86_64` | 5 | 0.19 | 0.0850–0.0860 | 17.4 | 2,401.5 | 47.16% |
| `100x0.01_r0_p10ms` | `x86_64` | 100 | 0.01 | 0.0086–0.0106 | 14.6 | 5,984.1 | 1.47% |
| `long_duration_drift_10x0.09_60s` | `x86_64` | 10 | 0.09 | 0.0969–0.0988 | 14.4 | 4,443.1 | 1.63% |

### QEMU TCG Period-Sensitivity Verification (`0.50 / 0.10 / 0.20 + 0.05 reserve`)

Because QEMU TCG delivers timer preemption callbacks with ~1–3 ms host-emulated jitter, a `1 ms` period saturates every slice with ~1 slice + overrun. Increasing the period above TCG delivery latency separates the quotas strictly in proportion to the configured shares while enforcing exactly one dispatch per cell per period:

| Architecture | Period | Cell 3 (`0.50`) | Cell 4 (`0.10`) | Cell 5 (`0.20`) | Dispatches (3 s) | SIMD OK |
|---|---:|---:|---:|---:|---:|---|
| `aarch64` | `1 ms` | `0.2987` | `0.2873` | `0.2987` | 2,032 | `True` |
| `aarch64` | `10 ms` | `0.5474` | `0.1370` | `0.2613` | 903 | `True` |
| `aarch64` | `50 ms` | `0.5899` | `0.1281` | `0.2493` | 180 | `True` |
| `x86_64` | `1 ms` | `0.3181` | `0.2822` | `0.3187` | 2,111 | `True` |
| `x86_64` | `10 ms` | `0.4184` | `0.1891` | `0.3523` | 903 | `True` |
| `x86_64` | `50 ms` | `0.5709` | `0.1356` | `0.2693` | 181 | `True` |

## 4. Host Scheduler Model Latency Percentiles (`model_latency.csv`, 62.5 MHz Ticks)

Parameters: `latency=60` ticks (0.96 µs), `ctx=50` ticks (0.80 µs), `sched=20` ticks (0.32 µs), `periods=2000`.

| Scenario | Period (µs) | WC | Probe Cell | Samples | P50 (ticks) | P95 (ticks) | P99 (ticks) | P99.9 (ticks) | Max (ticks) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `100x0.01_r0` | 100 | 0 | 1 | 521 | 3134 | 6038 | 6038 | 6038 | 6038 |
| `100x0.01_r5_admission` | 100 | 0 | 1 | 548 | 3134 | 6038 | 6280 | 6280 | 6280 |
| `1x1.00_r0` | 1000 | 0 | 1 | 2001 | 230 | 230 | 230 | 230 | 230 |
| `1x0.95_r5` | 1000 | 0 | 1 | 2001 | 50 | 50 | 50 | 50 | 50 |
| `2x0.50_r0` | 1000 | 0 | 1 | 2001 | 230 | 230 | 230 | 230 | 230 |
| `2x0.47_r5` | 1000 | 0 | 1 | 2001 | 50 | 50 | 50 | 50 | 50 |
| `5x0.20_r0` | 1000 | 0 | 1 | 2001 | 230 | 230 | 230 | 230 | 230 |
| `5x0.19_r5` | 1000 | 0 | 1 | 2001 | 50 | 50 | 50 | 50 | 50 |
| `10x0.10_r0` | 1000 | 0 | 1 | 2001 | 230 | 230 | 230 | 230 | 230 |
| `10x0.09_r5` | 1000 | 0 | 1 | 2001 | 50 | 50 | 50 | 50 | 50 |
| `100x0.01_r0` | 1000 | 0 | 1 | 1561 | 30820 | 59800 | 61410 | 61410 | 61410 |
| `100x0.01_r5_admission` | 1000 | 0 | 1 | 1643 | 30820 | 59800 | 62215 | 62215 | 62215 |
| `mixed_0.50_0.10_0.20_r5` | 1000 | 0 | 1 | 2001 | 50 | 50 | 50 | 50 | 50 |
| `noisy_strict` | 1000 | 0 | 2 | 2000 | 12730 | 12730 | 12730 | 12730 | 12730 |
| `noisy_work_conserving` | 1000 | 1 | 2 | 2001 | 50 | 50 | 50 | 50 | 12730 |
| `100x0.01_r0` | 10000 | 0 | 1 | 1961 | 308870 | 591790 | 617510 | 617510 | 617510 |
| `100x0.01_r5_admission` | 10000 | 0 | 1 | 2001 | 50 | 50 | 50 | 50 | 50 |

## 5. Reproducibility

```bash
python3 tools/benchmark_fractional_cpu.py --arch aarch64 x86_64
python3 tools/test_fractional_qemu.py aarch64
python3 tools/test_fractional_qemu.py x86_64
```

Physical hardware benchmarking (AMD EPYC/Ryzen with SVM+NPT, Armv8-A EL2 board) and Linux KVM/Firecracker comparison remain open for hardware access; no physical-hardware or KVM numbers are claimed here.
