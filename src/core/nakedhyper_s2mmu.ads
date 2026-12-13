pragma SPARK_Mode (On);

with Interfaces;            use Interfaces;
with NakedHyper_Types;      use NakedHyper_Types;
with NakedHyper_Partitions; use NakedHyper_Partitions;

package NakedHyper_S2MMU is

   --  ======================================================================
   --  ARMv8-A EL2 Stage-2 2 MiB L2 Block Descriptor Bit Definitions
   --  (VMSAv8-64 Stage-2, 4 KiB granule, L2 2 MiB block: bits [1:0] = 2#01#)
   --    Bits [5:2]  MemAttr: 2#1111# Normal WB, 2#0000# Device-nGnRnE
   --    Bits [7:6]  S2AP:    2#01# Read-Only,   2#11# Read-Write
   --    Bits [9:8]  SH:      2#11# Inner Shareable, 2#10# Outer Shareable
   --    Bit  [10]   AF:      1 (Access Flag)
   --    Bits [47:21] Output Physical Address (2 MiB aligned)
   --    Bit  [54]   XN:      1 = Non-Executable at EL1 & EL0, 0 = Executable
   --  ======================================================================
   ARM64_DRAM_Base        : constant Unsigned_64 := 16#4000_0000#;
   ARM64_S2_Valid_Block   : constant Unsigned_64 := 16#0000_0000_0000_0001#;
   ARM64_S2_Mem_Normal_WB : constant Unsigned_64 := 16#0000_0000_0000_003C#;
   ARM64_S2_Mem_Device    : constant Unsigned_64 := 16#0000_0000_0000_0000#;
   ARM64_S2_AP_RO         : constant Unsigned_64 := 16#0000_0000_0000_0040#;
   ARM64_S2_AP_RW         : constant Unsigned_64 := 16#0000_0000_0000_00C0#;
   ARM64_S2_SH_Inner      : constant Unsigned_64 := 16#0000_0000_0000_0300#;
   ARM64_S2_SH_Outer      : constant Unsigned_64 := 16#0000_0000_0000_0200#;
   ARM64_S2_AF            : constant Unsigned_64 := 16#0000_0000_0000_0400#;
   ARM64_S2_PA_Mask       : constant Unsigned_64 := 16#0000_FFFF_FFE0_0000#;
   ARM64_S2_XN            : constant Unsigned_64 := 16#0040_0000_0000_0000#;

   --  ======================================================================
   --  x86-64 AMD-V Nested Page Table (NPT) 2 MiB PDE Bit Definitions
   --    Bit  [0]    Present
   --    Bit  [1]    RW (1 = Read-Write, 0 = Read-Only)
   --    Bit  [2]    User (1 = accessible to guest Ring 0..3)
   --    Bits [4:3]  PCD/PWT (1 = Uncached Device MMIO)
   --    Bit  [7]    PS (1 = 2 MiB large page)
   --    Bits [47:21] Output Physical Address (2 MiB aligned)
   --    Bit  [63]   NX (1 = Non-Executable, 0 = Executable)
   --  ======================================================================
   X86_NPT_Present  : constant Unsigned_64 := 16#0000_0000_0000_0001#;
   X86_NPT_RW       : constant Unsigned_64 := 16#0000_0000_0000_0002#;
   X86_NPT_User     : constant Unsigned_64 := 16#0000_0000_0000_0004#;
   X86_NPT_UC_MMIO  : constant Unsigned_64 := 16#0000_0000_0000_0018#;
   X86_NPT_PS_2MiB  : constant Unsigned_64 := 16#0000_0000_0000_0080#;
   X86_NPT_PA_Mask  : constant Unsigned_64 := 16#0000_FFFF_FFE0_0000#;
   X86_NPT_NX       : constant Unsigned_64 := 16#8000_0000_0000_0000#;

   type S2_L2_Table is array (Frame_Index) of Unsigned_64;

   function ARM64_S2_Is_Valid (Desc : Unsigned_64) return Boolean is
     ((Desc and 16#0000_0000_0000_0003#) = ARM64_S2_Valid_Block);

   function ARM64_S2_Is_Writable (Desc : Unsigned_64) return Boolean is
     (ARM64_S2_Is_Valid (Desc) and then (Desc and ARM64_S2_AP_RW) = ARM64_S2_AP_RW);

   function ARM64_S2_Is_Executable (Desc : Unsigned_64) return Boolean is
     (ARM64_S2_Is_Valid (Desc) and then (Desc and ARM64_S2_XN) = 0);

   function ARM64_S2_Extract_PA (Desc : Unsigned_64) return Unsigned_64 is
     (Desc and ARM64_S2_PA_Mask);

   function Frame_To_ARM64_PA (F : Frame_Index) return Unsigned_64 is
     (ARM64_DRAM_Base + Frame_To_Phys_Addr (F));

   function Encode_ARM64_S2_Block
     (Frame : Frame_Index;
      Perm  : Mem_Perm;
      Attr  : Mem_Attr) return Unsigned_64
   with
     Global => null,
     Post   => (if Perm = Perm_None then
                   Encode_ARM64_S2_Block'Result = 0
                   and then not ARM64_S2_Is_Valid (Encode_ARM64_S2_Block'Result)
                else
                   ARM64_S2_Is_Valid (Encode_ARM64_S2_Block'Result)
                   and then ARM64_S2_Extract_PA (Encode_ARM64_S2_Block'Result) =
                              Frame_To_ARM64_PA (Frame)
                   and then not (ARM64_S2_Is_Writable (Encode_ARM64_S2_Block'Result)
                                 and then ARM64_S2_Is_Executable (Encode_ARM64_S2_Block'Result))
                   and then ARM64_S2_Is_Writable (Encode_ARM64_S2_Block'Result) = (Perm = Perm_RW)
                   and then ARM64_S2_Is_Executable (Encode_ARM64_S2_Block'Result) = (Perm = Perm_RX));

   function X86_NPT_Is_Valid (Desc : Unsigned_64) return Boolean is
     ((Desc and X86_NPT_Present) /= 0);

   function X86_NPT_Is_Writable (Desc : Unsigned_64) return Boolean is
     (X86_NPT_Is_Valid (Desc) and then (Desc and X86_NPT_RW) /= 0);

   function X86_NPT_Is_Executable (Desc : Unsigned_64) return Boolean is
     (X86_NPT_Is_Valid (Desc) and then (Desc and X86_NPT_NX) = 0);

   function X86_NPT_Extract_PA (Desc : Unsigned_64) return Unsigned_64 is
     (Desc and X86_NPT_PA_Mask);

   function Encode_X86_NPT_Block
     (Frame : Frame_Index;
      Perm  : Mem_Perm;
      Attr  : Mem_Attr) return Unsigned_64
   with
     Global => null,
     Post   => (if Perm = Perm_None then
                   Encode_X86_NPT_Block'Result = 0
                   and then not X86_NPT_Is_Valid (Encode_X86_NPT_Block'Result)
                else
                   X86_NPT_Is_Valid (Encode_X86_NPT_Block'Result)
                   and then X86_NPT_Extract_PA (Encode_X86_NPT_Block'Result) =
                              Frame_To_Phys_Addr (Frame)
                   and then not (X86_NPT_Is_Writable (Encode_X86_NPT_Block'Result)
                                 and then X86_NPT_Is_Executable (Encode_X86_NPT_Block'Result))
                   and then X86_NPT_Is_Writable (Encode_X86_NPT_Block'Result) = (Perm = Perm_RW)
                   and then X86_NPT_Is_Executable (Encode_X86_NPT_Block'Result) = (Perm = Perm_RX));

   --  Builds the complete 256-entry (512 MiB) Stage-2 / NPT L2 table for Cell.
   --  Proves:
   --    1. Every Hypervisor frame (0..7) is strictly unmapped (0 = Hardware Trap).
   --    2. Every frame NOT owned by Cell is strictly unmapped (0 = Hardware Trap).
   --    3. Every frame owned by Cell is identity-mapped at its 2 MiB PA with hardware W^X.
   procedure Build_Cell_S2_Table
     (P         : Partition_Table;
      Cell      : Cell_ID;
      Arch      : Target_Arch;
      Table_Out : out S2_L2_Table)
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => (for all F in Hypervisor_Frame_Index => Table_Out (F) = 0)
               and then
               (for all F in Frame_Index =>
                  (if not Cell_Owns_Frame (P, Cell, F) then
                      Table_Out (F) = 0
                   elsif Arch = Arch_ARM64_EL2 then
                      ARM64_S2_Is_Valid (Table_Out (F))
                      and then ARM64_S2_Extract_PA (Table_Out (F)) = Frame_To_ARM64_PA (F)
                      and then not (ARM64_S2_Is_Writable (Table_Out (F))
                                    and then ARM64_S2_Is_Executable (Table_Out (F)))
                   else
                      X86_NPT_Is_Valid (Table_Out (F))
                      and then X86_NPT_Extract_PA (Table_Out (F)) = Frame_To_Phys_Addr (F)
                      and then not (X86_NPT_Is_Writable (Table_Out (F))
                                    and then X86_NPT_Is_Executable (Table_Out (F)))));

end NakedHyper_S2MMU;
