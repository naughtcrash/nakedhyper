pragma SPARK_Mode (On);

package body NakedHyper_HW_Policy is

   function Clamp_Elapsed (T_Start, T_End : Unsigned_64) return Monotonic_Ticks is
      Diff : Unsigned_64;
   begin
      if T_End <= T_Start then
         return 0;
      end if;
      Diff := T_End - T_Start;
      if Diff <= Unsigned_64 (Elapsed_Limit) then
         return Long_Long_Integer (Diff);
      else
         return Elapsed_Limit;
      end if;
   end Clamp_Elapsed;

   function Clamp_Timer_Hz
     (Raw      : Unsigned_64;
      Fallback : Valid_HW_Timer_Hz) return Valid_HW_Timer_Hz
   is
   begin
      if Raw < Unsigned_64 (Min_HW_Timer_Hz) then
         return Fallback;
      elsif Raw > Unsigned_64 (Max_HW_Timer_Hz) then
         return Max_HW_Timer_Hz;
      else
         return Long_Long_Integer (Raw);
      end if;
   end Clamp_Timer_Hz;

   function ARM64_TVAL_For_Quantum (Q : Positive_Budget_Ticks) return Unsigned_64 is
   begin
      if Unsigned_64 (Q) > ARM64_Max_TVAL then
         return ARM64_Max_TVAL;
      else
         return Unsigned_64 (Q);
      end if;
   end ARM64_TVAL_For_Quantum;

   function GICv2_SGIR_Preempt (Core : Guest_Core_ID) return Unsigned_32 is
   begin
      return Shift_Left (Unsigned_32 (1), 16 + Core);
   end GICv2_SGIR_Preempt;

   function LAPIC_Count_For_Quantum
     (Q        : Positive_Budget_Ticks;
      TSC_Hz   : Valid_HW_Timer_Hz;
      LAPIC_Hz : Valid_HW_Timer_Hz) return Unsigned_32
   is
      L_kHz  : constant Long_Long_Integer := LAPIC_Hz / 1_000;  --  1_000 .. 10_000_000
      T_kHz  : constant Long_Long_Integer := TSC_Hz / 1_000;    --  1_000 .. 10_000_000
      Scaled : Long_Long_Integer;
   begin
      --  Q <= 10^10 and L_kHz <= 10^7  =>  Q * L_kHz <= 10^17 < 2^63
      pragma Assert (Q * L_kHz <= 100_000_000_000_000_000);
      Scaled := (Q * L_kHz) / T_kHz;
      if Scaled < 1 then
         return 1;
      elsif Scaled > Long_Long_Integer (LAPIC_Max_Count) then
         return LAPIC_Max_Count;
      else
         return Unsigned_32 (Scaled);
      end if;
   end LAPIC_Count_For_Quantum;

   function LAPIC_Hz_From_2ms_Count (Elapsed_Count : Unsigned_32) return Valid_HW_Timer_Hz is
   begin
      return Clamp_Timer_Hz (Unsigned_64 (Elapsed_Count) * 500, 100_000_000);
   end LAPIC_Hz_From_2ms_Count;

end NakedHyper_HW_Policy;
