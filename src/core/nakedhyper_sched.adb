pragma SPARK_Mode (On);

package body NakedHyper_Sched is

   function Sat_Add_Ticks (A, B : Monotonic_Ticks) return Monotonic_Ticks is
     (if A <= Max_Monotonic_Ticks - B then A + B else Max_Monotonic_Ticks);

   --  ======================================================================
   --  1. Fixed-Point Tick Conversion
   --  ======================================================================

   function Compute_Period_Ticks
     (Period_Us : Sched_Period_Us;
      Timer_Hz  : Valid_HW_Timer_Hz) return Positive_Budget_Ticks
   is
      Prod : constant Long_Long_Integer := Period_Us * Timer_Hz;
   begin
      return Positive_Budget_Ticks (Prod / 1_000_000);
   end Compute_Period_Ticks;

   function Compute_Share_Ticks
     (Period_Ticks : Positive_Budget_Ticks;
      Share        : CPU_Share_Units) return Budget_Ticks
   is
      Prod : constant Long_Long_Integer :=
        Period_Ticks * Long_Long_Integer (Share);
   begin
      pragma Assert (Prod <= Period_Ticks * Max_CPU_Share_Units);
      return Budget_Ticks (Prod / Max_CPU_Share_Units);
   end Compute_Share_Ticks;

   --  ======================================================================
   --  2. Initialization, Configuration & Admission Control
   --  ======================================================================

   procedure Init_Core_Scheduler (S : out Core_Scheduler) is
   begin
      S := Empty_Core_Scheduler;
   end Init_Core_Scheduler;

   procedure Configure_Core_Scheduler
     (S               : out Core_Scheduler;
      Mode            : Core_Exec_Mode;
      Period_Us       : Sched_Period_Us;
      Timer_Hz        : Valid_HW_Timer_Hz;
      Reserve_Share   : Reserve_CPU_Share;
      Work_Conserving : Boolean;
      Initial_Tick    : Monotonic_Ticks;
      Status          : out Status_Code)
   is
      Eff_Reserve : constant Reserve_CPU_Share :=
        (if Mode = Core_Fractional then Reserve_Share else 0);
      Eff_WC      : constant Boolean :=
        (if Mode = Core_Fractional then Work_Conserving else False);
      P_Ticks     : constant Positive_Budget_Ticks :=
        Compute_Period_Ticks (Period_Us, Timer_Hz);
      R_Ticks     : constant Budget_Ticks :=
        Compute_Share_Ticks (P_Ticks, Eff_Reserve);
   begin
      S :=
        (Configured             => True,
         Mode                   => Mode,
         Work_Conserving        => Eff_WC,
         Period_Us              => Period_Us,
         Timer_Hz               => Timer_Hz,
         Period_Ticks           => P_Ticks,
         Reserve_Share          => Eff_Reserve,
         Reserve_Ticks          => R_Ticks,
         Allocated_Share        => 0,
         Allocated_Quota_Ticks  => 0,
         Total_Remaining_Ticks  => 0,
         Admitted_Count         => 0,
         RR_Cursor              => No_Cell,
         Active_Cell            => No_Cell,
         Active_On_Slack        => False,
         Active_Quantum_Ticks   => 0,
         Period_Start_Tick      => Initial_Tick,
         Next_Replenish_Tick    => Initial_Tick + P_Ticks,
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
      Status := Status_OK;
   end Configure_Core_Scheduler;

   procedure Admit_Cell
     (S             : in out Core_Scheduler;
      Cell          : Cell_ID;
      Share         : Valid_Cell_CPU_Share;
      Initial_State : Sched_Cell_State;
      Status        : out Status_Code)
   is
      Orig_Shares : constant Prefix_Share_Array := S.Acc_Shares with Ghost;
      Orig_Quotas : constant Prefix_Tick_Array  := S.Acc_Quotas with Ghost;
      Orig_Rem    : constant Prefix_Tick_Array  := S.Acc_Rem    with Ghost;
      Orig_Count  : constant Prefix_Count_Array := S.Acc_Count  with Ghost;
      Q_Ticks     : constant Budget_Ticks :=
        Compute_Share_Ticks (S.Period_Ticks, Share);
   begin
      if S.Entries (Cell).State /= Sched_Unregistered
        or else (S.Mode = Core_Dedicated and then S.Admitted_Count >= 1)
      then
         Status := Status_Resource_Busy;
         return;
      end if;

      if S.Allocated_Share + Share + S.Reserve_Share > Max_CPU_Share_Units
        or else S.Allocated_Quota_Ticks + Q_Ticks + S.Reserve_Ticks > S.Period_Ticks
      then
         Status := Status_Out_Of_Capacity;
         return;
      end if;

      S.Entries (Cell) :=
        (State                 => Initial_State,
         Share_Units           => Share,
         Quota_Ticks           => Q_Ticks,
         Remaining_Ticks       => Q_Ticks,
         Consumed_Period_Ticks => 0,
         Total_Guest_Ticks     => 0,
         Total_Slack_Ticks     => 0,
         Max_Overrun_Ticks     => 0,
         Dispatch_Count        => 0,
         Preempt_Count         => 0,
         Throttle_Count        => 0);

      for K in Cell_ID range Cell .. Max_Cells loop
         S.Acc_Shares (K) := S.Acc_Shares (K - 1) + S.Entries (K).Share_Units;
         S.Acc_Quotas (K) := S.Acc_Quotas (K - 1) + S.Entries (K).Quota_Ticks;
         S.Acc_Rem (K)    := S.Acc_Rem (K - 1) + S.Entries (K).Remaining_Ticks;
         S.Acc_Count (K)  := S.Acc_Count (K - 1) +
           (if S.Entries (K).State /= Sched_Unregistered then 1 else 0);

         pragma Loop_Invariant (S.Acc_Shares (0) = 0 and then S.Acc_Quotas (0) = 0);
         pragma Loop_Invariant (S.Acc_Rem (0) = 0 and then S.Acc_Count (0) = 0);
         pragma Loop_Invariant
           (for all J in 1 .. K =>
              S.Acc_Shares (J) <= J * Max_CPU_Share_Units
              and then S.Acc_Shares (J) = S.Acc_Shares (J - 1) + S.Entries (J).Share_Units
              and then S.Acc_Quotas (J) <= Long_Long_Integer (J) * Max_Period_Ticks
              and then S.Acc_Quotas (J) = S.Acc_Quotas (J - 1) + S.Entries (J).Quota_Ticks
              and then S.Acc_Rem (J) <= Long_Long_Integer (J) * Max_Period_Ticks
              and then S.Acc_Rem (J) = S.Acc_Rem (J - 1) + S.Entries (J).Remaining_Ticks
              and then S.Acc_Count (J) <= J
              and then S.Acc_Count (J) = S.Acc_Count (J - 1) +
                         (if S.Entries (J).State /= Sched_Unregistered then 1 else 0)
              and then (if J >= Cell then
                           S.Acc_Shares (J) = Orig_Shares (J) + Share
                           and then S.Acc_Quotas (J) = Orig_Quotas (J) + Q_Ticks
                           and then S.Acc_Rem (J) = Orig_Rem (J) + Q_Ticks
                           and then S.Acc_Count (J) = Orig_Count (J) + 1));
         pragma Loop_Invariant
           (for all J in Opt_Cell_ID =>
              (if J < Cell or else J > K then
                  S.Acc_Shares (J) = Orig_Shares (J)
                  and then S.Acc_Quotas (J) = Orig_Quotas (J)
                  and then S.Acc_Rem (J) = Orig_Rem (J)
                  and then S.Acc_Count (J) = Orig_Count (J)));
      end loop;

      S.Admitted_Count        := S.Admitted_Count + 1;
      S.Allocated_Share       := S.Allocated_Share + Share;
      S.Allocated_Quota_Ticks := S.Allocated_Quota_Ticks + Q_Ticks;
      S.Total_Remaining_Ticks := S.Total_Remaining_Ticks + Q_Ticks;
      Status                  := Status_OK;
   end Admit_Cell;

   --  ======================================================================
   --  3. Phase-Locked Periodic Replenishment, Dispatch & Accounting
   --  ======================================================================

   procedure Replenish_If_Due
     (S           : in out Core_Scheduler;
      Now_Tick    : Monotonic_Ticks;
      Replenished : out Boolean)
   is
      Old_Entries : constant Sched_Entry_Array := S.Entries with Ghost;
      Elapsed     : Monotonic_Ticks;
      Rem_Ticks   : Budget_Ticks;
      New_Start   : Monotonic_Ticks;
   begin
      if Now_Tick < S.Next_Replenish_Tick then
         Replenished := False;
         return;
      end if;

      Elapsed               := Now_Tick - S.Period_Start_Tick;
      Rem_Ticks             := Budget_Ticks (Elapsed mod S.Period_Ticks);
      New_Start             := Now_Tick - Rem_Ticks;
      S.Period_Start_Tick   := New_Start;
      S.Next_Replenish_Tick := New_Start + S.Period_Ticks;
      S.Period_Count        := Sat_Add_Ticks (S.Period_Count, Elapsed / S.Period_Ticks);
      S.Acc_Rem (0)         := 0;

      for C in Cell_ID loop
         if S.Entries (C).State /= Sched_Unregistered then
            S.Entries (C).Remaining_Ticks       := S.Entries (C).Quota_Ticks;
            S.Entries (C).Consumed_Period_Ticks := 0;
            if S.Entries (C).State = Sched_Throttled then
               S.Entries (C).State := Sched_Runnable;
            end if;
         end if;
         S.Acc_Rem (C) := S.Acc_Quotas (C);

         pragma Loop_Invariant (S.Acc_Rem (0) = 0);
         pragma Loop_Invariant
           (for all K in 1 .. C =>
              Entry_Well_Formed (S.Entries (K), S.Period_Ticks, S.Work_Conserving)
              and then S.Entries (K).State /= Sched_Running
              and then S.Entries (K).Share_Units = Old_Entries (K).Share_Units
              and then S.Entries (K).Quota_Ticks = Old_Entries (K).Quota_Ticks
              and then S.Entries (K).Remaining_Ticks = S.Entries (K).Quota_Ticks
              and then S.Entries (K).Consumed_Period_Ticks = 0
              and then S.Acc_Rem (K) = S.Acc_Quotas (K)
              and then S.Acc_Rem (K) <= Long_Long_Integer (K) * Max_Period_Ticks
              and then S.Acc_Rem (K) = S.Acc_Rem (K - 1) + S.Entries (K).Remaining_Ticks
              and then (if Old_Entries (K).State = Sched_Throttled then
                           S.Entries (K).State = Sched_Runnable
                        else
                           S.Entries (K).State = Old_Entries (K).State));
         pragma Loop_Invariant
           (for all K in Cell_ID =>
              (if K > C then S.Entries (K) = Old_Entries (K)));
      end loop;

      S.Total_Remaining_Ticks := S.Allocated_Quota_Ticks;
      Replenished             := True;
   end Replenish_If_Due;

   procedure Dispatch_Next_Cell
     (S             : in out Core_Scheduler;
      Now_Tick      : Monotonic_Ticks;
      Selected_Cell : out Opt_Cell_ID;
      Quantum_Ticks : out Budget_Ticks)
   is
      Old_Entries : constant Sched_Entry_Array := S.Entries with Ghost;
      Cursor      : constant Opt_Cell_ID       := S.RR_Cursor;
      Found       : Opt_Cell_ID                := No_Cell;
      Slack_Cap   : Budget_Ticks;
   begin
      Selected_Cell := No_Cell;
      Quantum_Ticks := 0;

      if Cursor < Max_Cells then
         for C in Cell_ID range Cursor + 1 .. Max_Cells loop
            if S.Entries (C).State = Sched_Runnable then
               Found := C;
               exit;
            end if;
            pragma Loop_Invariant (Found = No_Cell);
            pragma Loop_Invariant
              (for all K in Cell_ID range Cursor + 1 .. C =>
                 S.Entries (K).State /= Sched_Runnable);
         end loop;
      end if;

      if Found = No_Cell and then Cursor >= 1 then
         for C in Cell_ID range 1 .. Cursor loop
            if S.Entries (C).State = Sched_Runnable then
               Found := C;
               exit;
            end if;
            pragma Loop_Invariant (Found = No_Cell);
            pragma Loop_Invariant
              (for all K in Cell_ID range 1 .. C =>
                 S.Entries (K).State /= Sched_Runnable);
            pragma Loop_Invariant
              (for all K in Cell_ID =>
                 (if K > Cursor then S.Entries (K).State /= Sched_Runnable));
         end loop;
      end if;

      if Found /= No_Cell then
         declare
            Rem_B : constant Positive_Budget_Ticks := S.Entries (Found).Remaining_Ticks;
            Q_Arm : Budget_Ticks := Rem_B;
         begin
            if Now_Tick < S.Next_Replenish_Tick
              and then S.Next_Replenish_Tick - Now_Tick < Q_Arm
              and then S.Next_Replenish_Tick - Now_Tick >= 1
            then
               Q_Arm := Budget_Ticks (S.Next_Replenish_Tick - Now_Tick);
            end if;

            S.Entries (Found).State          := Sched_Running;
            S.Entries (Found).Dispatch_Count :=
              Sat_Add_Ticks (S.Entries (Found).Dispatch_Count, 1);
            S.RR_Cursor                      := Found;
            S.Active_Cell                    := Found;
            S.Active_On_Slack                := False;
            S.Active_Quantum_Ticks           := Q_Arm;
            Selected_Cell                    := Found;
            Quantum_Ticks                    := Q_Arm;
            return;
         end;
      end if;

      pragma Assert (for all C in Cell_ID => Old_Entries (C).State /= Sched_Runnable);

      if S.Work_Conserving
        and then Now_Tick < S.Next_Replenish_Tick
        and then S.Next_Replenish_Tick - Now_Tick > S.Reserve_Ticks
      then
         if Cursor < Max_Cells then
            for C in Cell_ID range Cursor + 1 .. Max_Cells loop
               if S.Entries (C).State = Sched_Throttled then
                  Found := C;
                  exit;
               end if;
               pragma Loop_Invariant (Found = No_Cell);
            end loop;
         end if;

         if Found = No_Cell and then Cursor >= 1 then
            for C in Cell_ID range 1 .. Cursor loop
               if S.Entries (C).State = Sched_Throttled then
                  Found := C;
                  exit;
               end if;
               pragma Loop_Invariant (Found = No_Cell);
            end loop;
         end if;

         if Found /= No_Cell then
            declare
               Unreserved_Rem : constant Monotonic_Ticks :=
                 (S.Next_Replenish_Tick - Now_Tick) - S.Reserve_Ticks;
               Default_Slack  : constant Positive_Budget_Ticks :=
                 (if S.Period_Ticks / 10 >= 1 then S.Period_Ticks / 10 else 1);
            begin
               Slack_Cap :=
                 (if Unreserved_Rem < Default_Slack
                  then Budget_Ticks (Unreserved_Rem)
                  else Default_Slack);

               S.Entries (Found).State          := Sched_Running;
               S.Entries (Found).Dispatch_Count :=
                 Sat_Add_Ticks (S.Entries (Found).Dispatch_Count, 1);
               S.RR_Cursor                      := Found;
               S.Active_Cell                    := Found;
               S.Active_On_Slack                := True;
               S.Active_Quantum_Ticks           := Slack_Cap;
               Selected_Cell                    := Found;
               Quantum_Ticks                    := Slack_Cap;
               return;
            end;
         end if;
      end if;
   end Dispatch_Next_Cell;

   procedure Commit_Executed_Slice
     (S                    : in out Core_Scheduler;
      Cell                 : Cell_ID;
      Elapsed_Guest_Ticks  : Monotonic_Ticks;
      Ctx_Switch_Ticks     : Monotonic_Ticks;
      Sched_Overhead_Ticks : Monotonic_Ticks;
      Reason               : Slice_Exit_Reason)
   is
      Orig_Rem  : constant Prefix_Tick_Array := S.Acc_Rem with Ghost;
      Was_Slack : constant Boolean           := S.Active_On_Slack;
      Old_Rem   : constant Budget_Ticks      := S.Entries (Cell).Remaining_Ticks;
      New_Rem   : Budget_Ticks;
      Deducted  : Budget_Ticks;
      New_Cons  : Monotonic_Ticks;
      Overrun   : Monotonic_Ticks;
   begin
      S.Active_Cell            := No_Cell;
      S.Active_On_Slack        := False;
      S.Active_Quantum_Ticks   := 0;
      S.Total_Ctx_Switch_Ticks := Sat_Add_Ticks (S.Total_Ctx_Switch_Ticks, Ctx_Switch_Ticks);
      S.Total_Sched_Ticks      := Sat_Add_Ticks (S.Total_Sched_Ticks, Sched_Overhead_Ticks);

      if Reason = Slice_Timer_Preempt then
         S.Total_IRQ_Ticks              := Sat_Add_Ticks (S.Total_IRQ_Ticks, Ctx_Switch_Ticks);
         S.Entries (Cell).Preempt_Count :=
           Sat_Add_Ticks (S.Entries (Cell).Preempt_Count, 1);
      end if;

      S.Entries (Cell).Total_Guest_Ticks :=
        Sat_Add_Ticks (S.Entries (Cell).Total_Guest_Ticks, Elapsed_Guest_Ticks);

      if Was_Slack then
         New_Rem  := 0;
         Deducted := 0;
         S.Entries (Cell).Total_Slack_Ticks :=
           Sat_Add_Ticks (S.Entries (Cell).Total_Slack_Ticks, Elapsed_Guest_Ticks);
      else
         if Elapsed_Guest_Ticks < Old_Rem then
            Deducted := Budget_Ticks (Elapsed_Guest_Ticks);
            New_Rem  := Old_Rem - Deducted;
            New_Cons := S.Entries (Cell).Consumed_Period_Ticks + Elapsed_Guest_Ticks;
         else
            Deducted := Old_Rem;
            New_Rem  := 0;
            New_Cons :=
              Sat_Add_Ticks (S.Entries (Cell).Consumed_Period_Ticks, Elapsed_Guest_Ticks);
            S.Entries (Cell).Throttle_Count :=
              Sat_Add_Ticks (S.Entries (Cell).Throttle_Count, 1);
         end if;

         S.Entries (Cell).Remaining_Ticks       := New_Rem;
         S.Entries (Cell).Consumed_Period_Ticks := New_Cons;

         if New_Cons > S.Entries (Cell).Quota_Ticks then
            Overrun := New_Cons - S.Entries (Cell).Quota_Ticks;
            if Overrun > S.Entries (Cell).Max_Overrun_Ticks then
               S.Entries (Cell).Max_Overrun_Ticks := Overrun;
            end if;
         end if;
      end if;

      if Reason = Slice_Stage2_Or_Trap_Fault then
         S.Entries (Cell).State := Sched_Faulted;
      elsif Reason = Slice_Stopped_Or_Stale then
         S.Entries (Cell).State := Sched_Stopped;
      elsif Reason = Slice_Blocked_Wait then
         S.Entries (Cell).State := Sched_Blocked;
      elsif New_Rem = 0 then
         S.Entries (Cell).State := Sched_Throttled;
      else
         S.Entries (Cell).State := Sched_Runnable;
      end if;

      if Deducted > 0 then
         for K in Cell_ID range Cell .. Max_Cells loop
            S.Acc_Rem (K) := S.Acc_Rem (K - 1) + S.Entries (K).Remaining_Ticks;

            pragma Loop_Invariant (S.Acc_Rem (0) = 0);
            pragma Loop_Invariant
              (for all J in 1 .. K =>
                 S.Acc_Rem (J) <= Long_Long_Integer (J) * Max_Period_Ticks
                 and then S.Acc_Rem (J) = S.Acc_Rem (J - 1) + S.Entries (J).Remaining_Ticks
                 and then (if J >= Cell then S.Acc_Rem (J) = Orig_Rem (J) - Deducted
                           else S.Acc_Rem (J) = Orig_Rem (J)));
            pragma Loop_Invariant
              (for all J in Opt_Cell_ID =>
                 (if J < Cell or else J > K then S.Acc_Rem (J) = Orig_Rem (J)));
         end loop;
         S.Total_Remaining_Ticks := S.Total_Remaining_Ticks - Deducted;
      end if;
   end Commit_Executed_Slice;

   procedure Account_Idle_Ticks
     (S          : in out Core_Scheduler;
      Idle_Ticks : Monotonic_Ticks)
   is
   begin
      S.Total_Idle_Ticks := Sat_Add_Ticks (S.Total_Idle_Ticks, Idle_Ticks);
   end Account_Idle_Ticks;

   --  ======================================================================
   --  4. Lifecycle Coupling Operations
   --  ======================================================================

   procedure Activate_Cell
     (S    : in out Core_Scheduler;
      Cell : Cell_ID)
   is
   begin
      if S.Entries (Cell).Remaining_Ticks > 0 then
         S.Entries (Cell).State := Sched_Runnable;
      else
         S.Entries (Cell).State := Sched_Throttled;
      end if;
   end Activate_Cell;

   procedure Stop_Cell
     (S    : in out Core_Scheduler;
      Cell : Cell_ID)
   is
   begin
      S.Entries (Cell).State := Sched_Stopped;
   end Stop_Cell;

   procedure Fault_Cell
     (S    : in out Core_Scheduler;
      Cell : Cell_ID)
   is
   begin
      S.Entries (Cell).State := Sched_Faulted;
   end Fault_Cell;

   procedure Wake_Blocked_Cell
     (S    : in out Core_Scheduler;
      Cell : Cell_ID)
   is
   begin
      if S.Entries (Cell).State = Sched_Blocked then
         if S.Entries (Cell).Remaining_Ticks > 0 then
            S.Entries (Cell).State := Sched_Runnable;
         else
            S.Entries (Cell).State := Sched_Throttled;
         end if;
      end if;
   end Wake_Blocked_Cell;

   --  ======================================================================
   --  5. Ghost Proof Theorems
   --  ======================================================================

   procedure Theorem_Budget_Conservation (S : Core_Scheduler) is
   begin
      null;
   end Theorem_Budget_Conservation;

   procedure Theorem_Strict_Mode_Isolation
     (S    : Core_Scheduler;
      Cell : Cell_ID)
   is
   begin
      null;
   end Theorem_Strict_Mode_Isolation;

   procedure Theorem_Bounded_Period_Overrun
     (S_Before                  : Core_Scheduler;
      S_After                   : Core_Scheduler;
      Cell                      : Cell_ID;
      Elapsed_Guest_Ticks       : Monotonic_Ticks;
      Max_Preempt_Latency_Ticks : Budget_Ticks)
   is
      pragma Unreferenced (S_After, Elapsed_Guest_Ticks, Max_Preempt_Latency_Ticks);
   begin
      pragma Assert
        (S_Before.Entries (Cell).Remaining_Ticks +
           S_Before.Entries (Cell).Consumed_Period_Ticks =
           S_Before.Entries (Cell).Quota_Ticks);
   end Theorem_Bounded_Period_Overrun;

   procedure Theorem_Mutual_Exclusion_On_Core
     (S      : Core_Scheduler;
      Cell_A : Cell_ID;
      Cell_B : Cell_ID)
   is
   begin
      null;
   end Theorem_Mutual_Exclusion_On_Core;

   procedure Theorem_Bounded_Dispatch_Window
     (S              : Core_Scheduler;
      Cell           : Cell_ID;
      Total_Overhead : Budget_Ticks)
   is
      pragma Unreferenced (Total_Overhead);
   begin
      for K in Cell_ID range Cell .. Max_Cells loop
         pragma Loop_Invariant (S.Acc_Quotas (K) >= S.Entries (Cell).Quota_Ticks);
      end loop;
   end Theorem_Bounded_Dispatch_Window;

end NakedHyper_Sched;
