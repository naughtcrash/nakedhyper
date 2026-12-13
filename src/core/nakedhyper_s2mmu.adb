pragma SPARK_Mode (On);

package body NakedHyper_S2MMU is

   function Encode_ARM64_S2_Block
     (Frame : Frame_Index;
      Perm  : Mem_Perm;
      Attr  : Mem_Attr) return Unsigned_64
   is
      PA   : constant Unsigned_64 := Frame_To_ARM64_PA (Frame) and ARM64_S2_PA_Mask;
      Base : Unsigned_64;
   begin
      if Perm = Perm_None then
         return 0;
      end if;

      Base := ARM64_S2_Valid_Block or ARM64_S2_AF or PA;

      if Attr = Mem_Normal_WB then
         Base := Base or ARM64_S2_Mem_Normal_WB or ARM64_S2_SH_Inner;
      else
         Base := Base or ARM64_S2_Mem_Device or ARM64_S2_SH_Outer;
      end if;

      if Perm = Perm_RW then
         Base := Base or ARM64_S2_AP_RW or ARM64_S2_XN;
      elsif Perm = Perm_RO then
         Base := Base or ARM64_S2_AP_RO or ARM64_S2_XN;
      else
         --  Perm = Perm_RX: Read-Only + Executable (XN = 0)
         Base := Base or ARM64_S2_AP_RO;
      end if;

      return Base;
   end Encode_ARM64_S2_Block;

   function Encode_X86_NPT_Block
     (Frame : Frame_Index;
      Perm  : Mem_Perm;
      Attr  : Mem_Attr) return Unsigned_64
   is
      PA   : constant Unsigned_64 := Frame_To_Phys_Addr (Frame) and X86_NPT_PA_Mask;
      Base : Unsigned_64;
   begin
      if Perm = Perm_None then
         return 0;
      end if;

      Base := X86_NPT_Present or X86_NPT_User or X86_NPT_PS_2MiB or PA;

      if Attr = Mem_Device_MMIO then
         Base := Base or X86_NPT_UC_MMIO;
      end if;

      if Perm = Perm_RW then
         Base := Base or X86_NPT_RW or X86_NPT_NX;
      elsif Perm = Perm_RO then
         Base := Base or X86_NPT_NX;
      else
         --  Perm = Perm_RX: Read-Only + Executable (RW = 0, NX = 0)
         null;
      end if;

      return Base;
   end Encode_X86_NPT_Block;

   procedure Build_Cell_S2_Table
     (P         : Partition_Table;
      Cell      : Cell_ID;
      Arch      : Target_Arch;
      Table_Out : out S2_L2_Table)
   is
   begin
      Table_Out := (others => 0);
      for F in Frame_Index loop
         if Cell_Owns_Frame (P, Cell, F) then
            if Arch = Arch_ARM64_EL2 then
               Table_Out (F) :=
                 Encode_ARM64_S2_Block (F, P.Frames (F).Perm, P.Frames (F).Attr);
            else
               Table_Out (F) :=
                 Encode_X86_NPT_Block (F, P.Frames (F).Perm, P.Frames (F).Attr);
            end if;
         else
            Table_Out (F) := 0;
         end if;

         pragma Loop_Invariant
           (for all K in 0 .. F =>
              (if K in Hypervisor_Frame_Index then Table_Out (K) = 0));
         pragma Loop_Invariant
           (for all K in 0 .. F =>
              (if not Cell_Owns_Frame (P, Cell, K) then
                  Table_Out (K) = 0
               elsif Arch = Arch_ARM64_EL2 then
                  ARM64_S2_Is_Valid (Table_Out (K))
                  and then ARM64_S2_Extract_PA (Table_Out (K)) = Frame_To_ARM64_PA (K)
                  and then not (ARM64_S2_Is_Writable (Table_Out (K))
                                and then ARM64_S2_Is_Executable (Table_Out (K)))
               else
                  X86_NPT_Is_Valid (Table_Out (K))
                  and then X86_NPT_Extract_PA (Table_Out (K)) = Frame_To_Phys_Addr (K)
                  and then not (X86_NPT_Is_Writable (Table_Out (K))
                                and then X86_NPT_Is_Executable (Table_Out (K)))));
      end loop;
   end Build_Cell_S2_Table;

end NakedHyper_S2MMU;
