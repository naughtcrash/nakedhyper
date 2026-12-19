pragma SPARK_Mode (On);

with NakedHyper_Types; use NakedHyper_Types;

package NakedHyper_Sched is

   --  ======================================================================
   --  1. Fixed-Point Tick Conversion & Admission Control Arithmetic
   --     (100% Integer / Fixed-Point — Zero Floating-Point Arithmetic!)
   --  ======================================================================

   function Compute_Period_Ticks
     (Period_Us : Sched_Period_Us;
      Timer_Hz  : Valid_HW_Timer_Hz) return Positive_Budget_Ticks
   with
     Global => null,
     Post   => Compute_Period_Ticks'Result >= 100
               and then Compute_Period_Ticks'Result =
                          (Period_Us * Timer_Hz) / 1_000_000;

   function Compute_Share_Ticks
     (Period_Ticks : Positive_Budget_Ticks;
      Share        : CPU_Share_Units) return Budget_Ticks
   with
     Global => null,
     Pre    => Period_Ticks >= 100,
     Post   => Compute_Share_Ticks'Result <= Period_Ticks
               and then Compute_Share_Ticks'Result =
                          (Period_Ticks * Long_Long_Integer (Share)) / Max_CPU_Share_Units
               and then (if Share = 0 then Compute_Share_Ticks'Result = 0
                         else Compute_Share_Ticks'Result >= 1);

   --  ======================================================================
   --  2. Per-Core Bounded Deterministic Temporal Scheduler State
   --  ======================================================================

   type Slice_Exit_Reason is
     (Slice_Timer_Preempt,
      Slice_Cooperative_Yield,
      Slice_Blocked_Wait,
      Slice_Stage2_Or_Trap_Fault,
      Slice_Stopped_Or_Stale);

   type Sched_Cell_Entry is record
      State                 : Sched_Cell_State := Sched_Unregistered;
      Share_Units           : CPU_Share_Units  := 0;
      Quota_Ticks           : Budget_Ticks     := 0;
      Remaining_Ticks       : Budget_Ticks     := 0;
      Consumed_Period_Ticks : Monotonic_Ticks  := 0;
      Total_Guest_Ticks     : Monotonic_Ticks  := 0;
      Total_Slack_Ticks     : Monotonic_Ticks  := 0;
      Max_Overrun_Ticks     : Monotonic_Ticks  := 0;
      Dispatch_Count        : Monotonic_Ticks  := 0;
      Preempt_Count         : Monotonic_Ticks  := 0;
      Throttle_Count        : Monotonic_Ticks  := 0;
   end record;

   Empty_Sched_Entry : constant Sched_Cell_Entry :=
     (State                 => Sched_Unregistered,
      Share_Units           => 0,
      Quota_Ticks           => 0,
      Remaining_Ticks       => 0,
      Consumed_Period_Ticks => 0,
      Total_Guest_Ticks     => 0,
      Total_Slack_Ticks     => 0,
      Max_Overrun_Ticks     => 0,
      Dispatch_Count        => 0,
      Preempt_Count         => 0,
      Throttle_Count        => 0);

   type Sched_Entry_Array is array (Cell_ID) of Sched_Cell_Entry;

   subtype Admitted_Cell_Count is Natural range 0 .. Max_Cells;
   subtype Share_Sum_Range is Natural range 0 .. Max_Cells * Max_CPU_Share_Units;
   subtype Tick_Sum_Range  is Long_Long_Integer
     range 0 .. Long_Long_Integer (Max_Cells) * Max_Period_Ticks;

   --  Inductive prefix sums: Acc_*(0) = 0 and Acc_*(C) = Acc_*(C-1) + Entries(C).*
   --  Uniquely witnesses exact sigma sums across 1..Max_Cells in Why3 LIA!
   type Prefix_Share_Array is array (Opt_Cell_ID) of Share_Sum_Range;
   type Prefix_Tick_Array  is array (Opt_Cell_ID) of Tick_Sum_Range;
   type Prefix_Count_Array is array (Opt_Cell_ID) of Admitted_Cell_Count;

   type Core_Scheduler is record
      Configured             : Boolean               := False;
      Mode                   : Core_Exec_Mode        := Core_Unassigned;
      Work_Conserving        : Boolean               := False;
      Period_Us              : Sched_Period_Us       := 1_000;
      Timer_Hz               : Valid_HW_Timer_Hz     := 1_000_000;
      Period_Ticks           : Positive_Budget_Ticks := 1_000;
      Reserve_Share          : Reserve_CPU_Share     := 0;
      Reserve_Ticks          : Budget_Ticks          := 0;
      Allocated_Share        : CPU_Share_Units       := 0;
      Allocated_Quota_Ticks  : Budget_Ticks          := 0;
      Total_Remaining_Ticks  : Budget_Ticks          := 0;
      Admitted_Count         : Admitted_Cell_Count   := 0;
      RR_Cursor              : Opt_Cell_ID           := No_Cell;
      Active_Cell            : Opt_Cell_ID           := No_Cell;
      Active_On_Slack        : Boolean               := False;
      Active_Quantum_Ticks   : Budget_Ticks          := 0;
      Period_Start_Tick      : Monotonic_Ticks       := 0;
      Next_Replenish_Tick    : Monotonic_Ticks       := 1_000;
      Period_Count           : Monotonic_Ticks       := 0;
      Total_Ctx_Switch_Ticks : Monotonic_Ticks       := 0;
      Total_IRQ_Ticks        : Monotonic_Ticks       := 0;
      Total_Sched_Ticks      : Monotonic_Ticks       := 0;
      Total_Idle_Ticks       : Monotonic_Ticks       := 0;
      Acc_Shares             : Prefix_Share_Array    := (others => 0);
      Acc_Quotas             : Prefix_Tick_Array     := (others => 0);
      Acc_Rem                : Prefix_Tick_Array     := (others => 0);
      Acc_Count              : Prefix_Count_Array    := (others => 0);
      Entries                : Sched_Entry_Array;
   end record;

   Empty_Core_Scheduler : constant Core_Scheduler :=
     (Configured             => False,
      Mode                   => Core_Unassigned,
      Work_Conserving        => False,
      Period_Us              => 1_000,
      Timer_Hz               => 1_000_000,
      Period_Ticks           => 1_000,
      Reserve_Share          => 0,
      Reserve_Ticks          => 0,
      Allocated_Share        => 0,
      Allocated_Quota_Ticks  => 0,
      Total_Remaining_Ticks  => 0,
      Admitted_Count         => 0,
      RR_Cursor              => No_Cell,
      Active_Cell            => No_Cell,
      Active_On_Slack        => False,
      Active_Quantum_Ticks   => 0,
      Period_Start_Tick      => 0,
      Next_Replenish_Tick    => 1_000,
      Period_Count           => 0,
      Total_Ctx_Switch_Ticks => 0,
      Total_IRQ_Ticks        => 0,
      Total_Sched_Ticks      => 0,
      Total_Idle_Ticks       => 0,
      Acc_Shares             => (others => 0),
      Acc_Quotas             => (others => 0),
      Acc_Rem                => (others => 0),
      Acc_Count              => (others => 0),
      Entries                => (others => Empty_Sched_Entry));

   --  ======================================================================
   --  3. Inductive Prefix-Sum & Scheduling Invariants
   --  ======================================================================

   function Prefix_Sums_Consistent (S : Core_Scheduler) return Boolean is
     (S.Acc_Shares (0) = 0
      and then S.Acc_Quotas (0) = 0
      and then S.Acc_Rem (0) = 0
      and then S.Acc_Count (0) = 0
      and then
      (for all C in Cell_ID =>
         S.Acc_Shares (C) <= C * Max_CPU_Share_Units
         and then S.Acc_Shares (C) = S.Acc_Shares (C - 1) + S.Entries (C).Share_Units
         and then S.Acc_Quotas (C) <= Long_Long_Integer (C) * Max_Period_Ticks
         and then S.Acc_Quotas (C) = S.Acc_Quotas (C - 1) + S.Entries (C).Quota_Ticks
         and then S.Acc_Rem (C) <= Long_Long_Integer (C) * Max_Period_Ticks
         and then S.Acc_Rem (C) = S.Acc_Rem (C - 1) + S.Entries (C).Remaining_Ticks
         and then S.Acc_Count (C) <= C
         and then S.Acc_Count (C) = S.Acc_Count (C - 1) +
                    (if S.Entries (C).State /= Sched_Unregistered then 1 else 0))
      and then S.Allocated_Share = S.Acc_Shares (Max_Cells)
      and then S.Allocated_Quota_Ticks = S.Acc_Quotas (Max_Cells)
      and then S.Total_Remaining_Ticks = S.Acc_Rem (Max_Cells)
      and then S.Admitted_Count = S.Acc_Count (Max_Cells));

   function Entry_Well_Formed
     (E         : Sched_Cell_Entry;
      Period_T  : Positive_Budget_Ticks;
      Work_Cons : Boolean) return Boolean
   is
     (if E.State = Sched_Unregistered then
         E.Share_Units = 0
         and then E.Quota_Ticks = 0
         and then E.Remaining_Ticks = 0
         and then E.Consumed_Period_Ticks = 0
      else
         E.Share_Units in Valid_Cell_CPU_Share
         and then E.Quota_Ticks in 1 .. Period_T
         and then E.Remaining_Ticks <= E.Quota_Ticks
         and then (if E.Remaining_Ticks > 0 then
                      E.Consumed_Period_Ticks <= E.Quota_Ticks
                      and then E.Remaining_Ticks + E.Consumed_Period_Ticks = E.Quota_Ticks)
         and then (if E.State = Sched_Runnable then E.Remaining_Ticks > 0)
         and then (if E.State = Sched_Throttled then E.Remaining_Ticks = 0)
         and then (if not Work_Cons and then E.State = Sched_Running then
                      E.Remaining_Ticks > 0));

   function Scheduler_Well_Formed (S : Core_Scheduler) return Boolean is
     (S.Period_Ticks >= 100
      and then S.Reserve_Ticks <= S.Period_Ticks
      and then S.Allocated_Share + S.Reserve_Share <= Max_CPU_Share_Units
      and then S.Allocated_Quota_Ticks + S.Reserve_Ticks <= S.Period_Ticks
      and then S.Total_Remaining_Ticks <= S.Allocated_Quota_Ticks
      and then S.Total_Remaining_Ticks + S.Reserve_Ticks <= S.Period_Ticks
      and then S.Period_Start_Tick <= Max_Monotonic_Ticks - S.Period_Ticks
      and then S.Next_Replenish_Tick = S.Period_Start_Tick + S.Period_Ticks
      and then Prefix_Sums_Consistent (S)
      and then
      (if not S.Configured then
          S.Mode = Core_Unassigned
          and then S.Admitted_Count = 0
          and then S.Allocated_Share = 0
          and then S.Allocated_Quota_Ticks = 0
          and then S.Total_Remaining_Ticks = 0
          and then S.Active_Cell = No_Cell
          and then not S.Active_On_Slack
          and then S.Active_Quantum_Ticks = 0
       else
          S.Mode in Core_Dedicated | Core_Fractional
          and then (if S.Mode = Core_Dedicated then S.Admitted_Count <= 1))
      and then
      (if S.Active_Cell = No_Cell then
          not S.Active_On_Slack
          and then S.Active_Quantum_Ticks = 0
          and then (for all C in Cell_ID => S.Entries (C).State /= Sched_Running)
       else
          S.Configured
          and then S.Entries (S.Active_Cell).State = Sched_Running
          and then S.Active_Quantum_Ticks >= 1
          and then (if S.Active_On_Slack then
                       S.Work_Conserving
                       and then S.Entries (S.Active_Cell).Remaining_Ticks = 0
                    else
                       S.Entries (S.Active_Cell).Remaining_Ticks > 0
                       and then S.Active_Quantum_Ticks <=
                                  S.Entries (S.Active_Cell).Remaining_Ticks)
          and then (for all C in Cell_ID =>
                      (if C /= S.Active_Cell then
                          S.Entries (C).State /= Sched_Running)))
      and then
      (for all C in Cell_ID =>
         Entry_Well_Formed (S.Entries (C), S.Period_Ticks, S.Work_Conserving)));

   --  ======================================================================
   --  4. Initialization, Configuration & Admission Control
   --  ======================================================================

   procedure Init_Core_Scheduler (S : out Core_Scheduler)
   with
     Global => null,
     Post   => Scheduler_Well_Formed (S)
               and then not S.Configured
               and then S.Mode = Core_Unassigned
               and then S.Active_Cell = No_Cell
               and then S.Admitted_Count = 0
               and then (for all C in Cell_ID =>
                           S.Entries (C).State = Sched_Unregistered);

   procedure Configure_Core_Scheduler
     (S               : out Core_Scheduler;
      Mode            : Core_Exec_Mode;
      Period_Us       : Sched_Period_Us;
      Timer_Hz        : Valid_HW_Timer_Hz;
      Reserve_Share   : Reserve_CPU_Share;
      Work_Conserving : Boolean;
      Initial_Tick    : Monotonic_Ticks;
      Status          : out Status_Code)
   with
     Global => null,
     Pre    => Mode in Core_Dedicated | Core_Fractional
               and then Initial_Tick <= Max_Monotonic_Ticks - 2 * Max_Period_Ticks,
     Post   => Scheduler_Well_Formed (S)
               and then Status = Status_OK
               and then S.Configured
               and then S.Mode = Mode
               and then S.Work_Conserving =
                          (if Mode = Core_Fractional then Work_Conserving else False)
               and then S.Reserve_Share =
                          (if Mode = Core_Fractional then Reserve_Share else 0)
               and then S.Admitted_Count = 0
               and then S.Allocated_Share = 0
               and then S.Active_Cell = No_Cell
               and then (for all C in Cell_ID =>
                           S.Entries (C).State = Sched_Unregistered);

   --  Admission Control: Rejects any cell whose fixed-point CPU share + existing
   --  allocations + hypervisor reserve would exceed physical core capacity (100)!
   procedure Admit_Cell
     (S             : in out Core_Scheduler;
      Cell          : Cell_ID;
      Share         : Valid_Cell_CPU_Share;
      Initial_State : Sched_Cell_State;
      Status        : out Status_Code)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Active_Cell = No_Cell
               and then Initial_State in Sched_Stopped | Sched_Runnable,
     Post   => Scheduler_Well_Formed (S)
               and then S.Active_Cell = No_Cell
               and then S.Mode = S'Old.Mode
               and then S.Work_Conserving = S'Old.Work_Conserving
               and then S.Period_Ticks = S'Old.Period_Ticks
               and then S.Reserve_Share = S'Old.Reserve_Share
               and then S.Reserve_Ticks = S'Old.Reserve_Ticks
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               S.Entries (Other) = S'Old.Entries (Other)))
               and then
               (if S'Old.Entries (Cell).State /= Sched_Unregistered
                   or else (S'Old.Mode = Core_Dedicated and then S'Old.Admitted_Count >= 1)
                then
                   Status = Status_Resource_Busy
                   and then S = S'Old
                elsif S'Old.Allocated_Share + Share + S'Old.Reserve_Share > Max_CPU_Share_Units
                   or else S'Old.Allocated_Quota_Ticks +
                             Compute_Share_Ticks (S'Old.Period_Ticks, Share) +
                             S'Old.Reserve_Ticks > S'Old.Period_Ticks
                then
                   Status = Status_Out_Of_Capacity
                   and then S = S'Old
                else
                   Status = Status_OK
                   and then S.Admitted_Count = S'Old.Admitted_Count + 1
                   and then S.Allocated_Share = S'Old.Allocated_Share + Share
                   and then S.Entries (Cell).State = Initial_State
                   and then S.Entries (Cell).Share_Units = Share
                   and then S.Entries (Cell).Quota_Ticks =
                              Compute_Share_Ticks (S'Old.Period_Ticks, Share)
                   and then S.Entries (Cell).Remaining_Ticks =
                              S.Entries (Cell).Quota_Ticks
                   and then S.Entries (Cell).Consumed_Period_Ticks = 0);

   --  ======================================================================
   --  5. Periodic Replenishment, Deterministic Dispatch & Slice Accounting
   --  ======================================================================

   procedure Replenish_If_Due
     (S           : in out Core_Scheduler;
      Now_Tick    : Monotonic_Ticks;
      Replenished : out Boolean)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Active_Cell = No_Cell
               and then Now_Tick <= Max_Monotonic_Ticks - 2 * Max_Period_Ticks,
     Post   => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Mode = S'Old.Mode
               and then S.Work_Conserving = S'Old.Work_Conserving
               and then S.Period_Ticks = S'Old.Period_Ticks
               and then S.Reserve_Share = S'Old.Reserve_Share
               and then S.Reserve_Ticks = S'Old.Reserve_Ticks
               and then S.Allocated_Share = S'Old.Allocated_Share
               and then S.Allocated_Quota_Ticks = S'Old.Allocated_Quota_Ticks
               and then S.Admitted_Count = S'Old.Admitted_Count
               and then S.Active_Cell = No_Cell
               and then
               (if Now_Tick < S'Old.Next_Replenish_Tick then
                   not Replenished
                   and then S = S'Old
                else
                   Replenished
                   and then S.Period_Start_Tick <= Now_Tick
                   and then Now_Tick < S.Next_Replenish_Tick
                   and then S.Total_Remaining_Ticks = S.Allocated_Quota_Ticks
                   and then (for all C in Cell_ID =>
                               S.Entries (C).Share_Units = S'Old.Entries (C).Share_Units
                               and then S.Entries (C).Quota_Ticks = S'Old.Entries (C).Quota_Ticks
                               and then S.Entries (C).Remaining_Ticks = S.Entries (C).Quota_Ticks
                               and then S.Entries (C).Consumed_Period_Ticks = 0
                               and then (if S'Old.Entries (C).State = Sched_Throttled then
                                            S.Entries (C).State = Sched_Runnable
                                         else
                                            S.Entries (C).State = S'Old.Entries (C).State)));

   procedure Dispatch_Next_Cell
     (S             : in out Core_Scheduler;
      Now_Tick      : Monotonic_Ticks;
      Selected_Cell : out Opt_Cell_ID;
      Quantum_Ticks : out Budget_Ticks)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Active_Cell = No_Cell,
     Post   => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Mode = S'Old.Mode
               and then S.Work_Conserving = S'Old.Work_Conserving
               and then S.Period_Ticks = S'Old.Period_Ticks
               and then S.Reserve_Share = S'Old.Reserve_Share
               and then S.Reserve_Ticks = S'Old.Reserve_Ticks
               and then S.Allocated_Share = S'Old.Allocated_Share
               and then S.Allocated_Quota_Ticks = S'Old.Allocated_Quota_Ticks
               and then S.Total_Remaining_Ticks = S'Old.Total_Remaining_Ticks
               and then S.Admitted_Count = S'Old.Admitted_Count
               and then S.Active_Cell = Selected_Cell
               and then (for all C in Cell_ID =>
                           S.Entries (C).Remaining_Ticks = S'Old.Entries (C).Remaining_Ticks
                           and then S.Entries (C).Quota_Ticks = S'Old.Entries (C).Quota_Ticks
                           and then S.Entries (C).Share_Units = S'Old.Entries (C).Share_Units)
               and then
               (if Selected_Cell = No_Cell then
                   Quantum_Ticks = 0
                   and then (for all C in Cell_ID =>
                               S'Old.Entries (C).State /= Sched_Runnable)
                else
                   Quantum_Ticks = S.Active_Quantum_Ticks
                   and then Quantum_Ticks >= 1
                   and then S.Entries (Selected_Cell).State = Sched_Running
                   and then (for all Other in Cell_ID =>
                               (if Other /= Selected_Cell then
                                   S.Entries (Other) = S'Old.Entries (Other)))
                   and then (if not S.Active_On_Slack then
                                S'Old.Entries (Selected_Cell).State = Sched_Runnable
                                and then S'Old.Entries (Selected_Cell).Remaining_Ticks > 0
                                and then Quantum_Ticks <=
                                           S'Old.Entries (Selected_Cell).Remaining_Ticks
                             else
                                S.Work_Conserving
                                and then S'Old.Entries (Selected_Cell).State = Sched_Throttled
                                and then (for all C in Cell_ID =>
                                            S'Old.Entries (C).State /= Sched_Runnable)));

   procedure Commit_Executed_Slice
     (S                    : in out Core_Scheduler;
      Cell                 : Cell_ID;
      Elapsed_Guest_Ticks  : Monotonic_Ticks;
      Ctx_Switch_Ticks     : Monotonic_Ticks;
      Sched_Overhead_Ticks : Monotonic_Ticks;
      Reason               : Slice_Exit_Reason)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Active_Cell = Cell
               and then S.Entries (Cell).State = Sched_Running,
     Post   => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Mode = S'Old.Mode
               and then S.Work_Conserving = S'Old.Work_Conserving
               and then S.Period_Ticks = S'Old.Period_Ticks
               and then S.Reserve_Share = S'Old.Reserve_Share
               and then S.Reserve_Ticks = S'Old.Reserve_Ticks
               and then S.Allocated_Share = S'Old.Allocated_Share
               and then S.Allocated_Quota_Ticks = S'Old.Allocated_Quota_Ticks
               and then S.Admitted_Count = S'Old.Admitted_Count
               and then S.Active_Cell = No_Cell
               and then not S.Active_On_Slack
               and then S.Active_Quantum_Ticks = 0
               and then S.Total_Remaining_Ticks <= S'Old.Total_Remaining_Ticks
               and then S.Entries (Cell).Remaining_Ticks <=
                          S'Old.Entries (Cell).Remaining_Ticks
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               S.Entries (Other) = S'Old.Entries (Other)))
               and then
               (if Reason = Slice_Stage2_Or_Trap_Fault then
                   S.Entries (Cell).State = Sched_Faulted
                elsif Reason = Slice_Stopped_Or_Stale then
                   S.Entries (Cell).State = Sched_Stopped
                elsif Reason = Slice_Blocked_Wait then
                   S.Entries (Cell).State = Sched_Blocked
                elsif S.Entries (Cell).Remaining_Ticks = 0 then
                   S.Entries (Cell).State = Sched_Throttled
                else
                   S.Entries (Cell).State = Sched_Runnable)
               and then
               (if not S'Old.Active_On_Slack
                   and then Elapsed_Guest_Ticks <=
                              Max_Monotonic_Ticks - S'Old.Entries (Cell).Consumed_Period_Ticks
                then
                   S.Entries (Cell).Consumed_Period_Ticks =
                     S'Old.Entries (Cell).Consumed_Period_Ticks + Elapsed_Guest_Ticks);

   procedure Account_Idle_Ticks
     (S          : in out Core_Scheduler;
      Idle_Ticks : Monotonic_Ticks)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S),
     Post   => Scheduler_Well_Formed (S)
               and then S.Configured = S'Old.Configured
               and then S.Mode = S'Old.Mode
               and then S.Active_Cell = S'Old.Active_Cell
               and then S.Entries = S'Old.Entries;

   --  ======================================================================
   --  6. Lifecycle Coupling Transitions (Activate, Stop, Fault, Block, Wake)
   --  ======================================================================

   procedure Activate_Cell
     (S    : in out Core_Scheduler;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Active_Cell /= Cell
               and then S.Entries (Cell).State /= Sched_Unregistered,
     Post   => Scheduler_Well_Formed (S)
               and then S.Mode = S'Old.Mode
               and then S.Active_Cell = S'Old.Active_Cell
               and then S.Total_Remaining_Ticks = S'Old.Total_Remaining_Ticks
               and then S.Entries (Cell).Remaining_Ticks =
                          S'Old.Entries (Cell).Remaining_Ticks
               and then S.Entries (Cell).State =
                          (if S.Entries (Cell).Remaining_Ticks > 0
                           then Sched_Runnable else Sched_Throttled)
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               S.Entries (Other) = S'Old.Entries (Other)));

   procedure Stop_Cell
     (S    : in out Core_Scheduler;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Active_Cell /= Cell
               and then S.Entries (Cell).State /= Sched_Unregistered,
     Post   => Scheduler_Well_Formed (S)
               and then S.Mode = S'Old.Mode
               and then S.Active_Cell = S'Old.Active_Cell
               and then S.Total_Remaining_Ticks = S'Old.Total_Remaining_Ticks
               and then S.Entries (Cell).State = Sched_Stopped
               and then S.Entries (Cell).Remaining_Ticks =
                          S'Old.Entries (Cell).Remaining_Ticks
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               S.Entries (Other) = S'Old.Entries (Other)));

   procedure Fault_Cell
     (S    : in out Core_Scheduler;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Active_Cell /= Cell
               and then S.Entries (Cell).State /= Sched_Unregistered,
     Post   => Scheduler_Well_Formed (S)
               and then S.Mode = S'Old.Mode
               and then S.Active_Cell = S'Old.Active_Cell
               and then S.Total_Remaining_Ticks = S'Old.Total_Remaining_Ticks
               and then S.Entries (Cell).State = Sched_Faulted
               and then S.Entries (Cell).Remaining_Ticks =
                          S'Old.Entries (Cell).Remaining_Ticks
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               S.Entries (Other) = S'Old.Entries (Other)));

   procedure Wake_Blocked_Cell
     (S    : in out Core_Scheduler;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Active_Cell /= Cell,
     Post   => Scheduler_Well_Formed (S)
               and then S.Mode = S'Old.Mode
               and then S.Active_Cell = S'Old.Active_Cell
               and then S.Total_Remaining_Ticks = S'Old.Total_Remaining_Ticks
               and then S.Entries (Cell).Remaining_Ticks =
                          S'Old.Entries (Cell).Remaining_Ticks
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               S.Entries (Other) = S'Old.Entries (Other)))
               and then (if S'Old.Entries (Cell).State = Sched_Blocked then
                            S.Entries (Cell).State =
                              (if S.Entries (Cell).Remaining_Ticks > 0
                               then Sched_Runnable else Sched_Throttled)
                         else
                            S.Entries (Cell) = S'Old.Entries (Cell));

   --  ======================================================================
   --  7. Ghost Formal Verification Theorems (Properties P1, P2, P3, P4, P8)
   --  ======================================================================

   --  Property P1: CPU-Budget Conservation
   procedure Theorem_Budget_Conservation (S : Core_Scheduler)
   with
     Ghost,
     Global => null,
     Pre    => Scheduler_Well_Formed (S),
     Post   => S.Acc_Shares (Max_Cells) + S.Reserve_Share <= Max_CPU_Share_Units
               and then S.Acc_Quotas (Max_Cells) + S.Reserve_Ticks <= S.Period_Ticks
               and then S.Acc_Rem (Max_Cells) <= S.Acc_Quotas (Max_Cells)
               and then S.Acc_Rem (Max_Cells) + S.Reserve_Ticks <= S.Period_Ticks;

   --  Property P2 & Strict Mode Guarantee: Unused CPU Never Inflates Any Cell's Budget
   procedure Theorem_Strict_Mode_Isolation
     (S    : Core_Scheduler;
      Cell : Cell_ID)
   with
     Ghost,
     Global => null,
     Pre    => Scheduler_Well_Formed (S) and then not S.Work_Conserving,
     Post   => not S.Active_On_Slack
               and then S.Entries (Cell).Remaining_Ticks <= S.Entries (Cell).Quota_Ticks
               and then (if S.Entries (Cell).State in Sched_Runnable | Sched_Running then
                            S.Entries (Cell).Remaining_Ticks > 0);

   --  Property P3: Bounded Period Budget Overrun
   procedure Theorem_Bounded_Period_Overrun
     (S_Before                  : Core_Scheduler;
      S_After                   : Core_Scheduler;
      Cell                      : Cell_ID;
      Elapsed_Guest_Ticks       : Monotonic_Ticks;
      Max_Preempt_Latency_Ticks : Budget_Ticks)
   with
     Ghost,
     Global => null,
     Pre    => Scheduler_Well_Formed (S_Before)
               and then Scheduler_Well_Formed (S_After)
               and then S_Before.Configured
               and then S_Before.Active_Cell = Cell
               and then not S_Before.Active_On_Slack
               and then Elapsed_Guest_Ticks <=
                          S_Before.Active_Quantum_Ticks + Max_Preempt_Latency_Ticks
               and then S_After.Entries (Cell).Quota_Ticks =
                          S_Before.Entries (Cell).Quota_Ticks
               and then S_After.Entries (Cell).Consumed_Period_Ticks =
                          S_Before.Entries (Cell).Consumed_Period_Ticks + Elapsed_Guest_Ticks
               and then S_After.Entries (Cell).Remaining_Ticks =
                          (if Elapsed_Guest_Ticks >= S_Before.Entries (Cell).Remaining_Ticks
                           then 0
                           else S_Before.Entries (Cell).Remaining_Ticks - Elapsed_Guest_Ticks),
     Post   => S_After.Entries (Cell).Consumed_Period_Ticks <=
                 S_After.Entries (Cell).Quota_Ticks + Max_Preempt_Latency_Ticks
               and then (if S_After.Entries (Cell).Consumed_Period_Ticks >=
                              S_After.Entries (Cell).Quota_Ticks
                         then
                            S_After.Entries (Cell).Remaining_Ticks = 0
                            and then S_After.Entries (Cell).State /= Sched_Runnable);

   --  Property P4: No Simultaneous Execution of Multiple Cells on a Single Core
   procedure Theorem_Mutual_Exclusion_On_Core
     (S      : Core_Scheduler;
      Cell_A : Cell_ID;
      Cell_B : Cell_ID)
   with
     Ghost,
     Global => null,
     Pre    => Scheduler_Well_Formed (S) and then Cell_A /= Cell_B,
     Post   => not (S.Entries (Cell_A).State = Sched_Running
                    and then S.Entries (Cell_B).State = Sched_Running);

   --  Property P8: Bounded Dispatch Window within One Scheduling Period
   procedure Theorem_Bounded_Dispatch_Window
     (S              : Core_Scheduler;
      Cell           : Cell_ID;
      Total_Overhead : Budget_Ticks)
   with
     Ghost,
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Entries (Cell).State /= Sched_Unregistered
               and then Total_Overhead <= S.Reserve_Ticks,
     Post   => S.Entries (Cell).Quota_Ticks <= S.Allocated_Quota_Ticks
               and then (S.Allocated_Quota_Ticks - S.Entries (Cell).Quota_Ticks) +
                          Total_Overhead <=
                        S.Period_Ticks - S.Entries (Cell).Quota_Ticks;

end NakedHyper_Sched;
