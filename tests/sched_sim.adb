package body Sched_Sim is

   type Sample_Array is array (1 .. Max_Probe_Samples) of Long_Long_Integer;
   Samples  : Sample_Array := (others => 0);
   N_Sample : Natural := 0;
   Sorted   : Boolean := True;

   function Probe_Count return Natural is (N_Sample);

   procedure Sort_Samples is
      --  Heap sort (bounded, no allocation).
      procedure Sift (Start, Last : Natural) is
         Root : Natural := Start;
         Child : Natural;
         T : Long_Long_Integer;
      begin
         loop
            Child := 2 * Root;
            exit when Child > Last;
            if Child + 1 <= Last and then Samples (Child) < Samples (Child + 1) then
               Child := Child + 1;
            end if;
            exit when Samples (Root) >= Samples (Child);
            T := Samples (Root); Samples (Root) := Samples (Child); Samples (Child) := T;
            Root := Child;
         end loop;
      end Sift;
      T : Long_Long_Integer;
   begin
      for I in reverse 1 .. N_Sample / 2 loop
         Sift (I, N_Sample);
      end loop;
      for Last in reverse 2 .. N_Sample loop
         T := Samples (1); Samples (1) := Samples (Last); Samples (Last) := T;
         Sift (1, Last - 1);
      end loop;
      Sorted := True;
   end Sort_Samples;

   function Probe_Percentile (Permille : Natural) return Long_Long_Integer is
      Idx : Natural;
   begin
      if N_Sample = 0 then
         return 0;
      end if;
      if not Sorted then
         Sort_Samples;
      end if;
      --  Nearest-rank method.
      Idx := (Permille * N_Sample + 999) / 1_000;
      if Idx < 1 then
         Idx := 1;
      end if;
      return Samples (Idx);
   end Probe_Percentile;

   procedure Run
     (Cfg     : Sim_Config;
      Specs   : Cell_Spec_Array;
      Results : out Cell_Result_Array;
      Totals  : out Sim_Totals;
      Final_S : out Core_Scheduler)
   is
      S        : Core_Scheduler;
      St       : Status_Code;
      Now      : Monotonic_Ticks := 0;
      Repl     : Boolean;
      Sel      : Opt_Cell_ID;
      Quant    : Budget_Ticks;
      E        : Monotonic_Ticks;
      Reason   : Slice_Exit_Reason;
      Faulted  : Boolean := False;

      type Usage_Array is array (Specs'Range) of Monotonic_Ticks;
      type Flag_Array  is array (Specs'Range) of Boolean;
      Usage    : Usage_Array := (others => 0);
      Seen     : Flag_Array  := (others => False);
      Blocked_Until_Next : Flag_Array := (others => False);
      Last_Period : Monotonic_Ticks := 0;

      procedure Close_Period is
      begin
         for I in Specs'Range loop
            if Results (I).Admitted then
               Results (I).Periods_Observed := Results (I).Periods_Observed + 1;
               if Usage (I) > Results (I).Max_Period_Usage then
                  Results (I).Max_Period_Usage := Usage (I);
               end if;
               if Usage (I) < Results (I).Min_Period_Usage then
                  Results (I).Min_Period_Usage := Usage (I);
               end if;
               if Usage (I) = 0 then
                  Results (I).Periods_Starved := Results (I).Periods_Starved + 1;
               end if;
            end if;
            Usage (I) := 0;
            Seen (I)  := False;
         end loop;
      end Close_Period;

   begin
      Results := (others => (others => <>));
      Totals  := (others => <>);
      N_Sample := 0;
      Sorted   := True;

      Configure_Core_Scheduler
        (S, Core_Fractional, Cfg.Period_Us, Cfg.Timer_Hz, Cfg.Reserve,
         Cfg.Work_Conserving, 0, St);
      Totals.Period_Ticks := S.Period_Ticks;

      for I in Specs'Range loop
         if Specs (I).Share > 0 then
            Admit_Cell (S, I, Specs (I).Share, Sched_Runnable, St);
            Results (I).Admit_Status := St;
            Results (I).Admitted     := (St = Status_OK);
            if St = Status_OK then
               Results (I).Quota_Ticks := S.Entries (I).Quota_Ticks;
            end if;
         end if;
      end loop;

      while S.Period_Count < Cfg.Periods loop
         Replenish_If_Due (S, Now, Repl);
         if Repl then
            --  Every elapsed full period boundary closes the usage window.
            for P in Last_Period + 1 .. S.Period_Count loop
               Close_Period;
            end loop;
            Last_Period := S.Period_Count;
            if S.Period_Start_Tick mod S.Period_Ticks /= 0
              or else S.Period_Start_Tick /= S.Period_Count * S.Period_Ticks
            then
               Totals.Phase_Locked := False;
            end if;
            for I in Specs'Range loop
               if Blocked_Until_Next (I) then
                  Wake_Blocked_Cell (S, I);   --  periodic IRQ/IPC wake-up
                  Blocked_Until_Next (I) := False;
               end if;
            end loop;
         end if;

         --  Lifecycle fault injection & independent restart (shared core).
         if Cfg.Fault_Cell_Id in Cell_ID
           and then Cfg.Fault_Cell_Id in Specs'Range
           and then Results (Cfg.Fault_Cell_Id).Admitted
         then
            if not Faulted and then S.Period_Count >= Cfg.Fault_At_Period
              and then S.Period_Count < Cfg.Restart_At_Period
            then
               Fault_Cell (S, Cfg.Fault_Cell_Id);
               Faulted := True;
            elsif Faulted and then S.Period_Count >= Cfg.Restart_At_Period then
               Activate_Cell (S, Cfg.Fault_Cell_Id);
               Faulted := False;
            end if;
         end if;

         Dispatch_Next_Cell (S, Now, Sel, Quant);

         declare
            Running : Natural := 0;
         begin
            for I in Cell_ID loop
               if S.Entries (I).State = Sched_Running then
                  Running := Running + 1;
               end if;
            end loop;
            if Running > Totals.Max_Concurrent then
               Totals.Max_Concurrent := Running;
            end if;
         end;

         if Sel = No_Cell then
            E := S.Next_Replenish_Tick - Now;
            Account_Idle_Ticks (S, E);
            Totals.Idle_Ticks := Totals.Idle_Ticks + E;
            Now := S.Next_Replenish_Tick;
         else
            case Specs (Sel).Beh is
               when Beh_NonCoop =>
                  E      := Quant + Cfg.Preempt_Latency;
                  Reason := Slice_Timer_Preempt;
               when Beh_Light =>
                  declare
                     Left : constant Monotonic_Ticks :=
                       (if Usage (Sel) >= Specs (Sel).Burst then 0
                        else Specs (Sel).Burst - Usage (Sel));
                  begin
                     if Left < Quant then
                        E      := Left;
                        Reason := Slice_Blocked_Wait;
                        Blocked_Until_Next (Sel) := True;
                     else
                        E      := Quant + Cfg.Preempt_Latency;
                        Reason := Slice_Timer_Preempt;
                     end if;
                  end;
               when Beh_Coop_Yield =>
                  if Specs (Sel).Burst < Quant then
                     E      := Specs (Sel).Burst;
                     Reason := Slice_Cooperative_Yield;
                  else
                     E      := Quant + Cfg.Preempt_Latency;
                     Reason := Slice_Timer_Preempt;
                  end if;
            end case;

            Now := Now + Cfg.Ctx_Cost;
            if not Seen (Sel) then
               declare
                  Off : constant Monotonic_Ticks := Now - S.Period_Start_Tick;
               begin
                  Seen (Sel) := True;
                  if Sel = Cfg.Probe_Cell and then N_Sample < Max_Probe_Samples then
                     N_Sample := N_Sample + 1;
                     Samples (N_Sample) := Off;
                     Sorted := False;
                  end if;
                  if Off < Results (Sel).Min_First_Offset then
                     Results (Sel).Min_First_Offset := Off;
                  end if;
                  if Off > Results (Sel).Max_First_Offset then
                     Results (Sel).Max_First_Offset := Off;
                  end if;
               end;
            end if;
            Now := Now + E + Cfg.Ctx_Cost + Cfg.Sched_Cost;
            Usage (Sel) := Usage (Sel) + E;
            Totals.Guest_Ticks := Totals.Guest_Ticks + E;
            Totals.Hyp_Ticks   := Totals.Hyp_Ticks + 2 * Cfg.Ctx_Cost + Cfg.Sched_Cost;
            Totals.Switches    := Totals.Switches + 1;

            Commit_Executed_Slice
              (S, Sel, E, 2 * Cfg.Ctx_Cost, Cfg.Sched_Cost, Reason);
            pragma Assert (Scheduler_Well_Formed (S));
         end if;
      end loop;

      for I in Specs'Range loop
         if Results (I).Admitted then
            Results (I).Guest_Ticks := S.Entries (I).Total_Guest_Ticks;
            Results (I).Slack_Ticks := S.Entries (I).Total_Slack_Ticks;
            Results (I).Max_Overrun := S.Entries (I).Max_Overrun_Ticks;
            Results (I).Dispatches  := S.Entries (I).Dispatch_Count;
            Results (I).Preempts    := S.Entries (I).Preempt_Count;
            Results (I).Throttles   := S.Entries (I).Throttle_Count;
         end if;
      end loop;

      Totals.Final_Now    := Now;
      Totals.Periods_Done := S.Period_Count;
      Final_S             := S;
   end Run;

end Sched_Sim;
