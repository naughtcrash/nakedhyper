--  Deterministic host-side discrete-event model that drives the REAL SPARK
--  NakedHyper_Sched implementation (compiled with -gnata so every Pre/Post,
--  invariant and assertion is executed at runtime). Used by unit/property
--  tests and by the host model benchmark.
--
--  IMPORTANT: this is a MODEL. Guest execution time, preemption latency and
--  context-switch cost are injected parameters, not hardware measurements.
--  Integer ticks only; no floating-point arithmetic in accounting.

with NakedHyper_Types; use NakedHyper_Types;
with NakedHyper_Sched; use NakedHyper_Sched;

package Sched_Sim is

   type Behavior_Kind is
     (Beh_NonCoop,     --  never yields; masks IRQs; only timer preemption ends slice
      Beh_Light,       --  runs Burst ticks per period, then blocks until next period
      Beh_Coop_Yield); --  runs Burst ticks, then voluntarily yields (stays runnable)

   type Cell_Spec is record
      Share : CPU_Share_Units := 0;  --  0 = not admitted
      Beh   : Behavior_Kind   := Beh_NonCoop;
      Burst : Monotonic_Ticks := 0;
   end record;

   type Cell_Spec_Array is array (Cell_ID range <>) of Cell_Spec;

   type Sim_Config is record
      Timer_Hz          : Valid_HW_Timer_Hz := 62_500_000;
      Period_Us         : Sched_Period_Us   := 1_000;
      Reserve           : Reserve_CPU_Share := 5;
      Work_Conserving   : Boolean           := False;
      Periods           : Monotonic_Ticks   := 1_000;
      Preempt_Latency   : Monotonic_Ticks   := 0;   --  guest ticks past timer expiry
      Ctx_Cost          : Monotonic_Ticks   := 0;   --  per world-switch direction
      Sched_Cost        : Monotonic_Ticks   := 0;   --  per scheduling decision
      Fault_Cell_Id     : Opt_Cell_ID       := No_Cell;
      Fault_At_Period   : Monotonic_Ticks   := 0;
      Restart_At_Period : Monotonic_Ticks   := 0;
      Probe_Cell        : Opt_Cell_ID       := No_Cell;  --  latency samples recorded
   end record;

   --  Per-period scheduling latency of Probe_Cell: ticks from the start of each
   --  period (its replenishment / wake-up event) to its first dispatch.
   Max_Probe_Samples : constant := 200_000;
   function Probe_Count return Natural;
   function Probe_Percentile (Permille : Natural) return Long_Long_Integer
     with Pre => Permille <= 1_000;

   type Cell_Result is record
      Admitted          : Boolean         := False;
      Admit_Status      : Status_Code     := Status_OK;
      Quota_Ticks       : Budget_Ticks    := 0;
      Guest_Ticks       : Monotonic_Ticks := 0;
      Slack_Ticks       : Monotonic_Ticks := 0;
      Max_Overrun       : Monotonic_Ticks := 0;
      Dispatches        : Monotonic_Ticks := 0;
      Preempts          : Monotonic_Ticks := 0;
      Throttles         : Monotonic_Ticks := 0;
      Max_Period_Usage  : Monotonic_Ticks := 0;
      Min_Period_Usage  : Monotonic_Ticks := Max_Monotonic_Ticks;
      Min_First_Offset  : Monotonic_Ticks := Max_Monotonic_Ticks;
      Max_First_Offset  : Monotonic_Ticks := 0;
      Periods_Observed  : Monotonic_Ticks := 0;
      Periods_Starved   : Monotonic_Ticks := 0;  --  full periods with zero usage
   end record;

   type Cell_Result_Array is array (Cell_ID range <>) of Cell_Result;

   type Sim_Totals is record
      Final_Now        : Monotonic_Ticks := 0;
      Period_Ticks     : Positive_Budget_Ticks := 1;
      Periods_Done     : Monotonic_Ticks := 0;
      Guest_Ticks      : Monotonic_Ticks := 0;
      Idle_Ticks       : Monotonic_Ticks := 0;
      Hyp_Ticks        : Monotonic_Ticks := 0;
      Switches         : Monotonic_Ticks := 0;
      Phase_Locked     : Boolean         := True;
      Max_Concurrent   : Natural         := 0;   --  max cells in Running state at once
   end record;

   procedure Run
     (Cfg     : Sim_Config;
      Specs   : Cell_Spec_Array;
      Results : out Cell_Result_Array;
      Totals  : out Sim_Totals;
      Final_S : out Core_Scheduler)
   with Pre => Results'First = Specs'First and then Results'Last = Specs'Last;

end Sched_Sim;
