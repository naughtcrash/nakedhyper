pragma SPARK_Mode (On);

package NakedHyper_Build_Config with Pure is

   --  Diagnostic / Hardware-Trap QEMU Verification configuration:
   --  Explicitly selected only via -XNAKEDHYPER_PROFILE=diagnostic for test harnesses.
   Allow_Unsigned_Diagnostic_Commands : constant Boolean := True;
   Allow_Fault_Injection              : constant Boolean := True;

end NakedHyper_Build_Config;
