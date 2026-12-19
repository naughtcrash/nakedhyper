--  Host MODEL benchmark for the SPARK fractional scheduler.
--  Executes the real NakedHyper_Sched code under injected timing parameters and
--  prints RAW integer-tick CSV. These are NOT hardware measurements.
--
--  Usage: bench_fractional_model [latency_ticks ctx_ticks sched_ticks periods]
with Ada.Command_Line;  use Ada.Command_Line;
with Ada.Text_IO;       use Ada.Text_IO;
with NakedHyper_Types;  use NakedHyper_Types;
with NakedHyper_Sched;  use NakedHyper_Sched;
with Sched_Sim;         use Sched_Sim;

procedure Bench_Fractional_Model is

   Lat     : Monotonic_Ticks := 60;
   Ctx     : Monotonic_Ticks := 50;
   Sch     : Monotonic_Ticks := 20;
   Periods : Monotonic_Ticks := 2_000;

   function Img (V : Long_Long_Integer) return String is
      S : constant String := Long_Long_Integer'Image (V);
   begin
      return (if S (S'First) = ' ' then S (S'First + 1 .. S'Last) else S);
   end Img;

   function Img (V : Natural) return String is (Img (Long_Long_Integer (V)));
   function Img (B : Boolean) return String is (if B then "1" else "0");

   procedure Scenario
     (Name    : String;
      Specs   : Cell_Spec_Array;
      P_Us    : Sched_Period_Us;
      Reserve : Reserve_CPU_Share;
      WC      : Boolean;
      Probe   : Opt_Cell_ID := 1)
   is
      Res : Cell_Result_Array (Specs'Range);
      Tot : Sim_Totals;
      FS  : Core_Scheduler;
      Cfg : constant Sim_Config :=
        (Period_Us => P_Us, Reserve => Reserve, Work_Conserving => WC,
         Periods => Periods, Preempt_Latency => Lat, Ctx_Cost => Ctx,
         Sched_Cost => Sch, Probe_Cell => Probe, others => <>);
   begin
      Run (Cfg, Specs, Res, Tot, FS);
      Put_Line ("#LAT," & Name & "," & Img (P_Us) & "," & Img (WC) & "," & Img (Natural (Probe)) & ","
                & Img (Probe_Count) & "," & Img (Probe_Percentile (500)) & ","
                & Img (Probe_Percentile (950)) & "," & Img (Probe_Percentile (990)) & ","
                & Img (Probe_Percentile (999)) & "," & Img (Probe_Percentile (1_000)));
      for C in Specs'Range loop
         Put_Line
           (Name & "," & Img (P_Us) & "," & Img (Natural (Reserve)) & "," & Img (WC) & ","
            & Img (Natural (C)) & "," & Img (Natural (Specs (C).Share)) & ","
            & Behavior_Kind'Image (Specs (C).Beh) & ","
            & Img (Res (C).Admitted) & "," & Img (Res (C).Quota_Ticks) & ","
            & Img (Tot.Period_Ticks) & "," & Img (Tot.Periods_Done) & ","
            & Img (Res (C).Guest_Ticks) & "," & Img (Res (C).Slack_Ticks) & ","
            & Img (Res (C).Max_Overrun) & ","
            & Img ((if Res (C).Admitted then Res (C).Min_Period_Usage else 0)) & ","
            & Img (Res (C).Max_Period_Usage) & ","
            & Img ((if Res (C).Admitted and then Res (C).Min_First_Offset /= Max_Monotonic_Ticks
                    then Res (C).Min_First_Offset else 0)) & ","
            & Img (Res (C).Max_First_Offset) & ","
            & Img (Res (C).Dispatches) & "," & Img (Res (C).Preempts) & ","
            & Img (Res (C).Periods_Starved) & ","
            & Img (Tot.Guest_Ticks) & "," & Img (Tot.Idle_Ticks) & ","
            & Img (Tot.Hyp_Ticks) & "," & Img (Tot.Switches) & ","
            & Img (Tot.Final_Now) & "," & Img (Tot.Phase_Locked));
      end loop;
   end Scenario;

   function Uniform (N : Positive; Share : CPU_Share_Units) return Cell_Spec_Array is
     ((1 .. Cell_ID (N) => (Share => Share, Beh => Beh_NonCoop, Burst => 0)));

   type P_Array is array (Positive range <>) of Sched_Period_Us;
   Periods_Us : constant P_Array := (100, 1_000, 10_000);

begin
   if Argument_Count >= 3 then
      Lat := Monotonic_Ticks'Value (Argument (1));
      Ctx := Monotonic_Ticks'Value (Argument (2));
      Sch := Monotonic_Ticks'Value (Argument (3));
   end if;
   if Argument_Count >= 4 then
      Periods := Monotonic_Ticks'Value (Argument (4));
   end if;

   Put_Line ("scenario,period_us,reserve,wc,cell,share,behavior,admitted,quota_ticks,"
             & "period_ticks,periods,guest_ticks,slack_ticks,max_overrun,min_period_usage,"
             & "max_period_usage,min_first_offset,max_first_offset,dispatches,preempts,"
             & "starved_periods,total_guest,total_idle,total_hyp,switches,final_now,phase_locked");

   for P of Periods_Us loop
      Scenario ("1x1.00_r0",  Uniform (1, 100), P, 0, False);
      Scenario ("1x0.95_r5",  Uniform (1, 95),  P, 5, False);
      Scenario ("2x0.50_r0",  Uniform (2, 50),  P, 0, False);
      Scenario ("2x0.47_r5",  Uniform (2, 47),  P, 5, False);
      Scenario ("5x0.20_r0",  Uniform (5, 20),  P, 0, False);
      Scenario ("5x0.19_r5",  Uniform (5, 19),  P, 5, False);
      Scenario ("10x0.10_r0", Uniform (10, 10), P, 0, False);
      Scenario ("10x0.09_r5", Uniform (10, 9),  P, 5, False);
      Scenario ("100x0.01_r0", Uniform (100, 1), P, 0, False);
      Scenario ("100x0.01_r5_admission", Uniform (100, 1), P, 5, False);
      Scenario ("mixed_0.50_0.10_0.20_r5",
                (1 => (50, Beh_NonCoop, 0), 2 => (10, Beh_NonCoop, 0), 3 => (20, Beh_NonCoop, 0)),
                P, 5, False);
      Scenario ("noisy_strict",
                (1 => (20, Beh_NonCoop, 0),
                 2 => (50, Beh_Light, Compute_Period_Ticks (P, 62_500_000) / 20)),
                P, 5, False, Probe => 2);
      Scenario ("noisy_work_conserving",
                (1 => (20, Beh_NonCoop, 0),
                 2 => (50, Beh_Light, Compute_Period_Ticks (P, 62_500_000) / 20)),
                P, 5, True, Probe => 2);
   end loop;
end Bench_Fractional_Model;
