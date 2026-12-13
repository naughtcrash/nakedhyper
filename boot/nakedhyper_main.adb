pragma SPARK_Mode (On);

with NakedHyper_Runtime;

procedure NakedHyper_Main
  with No_Return
is
begin
   NakedHyper_Runtime.Run_Hypervisor;
end NakedHyper_Main;
