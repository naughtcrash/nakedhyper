# NakedHyper — Security Invariants and Evidence

Evidence levels used throughout:

- **PROVED**: GNATprove, 0 unproved, 0 justified, both profiles.
- **ISA-PROVED**: SMT over disassembled machine code ([ASSEMBLY_VERIFICATION_REPORT.md](ASSEMBLY_VERIFICATION_REPORT.md)).
- **MODEL-CHECKED**: TLC over a bounded abstract model; *not* a proof of the implementation.
- **TESTED**: host suite or QEMU.
- **ASSUMED**: see H1–H11 in [HARDWARE_TRUST_CONTRACTS.md](HARDWARE_TRUST_CONTRACTS.md).

## 1. Spatial isolation

| Invariant | Evidence |
|---|---|
| S1. No cell's Stage-2 / NPT table maps hypervisor frames 0..7 | PROVED: `S2_Table_Hardware_Safe` is the postcondition of `Build_Cell_S2_Table` and a `Pre` of `HW_Install_Cell_S2_Table`. `Build_*_Hierarchy` postconditions carry it into the L1/L2 and PML4/PDPT/PD pages. MODEL-CHECKED: `HypervisorSelfProtectionInvariant` |
| S2. Cell tables are pairwise disjoint | PROVED: `Partition_Well_Formed` (single owner per frame); `Hypervisor_Well_Formed` preserved by every lifecycle operation. MODEL-CHECKED: `DisjointCellMemoryInvariant` (built **and** installed tables) |
| S3. W^X on every Stage-2 / NPT entry | PROVED: `Mem_Perm` cannot represent RWX; `ARM64_S2_Is_Writable ∧ Executable` is never true for built entries. TESTED: host suite checks every frame |
| S4. Hypervisor Stage-1 W^X and guard pages | ISA-PROVED (T05) for the PTE policy and `SCTLR_EL2.WXN`. TESTED: ELF segment audit |
| S5. Installation activates the mechanism | ISA-PROVED (T03a): `HCR_EL2.VM = 1` and the cell's `VTTBR_EL2` at every `eret`; `HCR_EL2.VM = 0` on return (T03b). PROVED: `X86_VMCB_Isolation_Safe` (`NP_ENABLE = 1`, `ASID = Cell`, intercepts) for every VMCB built; `Prepare_X86_Guest_Step` and `Decode_X86_Guest_Exit` preserve `NP_ENABLE`/`NCR3`. ASSUMED: H1, H2 |
| S6. Installed tables equal verified tables at boot publication | PROVED (ghost ordering): `HW_Publish_Boot_Ready` requires `Ghost_S2_Installed` and `Ghost_Payload_Loaded` for both cells; `HW_Run_Guest_Step` requires publication. MODEL-CHECKED: `HardwareInstallationConsistencyInvariant` (distinct VMIDs) |
| S7. Guest entry context is confined to the cell | PROVED: `ARM64_Context_Isolation_Safe` (SPSR = EL1h, never EL2; ELR / SP_EL1 inside the cell's frames); x86 `RIP`/`RSP` inside the cell's frames |
| S8. Cross-cell access is trapped at runtime | TESTED (QEMU, both architectures, diagnostic profile): rogue read of Cell 2's frame faults at the exact GPA; Cell 1 is quarantined while Cell 2 keeps running |

## 2. Restart and live-upgrade safety (Defects B-1, B-2, B-3)

**Finding (baseline):** `AP_Cell_Worker` released the spinlock before `HW_Run_Guest_Step` and kept no record of the in-flight step. Core 0 could therefore scrub and reload a cell's RAM and context while the guest was still executing on its core, and an exit from the old epoch could later be applied to the restarted cell. This was established by code inspection. It is reproduced as a counterexample-free property only in the fixed model; no baseline exploit was run.

**Protocol now implemented:**

1. `Acquire_Guest_Step_Lease` runs under the lock. It records `Lease_Epoch = Epoch` and is refused unless the cell is `Running`.
2. The world switch runs **without** the lock.
3. `Commit_Guest_Step_Exit` runs under the lock. It releases the lease and **drops the exit** if `State /= Running` or `Epoch /= Lease_Epoch`.
4. Control plane order:
   - `Begin_Restart` sets `Restarting`, quiesces DMA policy and clears `Code_Scrubbed`.
   - `Wait_For_Cell_Core_Quiesced` waits (bounded) until there is no active lease.
   - Only then is the reload prepared.
   - `HW_Scrub_And_Load_Cell_Payload` runs under the lock.
   - `Finalize_Verified_Hardware_Reload` compares the SHA-256 **of the loaded RAM** and the actual entry PA against the authenticated manifest before `Commit_Verified_Cell_Reload` increments the epoch.

| Invariant | Evidence |
|---|---|
| R1. Memory and context are not modified while the guest holds a lease | PROVED: `Prepare/Finalize_Verified_Hardware_Reload` require `Cell_Execution_Quiesced`. MODEL-CHECKED: `NoMemoryScrubWhileGuestExecutingInvariant`, `GuestNeverExecutesScrubbedOrMismatchedRAMInvariant` |
| R2. Stale exits cannot mutate a restarted cell | PROVED: postcondition of `Commit_Guest_Step_Exit` (stale ⇒ `RT.H = RT.H'Old`). TESTED: host regression plus a 5,000-step randomized interleaving |
| R3. The restart acknowledgement is never stale | MODEL-CHECKED: `RestartAckImpliesQuiescedInvariant`. Implementation: `+SIGNED_OK` is emitted only if `Wait_For_Cell_Core_Quiesced` returned `Quiesced = True` (proved post: no active lease); on timeout the reply is `-SIGNED_ERR RESOURCE_BUSY` |
| R4. Epochs are strictly monotonic per cell; other cells are unaffected | PROVED: `Commit_Verified_Cell_Reload` post (`Epoch = Epoch'Old + 1`, other cells unchanged) |
| R5. Scrub covers the full 2 MiB code frame and the full 2 MiB data frame, except one authorized 4 KiB arena page | PROVED: `Scrub_Plan_Covers_Required_Regions` (post of `Compute_Cell_Scrub_Plan`, pre of `HW_Scrub_And_Load_Cell_Payload`). The baseline scrubbed 64 KiB of each frame. ASSUMED: the body zeroes exactly the plan |
| R6. The preserved arena is only kept if it was authorized | PROVED: `Preserving_Arena = Preserve_Arena ∧ Arena_Valid`. MODEL-CHECKED: `AuthorizedArenaOnlyInvariant` |
| R7. Loaded code matches the authenticated manifest | PROVED: `Finalize_Verified_Hardware_Reload` succeeds only if `Actual_Loaded_SHA = Expected_SHA256` and `Actual_Entry_PA = Req.Entry_PA`; `Prepare_*` checks the entry PA against the cell's code frame. TESTED: injected RAM-hash corruption fails closed |
| R8. A failed upgrade leaves the cell safe | PROVED: the failure branch keeps `Restarting ∧ ¬Code_Scrubbed ∧ quiesced`. MODEL-CHECKED: `CtrlAbortBadUpgrade` |
| R9. Liveness: faulted or restarting cells eventually run again | MODEL-CHECKED under per-process weak/strong fairness and sufficient nonces. **Not** true of the implementation for a non-yielding guest (limitation L-1, assumption H10) |
| R10. DMA quiesced before modification | PROVED at the **policy** level (`All_Cell_Devices_Quiesced`). No hardware IOMMU is programmed (H11). Real DMA isolation is **not implemented** |

## 3. Control-plane security (Defect B-4)

| Invariant | Evidence |
|---|---|
| C1. No private signing key in hypervisor images | PROVED by construction (only `Pinned_Provider_PK`, checked equal to the derived key in the host suite). CI: build-time binary key audit plus the `tcb-minimization` source scan |
| C2. Unsigned `INJECT_FAULT` / `POWEROFF` impossible in production | PROVED: `Parse_Serial_Line` postcondition under `Allow_Unsigned_Diagnostic_Commands = False`. Mutation M8 confirms the contract catches a leak. TESTED (QEMU production) |
| C3. Signed fault injection rejected in production; nonce burned | PROVED (`Outcome_Authorized_Fault_Test ⇒ Allow_Fault_Inject`). TESTED |
| C4. Authentication precedes any state change; failed authentication or replay changes nothing | PROVED: `Status in Auth_Failed / Replay_Detected ⇒ H = H'Old` |
| C5. Replay protection: strictly increasing nonce, including for authenticated-but-rejected commands | PROVED: `H.Last_Nonce > H'Old.Last_Nonce` on every non-auth-failure outcome. TESTED |
| C6. Anti-rollback: `Build_Seq > Installed_Seq` on boot and on reload | PROVED (lifecycle preconditions/guards). MODEL-CHECKED: `AntiRollbackMonotonicSeqInvariant`. TESTED |
| C7. Production/diagnostic selection is compile-time | `src/config/{production,diagnostic}/nakedhyper_build_config.ads`; `production` is the default in every GPR. Both profiles are proved |

## 4. IPC isolation

PROVED in `NakedHyper_Bus`: only the configured producer may send and only the configured consumer may receive; a producer restart bumps the channel epoch so the consumer observes `Channel_Reset`; unrelated channels are unchanged. MODEL-CHECKED: `NakedBusIPC.tla`. TESTED: QEMU confirms the epoch reset, and Cell 2 is unaffected through 25 consecutive restarts of Cell 1.

## 5. Runtime safety (Defect B-5)

- `-gnatp` has been removed from both bare-metal GPRs. `-gnato` is enabled and all Ada checks are active in every image unit. The `tcb-minimization` gate rejects any reintroduction.
- Any check failure reaches `__gnat_last_chance_handler`, which halts deterministically. On ARM64 at EL2 it now uses `smc #0` (PSCI `SYSTEM_OFF`) instead of the baseline `hvc`, which at EL2 would trap to itself.
- For proved units the checks are redundant (AoRTE proved). For the two `SPARK_Mode (Off)` hardware bodies they are the only protection.
- **Exception:** `verification/spark/sparknacl_build.gpr` uses `-gnatp`, but only for the host-side library build that GNATprove links against. It is not part of either image.

## 6. Concurrency and memory ordering

| Topic | Status |
|---|---|
| Shared state ownership | All mutation of `RT` (hypervisor state, telemetry, leases) occurs between `HW_Spin_Lock` / `HW_Spin_Unlock`. PROVED via `Ghost_Lock_Held` preconditions on every runtime procedure that mutates `RT` (per-thread view) |
| Deadlock | One global lock, no nesting (`Pre => not Ghost_Lock_Held` on `HW_Spin_Lock`, PROVED). `HW_Run_Guest_Step` requires the lock **not** held, so a guest step can never block the control plane |
| Starvation | Not proved. Hardware exclusives give no fairness, so lock fairness is ASSUMED. TLA+ liveness assumes strong fairness of the control actions |
| Boot publication | Release (`stlr` / `lock xadd`) and acquire (`ldar` / locked load). Previously a plain Ada `Atomic` flag (Defect B-8) |
| Code publication to the I-cache | `dc cvau` over the exact range, then `dsb ish; ic ialluis; dsb ish; isb`. Range coverage ISA-PROVED (T04) |
| Weak-memory modelling | TLA+ models assume sequential consistency **for lock-protected state**, which is justified only under H3 (acquire/release locks give SC for data-race-free programs). No axiomatic Arm/x86 model was checked (tooling unavailable) |

## 7. TLA+ ↔ implementation traceability

Every action in the four specifications names the SPARK subprogram(s) it abstracts (header comments in `verification/tla/*.tla`). This is **traceability, not refinement**: no refinement mapping has been mechanically checked. The SPARK postconditions of the named procedures were written to match each action's effect on the corresponding variables, but the correspondence is argued informally.

## 8. Residual risks

- **L-1** (H10): no preemption intercept, so a non-yielding guest blocks its own restart. The restart fails closed, but availability is lost.
- **L-2** (H11): no hardware IOMMU, so DMA isolation is policy-only.
- **L-3** (H3): lock exclusivity and ordering are trusted.
- **L-4**: QEMU TCG is the only execution platform tested. No physical AMD-V or Armv8 hardware runs have been made.
- **L-5**: The development root key is used for tests and QEMU. Production deployments must re-pin `Pinned_Provider_PK` to an offline-held key.
