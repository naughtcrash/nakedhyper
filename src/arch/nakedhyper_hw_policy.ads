pragma SPARK_Mode (On);

with Interfaces;       use Interfaces;
with NakedHyper_Types; use NakedHyper_Types;

--  Verified, side-effect-free hardware *policy* arithmetic extracted from the
--  SPARK_Mode Off hardware bodies (TCB minimization). Everything here is pure
--  integer arithmetic proved free of overflow/range errors; the unverified
--  bodies only perform the final register/MMIO write of the computed value.
package NakedHyper_HW_Policy is

   Elapsed_Limit : constant Long_Long_Integer :=
     Max_Monotonic_Ticks - 2 * Max_Period_Ticks;

   --  Monotonic counter delta, clamped into the scheduler's tick domain.
   function Clamp_Elapsed (T_Start, T_End : Unsigned_64) return Monotonic_Ticks
   with
     Global => null,
     Post   => Clamp_Elapsed'Result <= Elapsed_Limit
               and then (if T_End <= T_Start then Clamp_Elapsed'Result = 0)
               and then (if T_End > T_Start
                            and then T_End - T_Start <= Unsigned_64 (Elapsed_Limit)
                         then Clamp_Elapsed'Result = Long_Long_Integer (T_End - T_Start));

   --  Raw firmware/hardware-reported frequency sanitised into Valid_HW_Timer_Hz.
   function Clamp_Timer_Hz
     (Raw      : Unsigned_64;
      Fallback : Valid_HW_Timer_Hz) return Valid_HW_Timer_Hz
   with
     Global => null,
     Post   => (if Raw < Unsigned_64 (Min_HW_Timer_Hz) then Clamp_Timer_Hz'Result = Fallback
                elsif Raw > Unsigned_64 (Max_HW_Timer_Hz) then
                   Clamp_Timer_Hz'Result = Max_HW_Timer_Hz
                else Clamp_Timer_Hz'Result = Long_Long_Integer (Raw));

   --  ARM64 CNTHP_TVAL_EL2 is a signed 32-bit down-counter: program 1 .. 2^31-1.
   ARM64_Max_TVAL : constant Unsigned_64 := 16#7FFF_FFFF#;

   function ARM64_TVAL_For_Quantum (Q : Positive_Budget_Ticks) return Unsigned_64
   with
     Global => null,
     Post   => ARM64_TVAL_For_Quantum'Result in 1 .. ARM64_Max_TVAL
               and then (if Unsigned_64 (Q) <= ARM64_Max_TVAL then
                            ARM64_TVAL_For_Quantum'Result = Unsigned_64 (Q));

   --  GICv2 GICD_SGIR: TargetListFilter=0b00, CPUTargetList = {Core}, SGIINTID = 0.
   function GICv2_SGIR_Preempt (Core : Guest_Core_ID) return Unsigned_32
   with
     Global => null,
     Pre    => Core <= 7,
     Post   => GICv2_SGIR_Preempt'Result = Shift_Left (Unsigned_32 (1), 16 + Core)
               and then (GICv2_SGIR_Preempt'Result and 16#0300_FFFF#) = 0;

   --  GICv2 GICC_IAR: INTID 1020..1023 are special/spurious and must not be EOI'd.
   function GICv2_IAR_Needs_EOI (IAR : Unsigned_32) return Boolean is
     ((IAR and 16#03FF#) < 1020)
   with Global => null;

   --  AMD/Intel LAPIC one-shot initial count for a quantum expressed in the
   --  monotonic (TSC) timebase. Computed at kHz granularity so the product can
   --  never overflow 64-bit arithmetic for any admissible frequency/quantum.
   LAPIC_Max_Count : constant Unsigned_32 := 16#FFFF_FFFE#;

   function LAPIC_Count_For_Quantum
     (Q        : Positive_Budget_Ticks;
      TSC_Hz   : Valid_HW_Timer_Hz;
      LAPIC_Hz : Valid_HW_Timer_Hz) return Unsigned_32
   with
     Global => null,
     Post   => LAPIC_Count_For_Quantum'Result in 1 .. LAPIC_Max_Count;

   --  LAPIC frequency estimate from a down-count observed over 2 ms.
   function LAPIC_Hz_From_2ms_Count (Elapsed_Count : Unsigned_32) return Valid_HW_Timer_Hz
   with
     Global => null,
     Post   => LAPIC_Hz_From_2ms_Count'Result =
                 Clamp_Timer_Hz (Unsigned_64 (Elapsed_Count) * 500, 100_000_000);

end NakedHyper_HW_Policy;
