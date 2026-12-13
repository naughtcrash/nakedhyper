pragma SPARK_Mode (On);

with NakedHyper_Types; use NakedHyper_Types;
with NakedHyper_HW;

package NakedHyper_Runtime is

   function Ghost_Runtime_Ready return Boolean
     with Ghost;

   procedure AP_Cell_Worker (Core : Guest_Core_ID)
     with No_Return,
          Pre => not NakedHyper_HW.Ghost_Lock_Held
                 and then Ghost_Runtime_Ready;

   procedure Run_Hypervisor
     with No_Return;

end NakedHyper_Runtime;
