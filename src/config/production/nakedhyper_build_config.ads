pragma SPARK_Mode (On);

package NakedHyper_Build_Config with Pure is

   --  Production configuration (DEFAULT):
   --  Strictly disables all unsigned diagnostic/shutdown commands and all
   --  fault-injection capabilities at compile time.
   Allow_Unsigned_Diagnostic_Commands : constant Boolean := False;
   Allow_Fault_Injection              : constant Boolean := False;

end NakedHyper_Build_Config;
