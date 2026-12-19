--  NakedHyper Fractional CPU Allocation: unit, property, regression & model tests.
--  Runs the REAL SPARK units with runtime contract checking (-gnata).
with Ada.Text_IO;             use Ada.Text_IO;
with Interfaces;              use Interfaces;
with NakedHyper_Types;        use NakedHyper_Types;
with NakedHyper_Partitions;   use NakedHyper_Partitions;
with NakedHyper_S2MMU;        use NakedHyper_S2MMU;
with NakedHyper_Crypto;       use NakedHyper_Crypto;
with NakedHyper_Lifecycle;    use NakedHyper_Lifecycle;
with NakedHyper_Control;      use NakedHyper_Control;
with NakedHyper_Arch_Spec;    use NakedHyper_Arch_Spec;
with NakedHyper_Sched;        use NakedHyper_Sched;
with NakedHyper_Runtime_Core; use NakedHyper_Runtime_Core;
with Sched_Sim;               use Sched_Sim;

procedure Test_Fractional_Sched is

   Total_Checks : Natural := 0;

   procedure Check (Cond : Boolean; Msg : String) is
   begin
      if not Cond then
         Put_Line ("[FAIL] " & Msg);
         raise Program_Error with Msg;
      end if;
      Total_Checks := Total_Checks + 1;
   end Check;

   Hz : constant Valid_HW_Timer_Hz := 62_500_000;  --  QEMU virt CNTFRQ_EL0

   type Sched_Period_Us_Array is array (Positive range <>) of Sched_Period_Us;

   Provider_Seed : constant Bytes_32 :=
     (16#4E#, 16#41#, 16#4B#, 16#45#, 16#44#, 16#48#, 16#59#, 16#50#,
      16#45#, 16#52#, 16#5F#, 16#52#, 16#4F#, 16#4F#, 16#54#, 16#5F#,
      16#53#, 16#45#, 16#45#, 16#44#, 16#5F#, 16#32#, 16#30#, 16#32#,
      16#36#, 16#5F#, 16#56#, 16#31#, 16#5F#, 16#4B#, 16#45#, 16#59#);

begin
   Put_Line ("=== NakedHyper Fractional CPU Scheduler Unit/Property/Model Suite ===");

   ---------------------------------------------------------------------------
   --  1. Fixed-point tick arithmetic (no floating point)
   ---------------------------------------------------------------------------
   Check (Compute_Period_Ticks (100, Hz) = 6_250, "100 us period @62.5 MHz = 6250 ticks");
   Check (Compute_Period_Ticks (1_000, Hz) = 62_500, "1 ms period = 62500 ticks");
   Check (Compute_Period_Ticks (10_000, Hz) = 625_000, "10 ms period = 625000 ticks");
   Check (Compute_Period_Ticks (100, 1_000_000) = 100, "100 us @1 MHz = 100 ticks (minimum)");
   Check (Compute_Share_Ticks (62_500, 50) = 31_250, "0.50 CPU of 1 ms = 31250 ticks");
   Check (Compute_Share_Ticks (62_500, 1) = 625, "0.01 CPU of 1 ms = 625 ticks");
   Check (Compute_Share_Ticks (6_250, 1) = 62, "0.01 CPU of 100 us = 62 ticks (floor)");
   Check (Compute_Share_Ticks (100, 1) = 1, "0.01 CPU of minimal period >= 1 tick");
   for Sh in CPU_Share_Units loop
      Check (Compute_Share_Ticks (62_500, Sh) = (62_500 * Long_Long_Integer (Sh)) / 100,
             "Exact integer floor share ticks");
   end loop;

   ---------------------------------------------------------------------------
   --  2. Admission control (Section 2 example + overcommit rejection)
   ---------------------------------------------------------------------------
   declare
      S  : Core_Scheduler;
      St : Status_Code;
   begin
      Configure_Core_Scheduler (S, Core_Fractional, 1_000, Hz, 5, False, 0, St);
      Admit_Cell (S, 1, 50, Sched_Runnable, St);
      Check (St = Status_OK, "Admit NakedKV 0.50");
      Admit_Cell (S, 2, 10, Sched_Runnable, St);
      Check (St = Status_OK, "Admit NakedDNS 0.10");
      Admit_Cell (S, 3, 20, Sched_Runnable, St);
      Check (St = Status_OK, "Admit NakedWeb 0.20");
      Check (S.Allocated_Share = 80 and then S.Reserve_Share = 5, "0.80 allocated + 0.05 reserve");
      Admit_Cell (S, 4, 16, Sched_Runnable, St);
      Check (St = Status_Out_Of_Capacity and then S.Admitted_Count = 3,
             "Reject 0.16 (0.80 + 0.16 + 0.05 = 1.01 > 1.00)");
      Admit_Cell (S, 4, 15, Sched_Runnable, St);
      Check (St = Status_OK and then S.Allocated_Share = 95, "Admit 0.15 exactly to capacity");
      Admit_Cell (S, 5, 1, Sched_Runnable, St);
      Check (St = Status_Out_Of_Capacity, "Reject any further 0.01 at full capacity");
      Admit_Cell (S, 1, 1, Sched_Runnable, St);
      Check (St = Status_Resource_Busy, "Reject duplicate admission of same cell");
      Check (S.Allocated_Quota_Ticks + S.Reserve_Ticks <= S.Period_Ticks,
             "Tick-level conservation (P1)");
   end;

   declare
      S  : Core_Scheduler;
      St : Status_Code;
      N  : Natural := 0;
   begin
      Configure_Core_Scheduler (S, Core_Fractional, 1_000, Hz, 0, False, 0, St);
      for C in Cell_ID loop
         Admit_Cell (S, C, 1, Sched_Runnable, St);
         if St = Status_OK then
            N := N + 1;
         end if;
      end loop;
      Check (N = 100, "Exactly 100 x 0.01 admitted with zero reserve (nominal)");
      Configure_Core_Scheduler (S, Core_Fractional, 1_000, Hz, 5, False, 0, St);
      N := 0;
      for C in Cell_ID loop
         Admit_Cell (S, C, 1, Sched_Runnable, St);
         if St = Status_OK then
            N := N + 1;
         end if;
      end loop;
      Check (N = 95, "Only 95 x 0.01 admitted with 0.05 hypervisor reserve (no overcommit)");
   end;

   declare
      S  : Core_Scheduler;
      St : Status_Code;
   begin
      Configure_Core_Scheduler (S, Core_Dedicated, 1_000, Hz, 50, True, 0, St);
      Check (S.Reserve_Share = 0 and then not S.Work_Conserving,
             "Dedicated mode forces zero reserve and strict mode");
      Admit_Cell (S, 7, 100, Sched_Runnable, St);
      Check (St = Status_OK, "Dedicated core admits one 1.00 cell");
      Admit_Cell (S, 8, 1, Sched_Runnable, St);
      Check (St = Status_Resource_Busy, "Dedicated core rejects any second cell");
   end;

   ---------------------------------------------------------------------------
   --  3. Strict mode: bounded overrun, no budget theft, starvation freedom
   ---------------------------------------------------------------------------
   declare
      Cfg   : Sim_Config := (Period_Us => 1_000, Reserve => 5, Periods => 2_000,
                             Preempt_Latency => 60, Ctx_Cost => 50, Sched_Cost => 20,
                             others => <>);
      Specs : Cell_Spec_Array (1 .. 10) := (others => (Share => 9, Beh => Beh_NonCoop, Burst => 0));
      Res   : Cell_Result_Array (1 .. 10);
      Tot   : Sim_Totals;
      FS    : Core_Scheduler;
   begin
      Run (Cfg, Specs, Res, Tot, FS);
      Check (Tot.Phase_Locked, "10 x 0.09 strict: phase-locked replenishment");
      Check (Tot.Max_Concurrent <= 1, "Never two cells Running on one core (P4)");
      for C in Res'Range loop
         Check (Res (C).Admitted, "10 x 0.09 all admitted");
         Check (Res (C).Max_Overrun <= Cfg.Preempt_Latency,
                "Per-period overrun bounded by preemption latency (P3)");
         Check (Res (C).Max_Period_Usage <= Res (C).Quota_Ticks + Cfg.Preempt_Latency,
                "No cell exceeds quota + latency in any period (P2 strict)");
         Check (Res (C).Min_Period_Usage >= Res (C).Quota_Ticks,
                "Every non-cooperative cell receives its full quota each period (P7)");
         Check (Res (C).Slack_Ticks = 0, "Strict mode grants no slack");
         Check (Res (C).Periods_Starved = 0, "No starved periods");
      end loop;
   end;

   ---------------------------------------------------------------------------
   --  4. Strict vs work-conserving with noisy neighbour + light cell
   ---------------------------------------------------------------------------
   declare
      Specs : constant Cell_Spec_Array (1 .. 2) :=
        (1 => (Share => 20, Beh => Beh_NonCoop, Burst => 0),
         2 => (Share => 50, Beh => Beh_Light, Burst => 3_000));
      Res_S, Res_W : Cell_Result_Array (1 .. 2);
      Tot_S, Tot_W : Sim_Totals;
      FS           : Core_Scheduler;
      Cfg          : Sim_Config := (Periods => 1_000, Preempt_Latency => 60,
                                    Ctx_Cost => 50, Sched_Cost => 20, others => <>);
   begin
      Run (Cfg, Specs, Res_S, Tot_S, FS);
      Cfg.Work_Conserving := True;
      Run (Cfg, Specs, Res_W, Tot_W, FS);
      Check (Res_S (1).Slack_Ticks = 0, "Strict: noisy neighbour receives zero slack");
      Check (Res_S (1).Max_Period_Usage <= Res_S (1).Quota_Ticks + 60,
             "Strict: unused light-cell budget never inflates noisy neighbour");
      Check (Res_W (1).Slack_Ticks > 0, "Work-conserving: noisy neighbour may use idle slack");
      Check (Res_W (2).Min_Period_Usage >= 3_000,
             "Work-conserving: light cell still receives its burst each period");
      Check (Res_S (2).Min_Period_Usage >= 3_000, "Strict: light cell receives its burst");
      Check (Res_W (1).Guest_Ticks > Res_S (1).Guest_Ticks, "WC strictly increases utilisation");
   end;

   ---------------------------------------------------------------------------
   --  5. Overload (insufficient reserve): isolation still holds per period
   ---------------------------------------------------------------------------
   declare
      Specs : constant Cell_Spec_Array (1 .. 100) := (others => (Share => 1, Beh => Beh_NonCoop, Burst => 0));
      Res   : Cell_Result_Array (1 .. 100);
      Tot   : Sim_Totals;
      FS    : Core_Scheduler;
      Cfg   : constant Sim_Config := (Period_Us => 1_000, Reserve => 0, Periods => 200,
                                      Preempt_Latency => 60, Ctx_Cost => 50, Sched_Cost => 20,
                                      others => <>);
   begin
      Run (Cfg, Specs, Res, Tot, FS);
      for C in Res'Range loop
         Check (Res (C).Max_Period_Usage <= Res (C).Quota_Ticks + Cfg.Preempt_Latency,
                "Overload: no cell exceeds quota + latency even when reserve is undersized");
      end loop;
      Check (Tot.Phase_Locked, "Overload: replenishment remains phase-locked");
   end;

   ---------------------------------------------------------------------------
   --  6. Long-duration drift: 100,000 periods phase-locked exactly
   ---------------------------------------------------------------------------
   declare
      Specs : constant Cell_Spec_Array (1 .. 1) := (1 => (Share => 10, Beh => Beh_Light, Burst => 100));
      Res   : Cell_Result_Array (1 .. 1);
      Tot   : Sim_Totals;
      FS    : Core_Scheduler;
      Cfg   : constant Sim_Config := (Period_Us => 100, Periods => 100_000, Ctx_Cost => 5,
                                      others => <>);
   begin
      Run (Cfg, Specs, Res, Tot, FS);
      Check (Tot.Phase_Locked and then FS.Period_Start_Tick = FS.Period_Count * FS.Period_Ticks,
             "100,000 x 100 us periods with zero cumulative drift");
      Check (FS.Period_Count = 100_000, "Exact period count");
   end;

   ---------------------------------------------------------------------------
   --  7. Fault containment + independent restart on a shared core
   ---------------------------------------------------------------------------
   declare
      Specs : constant Cell_Spec_Array (1 .. 3) := (others => (Share => 30, Beh => Beh_NonCoop, Burst => 0));
      Res   : Cell_Result_Array (1 .. 3);
      Tot   : Sim_Totals;
      FS    : Core_Scheduler;
      Cfg   : constant Sim_Config := (Periods => 300, Preempt_Latency => 60, Ctx_Cost => 50,
                                      Fault_Cell_Id => 2, Fault_At_Period => 100,
                                      Restart_At_Period => 200, others => <>);
   begin
      Run (Cfg, Specs, Res, Tot, FS);
      Check (Res (2).Periods_Starved >= 99 and then Res (2).Periods_Starved <= 101,
             "Faulted cell receives no CPU while faulted");
      Check (Res (1).Periods_Starved = 0 and then Res (3).Periods_Starved = 0,
             "Siblings unaffected by fault on shared core (P9)");
      Check (Res (1).Min_Period_Usage >= Res (1).Quota_Ticks,
             "Siblings keep full quota during sibling fault");
      Check (FS.Entries (2).State /= Sched_Faulted, "Restarted cell schedulable again (P15)");
   end;

   ---------------------------------------------------------------------------
   --  8. Periods 100 us / 1 ms / 10 ms: mixed allocation accuracy
   ---------------------------------------------------------------------------
   for P_Us of Sched_Period_Us_Array'(100, 1_000, 10_000) loop
      declare
         Specs : constant Cell_Spec_Array (1 .. 3) :=
           (1 => (Share => 50, Beh => Beh_NonCoop, Burst => 0),
            2 => (Share => 10, Beh => Beh_NonCoop, Burst => 0),
            3 => (Share => 20, Beh => Beh_NonCoop, Burst => 0));
         Res   : Cell_Result_Array (1 .. 3);
         Tot   : Sim_Totals;
         FS    : Core_Scheduler;
         Cfg   : constant Sim_Config := (Period_Us => P_Us, Periods => 500,
                                         Preempt_Latency => 60, Ctx_Cost => 50,
                                         Sched_Cost => 20, others => <>);
      begin
         Run (Cfg, Specs, Res, Tot, FS);
         for C in Res'Range loop
            Check (Res (C).Max_Period_Usage <= Res (C).Quota_Ticks + 60,
                   "Mixed 0.50/0.10/0.20: strict bound at every period length");
            Check (Res (C).Min_Period_Usage >= Res (C).Quota_Ticks,
                   "Mixed: full quota delivered each period");
         end loop;
      end;
   end loop;

   ---------------------------------------------------------------------------
   --  9. Runtime integration: dedicated + fractional simultaneously, leases,
   --     non-cooperative preemption exits, shared-core fault & restart race
   ---------------------------------------------------------------------------
   declare
      RT       : Runtime_Context;
      S2_A     : S2_L2_Table;
      S2_B     : S2_L2_Table;
      S2_T     : S2_L2_Table;
      Sha_V1   : Bytes_32;
      Sha_V2   : Bytes_32;
      Img_V1   : constant Byte_Array (1 .. 64) := (others => 16#11#);
      Img_V2   : constant Byte_Array (1 .. 64) := (others => 16#22#);
      St       : Status_Code;
      Req      : Verified_Sched_Request;
      Now      : Monotonic_Ticks := 0;
      Can_Run  : Boolean;
      Cell     : Cell_ID;
      Ep       : Unsigned_64;
      Quant    : Budget_Ticks;
      Inj      : Boolean;
      R0, R1   : Unsigned_64;
      Stale    : Boolean;
      Trapped  : Boolean;
      Ex       : Guest_Exit_Info;
      Runs     : array (Cell_ID) of Natural := (others => 0);
      Outcome  : Control_Outcome_Kind;
      Tgt      : Cell_ID;
      Rel      : Verified_Reload_Request;
      Sreq     : Verified_Sched_Request;
      Buf      : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
      Len      : Natural;
      Frac_Core : constant Guest_Core_ID := 3;
   begin
      Compute_SHA256 (Img_V1, Sha_V1);
      Compute_SHA256 (Img_V2, Sha_V2);
      Init_Runtime_State (RT, Arch_ARM64_EL2, Sha_V1, Sha_V2,
                          16#4100_0000#, 16#4140_0000#, S2_A, S2_B, St);
      Check (St = Status_OK and then Runtime_Well_Formed (RT), "Runtime boots dedicated cells 1 & 2");

      --  Dedicated cores keep quantum = 0 (no periodic timer).
      Acquire_Scheduled_Step_Lease (RT, 1, Now, Can_Run, Cell, Ep, Quant, Inj, R0, R1);
      Check (Can_Run and then Cell = 1 and then Quant = 0,
             "Dedicated core 1: lease with zero preemption quantum");
      Ex := (Kind => Exit_Hypercall, Arg0 => HC_Heartbeat_Poll, Arg1 => 5, Arg2 => 1,
             Fault_GPA => 0, Syndrome => 0);
      Commit_Scheduled_Step_Exit (RT, 1, 1, Ep, 0, 0, 0, Ex, False, Stale, Trapped);
      Check (not Stale and then not Trapped and then not RT.Leases (1).Active,
             "Dedicated exit committed");

      --  Configure fractional core 3 alongside dedicated cores 1 & 2.
      Req := (Target_Core => Frac_Core, Mode => Core_Fractional, Period_Us => 1_000,
              Reserve_Share => 5, Work_Conserving => False, others => <>);
      Configure_Runtime_Core_Schedule (RT, Req, Hz, Now, St);
      Check (St = Status_OK and then RT.H.Partitions.Core_Modes (Frac_Core) = Core_Fractional,
             "Configure fractional core 3");
      Configure_Runtime_Core_Schedule (RT, Req, Hz, Now, St);
      Check (St = Status_Resource_Busy, "Re-configuring a configured core rejected");
      declare
         Bad : Verified_Sched_Request := Req;
      begin
         Bad.Target_Core := 1;
         Configure_Runtime_Core_Schedule (RT, Bad, Hz, Now, St);
         Check (St = Status_Resource_Busy, "Cannot convert dedicated core 1 to fractional (P-dedicated)");
      end;

      for C in Cell_ID range 3 .. 5 loop
         Sreq := (Target_Core => Frac_Core, Target_Cell => C,
                  Share => (if C = 3 then 50 elsif C = 4 then 10 else 20),
                  Use_V2 => False, NonCoop => True, others => <>);
         Commit_Admitted_Cell
           (RT, Sreq, Arch_ARM64_EL2, Frame_To_ARM64_PA (Cell_Code_Frame (C)), Sha_V1, S2_T, St);
         Check (St = Status_OK and then RT.H.Cells (C).State = Cell_Running,
                "Admit fractional cell onto shared core 3");
         Check (S2_Table_Hardware_Safe (S2_T, Arch_ARM64_EL2), "Admitted cell Stage-2 table W^X safe");
      end loop;

      Sreq := (Target_Core => Frac_Core, Target_Cell => 6, Share => 16, others => <>);
      Commit_Admitted_Cell
        (RT, Sreq, Arch_ARM64_EL2, Frame_To_ARM64_PA (Cell_Code_Frame (6)), Sha_V1, S2_T, St);
      Check (St = Status_Out_Of_Capacity and then RT.H.Cells (6).State = Cell_Unconfigured,
             "Runtime admission rejects overcommit atomically");
      Sreq := (Target_Core => 1, Target_Cell => 6, Share => 10, others => <>);
      Commit_Admitted_Cell
        (RT, Sreq, Arch_ARM64_EL2, Frame_To_ARM64_PA (Cell_Code_Frame (6)), Sha_V1, S2_T, St);
      Check (St /= Status_OK, "Cannot place a cell on a dedicated core");
      Sreq := (Target_Core => Frac_Core, Target_Cell => 6, Share => 10, others => <>);
      Commit_Admitted_Cell
        (RT, Sreq, Arch_ARM64_EL2, Frame_To_ARM64_PA (Cell_Code_Frame (6)), Sha_V2, S2_T, St);
      Check (St = Status_Manifest_Invalid, "Wrong payload hash rejected at admission");

      --  Non-cooperative timer-preempted execution: 600 slices.
      for Step in 1 .. 600 loop
         Acquire_Scheduled_Step_Lease (RT, Frac_Core, Now, Can_Run, Cell, Ep, Quant, Inj, R0, R1);
         if Can_Run then
            Check (Quant >= 1, "Fractional lease always carries hardware preemption quantum");
            Check (Cell in 3 .. 5, "Only authorised cells dispatched on shared core");
            declare
               Active_On_Core : Natural := 0;
            begin
               for C in Cell_ID loop
                  if RT.Leases (C).Active and then RT.Leases (C).Owner_Core = Frac_Core then
                     Active_On_Core := Active_On_Core + 1;
                  end if;
               end loop;
               Check (Active_On_Core = 1, "Exactly one active lease on shared core (P4)");
            end;
            Runs (Cell) := Runs (Cell) + 1;
            Ex := (Kind => Exit_Timer_Preempt, Arg0 => 0, Arg1 => 0, Arg2 => 0,
                   Fault_GPA => 0, Syndrome => 16#FC00_0000#);
            Now := Now + Quant + 30;
            Commit_Scheduled_Step_Exit (RT, Frac_Core, Cell, Ep, Quant + 30, 40, 10,
                                        Ex, False, Stale, Trapped);
            Check (not Stale and then not Trapped, "Timer preemption exit committed");
         else
            Now := RT.Schedulers (Frac_Core).Next_Replenish_Tick;
         end if;
         Check (Runtime_Well_Formed (RT), "Runtime_Well_Formed after every slice");
      end loop;
      Check (Runs (3) > 0 and then Runs (4) > 0 and then Runs (5) > 0,
             "All non-cooperative cells on shared core make progress (P7)");
      for C in Cell_ID range 3 .. 5 loop
         Check (RT.Schedulers (Frac_Core).Entries (C).Max_Overrun_Ticks <= 30,
                "Runtime: overrun bounded by injected preemption latency");
      end loop;

      --  Stage-2 fault on shared core: only the faulting cell is quarantined.
      loop
         Acquire_Scheduled_Step_Lease (RT, Frac_Core, Now, Can_Run, Cell, Ep, Quant, Inj, R0, R1);
         exit when Can_Run and then Cell = 4;
         if Can_Run then
            Ex := (Kind => Exit_Timer_Preempt, Arg0 => 0, Arg1 => 0, Arg2 => 0,
                   Fault_GPA => 0, Syndrome => 0);
            Commit_Scheduled_Step_Exit (RT, Frac_Core, Cell, Ep, Quant, 0, 0, Ex, False, Stale, Trapped);
            Now := Now + Quant;
         else
            Now := RT.Schedulers (Frac_Core).Next_Replenish_Tick;
         end if;
      end loop;
      Ex := (Kind => Exit_Stage2_Violation, Arg0 => 0, Arg1 => 0, Arg2 => 0,
             Fault_GPA => 16#4140_0000#, Syndrome => 16#9200_004F#);
      Commit_Scheduled_Step_Exit (RT, Frac_Core, 4, Ep, 10, 0, 0, Ex, False, Stale, Trapped);
      Check (Trapped and then RT.H.Cells (4).State = Cell_Faulted
             and then RT.Schedulers (Frac_Core).Entries (4).State = Sched_Faulted,
             "Shared-core Stage-2 fault quarantines only cell 4");
      Check (RT.H.Cells (3).State = Cell_Running and then RT.H.Cells (5).State = Cell_Running
             and then RT.H.Cells (1).State = Cell_Running,
             "Siblings and dedicated cells keep running (P9)");
      Runs := (others => 0);
      for Step in 1 .. 200 loop
         Acquire_Scheduled_Step_Lease (RT, Frac_Core, Now, Can_Run, Cell, Ep, Quant, Inj, R0, R1);
         if Can_Run then
            Check (Cell /= 4, "Faulted cell never dispatched");
            Runs (Cell) := Runs (Cell) + 1;
            Ex := (Kind => Exit_Timer_Preempt, Arg0 => 0, Arg1 => 0, Arg2 => 0,
                   Fault_GPA => 0, Syndrome => 0);
            Commit_Scheduled_Step_Exit (RT, Frac_Core, Cell, Ep, Quant, 0, 0, Ex, False, Stale, Trapped);
            Now := Now + Quant;
         else
            Now := RT.Schedulers (Frac_Core).Next_Replenish_Tick;
         end if;
      end loop;
      Check (Runs (3) > 0 and then Runs (5) > 0, "Siblings progress while cell 4 faulted");

      --  Restart race: cell 5 holds an in-flight lease when signed restart lands.
      loop
         Acquire_Scheduled_Step_Lease (RT, Frac_Core, Now, Can_Run, Cell, Ep, Quant, Inj, R0, R1);
         exit when Can_Run and then Cell = 5;
         if Can_Run then
            Ex := (Kind => Exit_Timer_Preempt, Arg0 => 0, Arg1 => 0, Arg2 => 0,
                   Fault_GPA => 0, Syndrome => 0);
            Commit_Scheduled_Step_Exit (RT, Frac_Core, Cell, Ep, Quant, 0, 0, Ex, False, Stale, Trapped);
            Now := Now + Quant;
         else
            Now := RT.Schedulers (Frac_Core).Next_Replenish_Tick;
         end if;
      end loop;
      declare
         Cmd : constant Byte_Array (1 .. 2) := (Op_Begin_Restart, 5);
      begin
         Sign_Control_Command (Provider_Seed, RT.H.Last_Nonce + 1, Cmd, Buf, Len);
         Authorize_Signed_Control_Frame_Ex
           (RT.H, Buf (1 .. Len), False, Outcome, Tgt, Rel, Sreq, St);
         Check (Outcome = Outcome_Pending_Quiesce_Ack and then not Cell_Execution_Quiesced (RT, 5),
                "Restart authorised while cell 5 in flight on shared core");
      end;
      Ex := (Kind => Exit_Timer_Preempt, Arg0 => 0, Arg1 => 0, Arg2 => 0,
             Fault_GPA => 0, Syndrome => 0);
      Commit_Scheduled_Step_Exit (RT, Frac_Core, 5, Ep, Quant, 0, 0, Ex, False, Stale, Trapped);
      Check (Stale and then Cell_Execution_Quiesced (RT, 5)
             and then RT.Schedulers (Frac_Core).Entries (5).State = Sched_Stopped,
             "In-flight exit after restart dropped as stale; cell stopped in scheduler (P10/P11)");
      for Step in 1 .. 100 loop
         Acquire_Scheduled_Step_Lease (RT, Frac_Core, Now, Can_Run, Cell, Ep, Quant, Inj, R0, R1);
         if Can_Run then
            Check (Cell = 3, "Only running cell 3 dispatched during restart of 5 & fault of 4");
            Ex := (Kind => Exit_Timer_Preempt, Arg0 => 0, Arg1 => 0, Arg2 => 0,
                   Fault_GPA => 0, Syndrome => 0);
            Commit_Scheduled_Step_Exit (RT, Frac_Core, Cell, Ep, Quant, 0, 0, Ex, False, Stale, Trapped);
            Now := Now + Quant;
         else
            Now := RT.Schedulers (Frac_Core).Next_Replenish_Tick;
         end if;
      end loop;
      Check (Runtime_Well_Formed (RT), "Runtime invariant holds after fault + restart race");

      --  Abort path used when hardware readiness check fails.
      Acquire_Scheduled_Step_Lease (RT, Frac_Core, Now, Can_Run, Cell, Ep, Quant, Inj, R0, R1);
      if Can_Run then
         Abort_Active_Lease (RT, Frac_Core, Cell);
         Check (not RT.Leases (Cell).Active and then RT.Schedulers (Frac_Core).Active_Cell = No_Cell,
                "Abort_Active_Lease releases lease and scheduler slot");
      end if;

      --  Full topology reset.
      Reset_Runtime_Topology (RT);
      Check (Runtime_Well_Formed (RT)
             and then RT.H.Cells (1).State = Cell_Unconfigured
             and then not RT.Schedulers (Frac_Core).Configured,
             "Signed topology reset returns to clean unassigned state");
   end;

   Put_Line ("[PASS] All" & Natural'Image (Total_Checks)
             & " fractional scheduler unit, property, model & runtime assertions passed!");
end Test_Fractional_Sched;
