pragma SPARK_Mode (Off);

with NakedHyper_HW_Policy; use NakedHyper_HW_Policy;
with System;
with System.Machine_Code;     use System.Machine_Code;
with System.Storage_Elements; use System.Storage_Elements;
with NakedHyper_Crypto;       use NakedHyper_Crypto;
with NakedHyper_Runtime;

package body NakedHyper_HW is

   --  ======================================================================
   --  1. Fixed PL011 UART & GICv2 Preemption MMIO Offsets (Zero raw addresses)
   --  ======================================================================
   type Fixed_MMIO_Register is
     (PL011_Reg_DR,
      PL011_Reg_FR,
      PL011_Reg_CR,
      GICD_Reg_CTLR,
      GICD_Reg_ISENABLER0,
      GICD_Reg_SGIR,
      GICC_Reg_CTLR,
      GICC_Reg_PMR,
      GICC_Reg_IAR,
      GICC_Reg_EOIR);

   function MMIO_Addr (Reg : Fixed_MMIO_Register) return System.Address is
   begin
      case Reg is
         when PL011_Reg_DR        => return To_Address (16#0900_0000#);
         when PL011_Reg_FR        => return To_Address (16#0900_0018#);
         when PL011_Reg_CR        => return To_Address (16#0900_0030#);
         when GICD_Reg_CTLR       => return To_Address (16#0800_0000#);
         when GICD_Reg_ISENABLER0 => return To_Address (16#0800_0100#);
         when GICD_Reg_SGIR       => return To_Address (16#0800_0F00#);
         when GICC_Reg_CTLR       => return To_Address (16#0801_0000#);
         when GICC_Reg_PMR        => return To_Address (16#0801_0004#);
         when GICC_Reg_IAR        => return To_Address (16#0801_000C#);
         when GICC_Reg_EOIR       => return To_Address (16#0801_0010#);
      end case;
   end MMIO_Addr;

   PSCI_CPU_ON_64  : constant Unsigned_64 := 16#C400_0003#;
   PSCI_SYSTEM_OFF : constant Unsigned_64 := 16#8400_0008#;

   --  GICv2 PPI 26 (EL2 Physical Hypervisor Timer CNTHP) + SGI 0 (Preempt IPI)
   GIC_Enable_CNTHP_And_SGI0 : constant Unsigned_32 := 16#0400_0001#;

   Global_Lock    : aliased Unsigned_32 := 0 with Alignment => 64;
   UART_Lock      : aliased Unsigned_32 := 0 with Alignment => 64;
   Boot_Ready_Val : aliased Unsigned_64 := 0 with Alignment => 64;
   Boot_Counter_0 : Unsigned_64 := 0;
   Cached_Freq_Hz : Valid_HW_Timer_Hz := 62_500_000;

   --  Runtime & Ghost tracking state mirroring formal hardware postconditions
   Ghost_Lock_Flag  : Boolean := False;
   Ghost_Boot_Flag  : Boolean := False;
   Cell_S2_Ready    : array (Cell_ID) of Boolean := (others => False);
   Cell_Load_Ready  : array (Cell_ID) of Boolean := (others => False);
   Ghost_S2_Flags   : Ghost_Cell_Flag_Map := (others => False) with Ghost;
   Ghost_Load_Flags : Ghost_Cell_Flag_Map := (others => False) with Ghost;

   AP_Online_Flags : array (1 .. 3) of aliased Unsigned_64 := (others => 0);
   pragma Volatile_Components (AP_Online_Flags);

   --  4 KiB-aligned Stage-2 Page Tables, EL2<->EL1h GPR Contexts & NEON/EL1 Contexts
   Cell_S2_L1   : array (Cell_ID) of aliased Page_512_U64 :=
     (others => (others => 0));
   Cell_S2_L2   : array (Cell_ID) of aliased Page_512_U64 :=
     (others => (others => 0));
   Cell_Ctx     : array (Cell_ID) of aliased ARM64_Guest_Ctx :=
     (others => (others => 0));
   Cell_Ext_Ctx : array (Cell_ID) of aliased ARM64_Ext_Guest_Ctx :=
     (others => (others => 0));
   Host_Ext_Ctx : array (Guest_Core_ID) of aliased ARM64_Ext_Guest_Ctx :=
     (others => (others => 0));

   --  Assembly Primitives from el2_boot.S & guest_cells_arm64.S
   function nh_arm64_current_el return Unsigned_64
     with Import, Convention => C, External_Name => "nh_arm64_current_el";

   function nh_arm64_smc
     (Fn, Arg0, Arg1, Arg2 : Unsigned_64) return Unsigned_64
     with Import, Convention => C, External_Name => "nh_arm64_smc";

   procedure nh_arm64_sync_code_range
     (Start_PA : Unsigned_64;
      Byte_Len : Unsigned_64)
     with Import, Convention => C, External_Name => "nh_arm64_sync_code_range";

   procedure nh_arm64_spin_lock (Lock_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_arm64_spin_lock";

   procedure nh_arm64_spin_unlock (Lock_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_arm64_spin_unlock";

   function nh_arm64_atomic_load_64 (Addr : System.Address) return Unsigned_64
     with Import, Convention => C, External_Name => "nh_arm64_atomic_load_64";

   procedure nh_arm64_atomic_store_64 (Addr : System.Address; Val : Unsigned_64)
     with Import, Convention => C, External_Name => "nh_arm64_atomic_store_64";

   procedure nh_arm64_arm_el2_timer (Ticks : Unsigned_64)
     with Import, Convention => C, External_Name => "nh_arm64_arm_el2_timer";

   procedure nh_arm64_disarm_el2_timer
     with Import, Convention => C, External_Name => "nh_arm64_disarm_el2_timer";

   procedure nh_arm64_save_ext_ctx (Ext_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_arm64_save_ext_ctx";

   procedure nh_arm64_load_ext_ctx (Ext_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_arm64_load_ext_ctx";

   procedure nh_el2_run_guest (Ctx_Addr : System.Address)
     with Import, Convention => C, External_Name => "nh_el2_run_guest";

   EL2_AP_Entry_Sym : Unsigned_8
     with Import, Convention => C, External_Name => "_el2_ap_entry";

   Guest_V1_Start : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_arm64_v1_start";
   Guest_V1_End   : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_arm64_v1_end";
   Guest_V2_Start : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_arm64_v2_start";
   Guest_V2_End   : Unsigned_8
     with Import, Convention => C, External_Name => "nh_guest_arm64_v2_end";

   --  ======================================================================
   --  2. Ghost & Readiness Queries
   --  ======================================================================
   function Ghost_Lock_Held return Boolean is (Ghost_Lock_Flag);
   function Ghost_Boot_Published return Boolean is (Ghost_Boot_Flag);
   function Ghost_S2_Map return Ghost_Cell_Flag_Map is (Ghost_S2_Flags);
   function Ghost_Payload_Map return Ghost_Cell_Flag_Map is (Ghost_Load_Flags);

   function HW_Is_Cell_Ready (Cell : Cell_ID) return Boolean is
   begin
      return Cell_S2_Ready (Cell) and then Cell_Load_Ready (Cell);
   end HW_Is_Cell_Ready;

   function Read_MMIO32 (Reg : Fixed_MMIO_Register) return Unsigned_32 is
      R : Unsigned_32 with Address => MMIO_Addr (Reg), Import, Volatile;
   begin
      return R;
   end Read_MMIO32;

   procedure Write_MMIO32 (Reg : Fixed_MMIO_Register; Val : Unsigned_32) is
      R : Unsigned_32 with Address => MMIO_Addr (Reg), Import, Volatile;
   begin
      R := Val;
   end Write_MMIO32;

   procedure Init_Core_GIC_Preemption is
   begin
      nh_arm64_disarm_el2_timer;
      Write_MMIO32 (GICD_Reg_ISENABLER0, GIC_Enable_CNTHP_And_SGI0);
      Write_MMIO32 (GICC_Reg_PMR,        16#0000_00FF#);
      Write_MMIO32 (GICC_Reg_CTLR,       16#0000_0001#);
   end Init_Core_GIC_Preemption;

   procedure Ack_Pending_GIC_IRQ is
      IAR : constant Unsigned_32 := Read_MMIO32 (GICC_Reg_IAR);
   begin
      if GICv2_IAR_Needs_EOI (IAR) then
         Write_MMIO32 (GICC_Reg_EOIR, IAR);
      end if;
   end Ack_Pending_GIC_IRQ;

   --  ======================================================================
   --  3. Secondary Core Entry Point (Static Dispatch — Zero Function Pointers)
   --  ======================================================================
   procedure AP_Entry_C (Core_U64 : Unsigned_64)
     with Export, Convention => C, External_Name => "nh_aarch64_ap_entry";

   procedure AP_Entry_C (Core_U64 : Unsigned_64) is
   begin
      if Core_U64 in 1 .. 3 then
         Init_Core_GIC_Preemption;
         nh_arm64_atomic_store_64
           (AP_Online_Flags (Positive (Core_U64))'Address, 1);
         NakedHyper_Runtime.AP_Cell_Worker (Guest_Core_ID (Core_U64));
      end if;
      loop
         Asm ("wfi", Volatile => True);
      end loop;
   end AP_Entry_C;

   function Current_Target_Arch return Target_Arch is
   begin
      return Arch_ARM64_EL2;
   end Current_Target_Arch;

   function Read_CNTPCT return Unsigned_64 is
      V : Unsigned_64;
   begin
      Asm ("mrs %0, cntpct_el0",
           Outputs  => Unsigned_64'Asm_Output ("=r", V),
           Volatile => True);
      return V;
   end Read_CNTPCT;

   function Read_CNTFRQ return Unsigned_64 is
      V : Unsigned_64;
   begin
      Asm ("mrs %0, cntfrq_el0",
           Outputs  => Unsigned_64'Asm_Output ("=r", V),
           Volatile => True);
      return Unsigned_64 (Clamp_Timer_Hz (V, 62_500_000));
   end Read_CNTFRQ;

   function HW_Get_Timer_Hz return Valid_HW_Timer_Hz is
   begin
      return Cached_Freq_Hz;
   end HW_Get_Timer_Hz;

   function HW_Read_Timer_Ticks return Monotonic_Ticks is
   begin
      return Clamp_Elapsed (Boot_Counter_0, Read_CNTPCT);
   end HW_Read_Timer_Ticks;

   procedure HW_Send_Preempt_IPI (Target_Core : Guest_Core_ID) is
   begin
      if Target_Core <= 7 then
         --  GICv2 SGI 0 targeted exclusively to Target_Core CPU interface mask
         Write_MMIO32 (GICD_Reg_SGIR, GICv2_SGIR_Preempt (Target_Core));
      end if;
   end HW_Send_Preempt_IPI;

   procedure HW_Init_Platform
     (Online_Cores   : out Positive;
      Virt_Supported : out Boolean)
   is
      EL_Now     : constant Unsigned_64 := nh_arm64_current_el;
      AP_Entry   : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (EL2_AP_Entry_Sym'Address));
      Freq_Raw   : constant Unsigned_64 := Read_CNTFRQ;
      Wait_Ticks : constant Unsigned_64 := Freq_Raw / 2;
      Count      : Positive := 1;
      Rc         : Unsigned_64 with Unreferenced;
   begin
      Write_MMIO32 (PL011_Reg_CR, 16#0301#);
      Boot_Counter_0 := Read_CNTPCT;
      Cached_Freq_Hz := Valid_HW_Timer_Hz (Freq_Raw);
      Virt_Supported := (EL_Now = 2);

      if Virt_Supported then
         Write_MMIO32 (GICD_Reg_CTLR, 16#0000_0001#);
         Init_Core_GIC_Preemption;

         for Target in 1 .. 3 loop
            Rc := nh_arm64_smc
              (PSCI_CPU_ON_64,
               Unsigned_64 (Target),
               AP_Entry,
               Unsigned_64 (Target));
            declare
               Deadline : constant Unsigned_64 := Read_CNTPCT + Wait_Ticks;
            begin
               while nh_arm64_atomic_load_64 (AP_Online_Flags (Target)'Address) = 0
                 and then Read_CNTPCT < Deadline
               loop
                  Asm ("yield", Volatile => True);
               end loop;
            end;
            if nh_arm64_atomic_load_64 (AP_Online_Flags (Target)'Address) /= 0 then
               Count := Count + 1;
            end if;
         end loop;
      end if;

      Online_Cores := Count;
   end HW_Init_Platform;

   procedure HW_Publish_Boot_Ready is
   begin
      Ghost_Boot_Flag := True;
      nh_arm64_atomic_store_64 (Boot_Ready_Val'Address, 1);
   end HW_Publish_Boot_Ready;

   function HW_Is_Boot_Ready return Boolean is
   begin
      return nh_arm64_atomic_load_64 (Boot_Ready_Val'Address) /= 0;
   end HW_Is_Boot_Ready;

   procedure Raw_Put_Char (C : Character) is
   begin
      for Spin in 1 .. 200_000 loop
         exit when (Read_MMIO32 (PL011_Reg_FR) and 16#20#) = 0;
      end loop;
      Write_MMIO32 (PL011_Reg_DR, Unsigned_32 (Character'Pos (C)));
   end Raw_Put_Char;

   procedure Serial_Put (S : String) is
   begin
      nh_arm64_spin_lock (UART_Lock'Address);
      for I in S'Range loop
         Raw_Put_Char (S (I));
      end loop;
      nh_arm64_spin_unlock (UART_Lock'Address);
   end Serial_Put;

   procedure Serial_Put_Line (S : String) is
   begin
      nh_arm64_spin_lock (UART_Lock'Address);
      for I in S'Range loop
         Raw_Put_Char (S (I));
      end loop;
      Raw_Put_Char (ASCII.CR);
      Raw_Put_Char (ASCII.LF);
      nh_arm64_spin_unlock (UART_Lock'Address);
   end Serial_Put_Line;

   procedure Serial_Try_Get_Char (Ch : out Character; Got : out Boolean) is
   begin
      nh_arm64_spin_lock (UART_Lock'Address);
      if (Read_MMIO32 (PL011_Reg_FR) and 16#10#) = 0 then
         Ch  := Character'Val (Natural (Read_MMIO32 (PL011_Reg_DR) and 16#FF#));
         Got := True;
      else
         Ch  := ASCII.NUL;
         Got := False;
      end if;
      nh_arm64_spin_unlock (UART_Lock'Address);
   end Serial_Try_Get_Char;

   procedure HW_Spin_Lock is
   begin
      nh_arm64_spin_lock (Global_Lock'Address);
      Ghost_Lock_Flag := True;
   end HW_Spin_Lock;

   procedure HW_Spin_Unlock is
   begin
      Ghost_Lock_Flag := False;
      nh_arm64_spin_unlock (Global_Lock'Address);
   end HW_Spin_Unlock;

   procedure HW_Pause is
   begin
      Asm ("yield", Volatile => True);
   end HW_Pause;

   --  ======================================================================
   --  4. Frame-Bounded Stage-2 Installation & Memory Primitives
   --  ======================================================================
   procedure HW_Install_Cell_S2_Table
     (Cell  : Cell_ID;
      Table : S2_L2_Table)
   is
      L2_PA : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_S2_L2 (Cell)'Address));
      L1_PA : constant Unsigned_64 :=
        Unsigned_64 (To_Integer (Cell_S2_L1 (Cell)'Address));
   begin
      Build_ARM64_S2_Hierarchy
        (Table  => Table,
         L2_PA  => L2_PA,
         L1_Out => Cell_S2_L1 (Cell),
         L2_Out => Cell_S2_L2 (Cell));

      Cell_Ctx (Cell) (34)  := Encode_ARM64_VTTBR (Cell, L1_PA);
      Asm ("dsb ish", Volatile => True);
      Cell_S2_Ready (Cell)  := True;
      Ghost_S2_Flags (Cell) := True;
   end HW_Install_Cell_S2_Table;

   procedure Scrub_Frame_Pages
     (Frame      : Allocatable_Frame_Index;
      Start_Page : Frame_Page_4K_Offset;
      Page_Count : Frame_Page_4K_Count)
   is
      Base_PA : constant Unsigned_64 :=
        Frame_To_ARM64_PA (Frame) + Unsigned_64 (Start_Page) * 4_096;
      Words   : constant Positive := Page_Count * 512;
      type U64_Window is array (1 .. Words) of Unsigned_64;
      Mem     : U64_Window
        with Address => To_Address (Integer_Address (Base_PA)), Import;
   begin
      for I in Mem'Range loop
         Mem (I) := 0;
      end loop;
   end Scrub_Frame_Pages;

   procedure Hash_Or_Load_Embedded_Payload
     (Use_V2     : Boolean;
      Load_It    : Boolean;
      Code_Frame : Allocatable_Frame_Index;
      Sha_Out    : out Bytes_32)
   is
      S_Addr  : constant Integer_Address :=
        (if Use_V2 then To_Integer (Guest_V2_Start'Address)
         else To_Integer (Guest_V1_Start'Address));
      E_Addr  : constant Integer_Address :=
        (if Use_V2 then To_Integer (Guest_V2_End'Address)
         else To_Integer (Guest_V1_End'Address));
      Raw_Len : constant Integer_Address := E_Addr - S_Addr;
      Len     : constant Positive :=
        (if Raw_Len in 1 .. Integer_Address (Max_Payload_Bytes)
         then Positive (Raw_Len) else 1);
      Src     : Byte_Array (1 .. Len) with Address => To_Address (S_Addr), Import;
   begin
      if not Validate_Payload_Length (Integer (Raw_Len)) then
         Sha_Out := (others => 0);
         return;
      end if;

      if not Load_It then
         Compute_SHA256 (Src, Sha_Out);
      else
         declare
            Dest_PA : constant Unsigned_64 := Frame_To_ARM64_PA (Code_Frame);
            Dst     : Byte_Array (1 .. Len)
              with Address => To_Address (Integer_Address (Dest_PA)), Import;
         begin
            for I in 1 .. Len loop
               Dst (I) := Src (I);
            end loop;
            nh_arm64_sync_code_range (Dest_PA, Unsigned_64 (Len));
            Compute_SHA256 (Dst, Sha_Out);
         end;
      end if;
   end Hash_Or_Load_Embedded_Payload;

   procedure HW_Get_Default_Payload_Hash
     (Use_V2_Payload  : Boolean;
      Payload_SHA_Out : out Bytes_32)
   is
   begin
      Hash_Or_Load_Embedded_Payload (Use_V2_Payload, False, 8, Payload_SHA_Out);
   end HW_Get_Default_Payload_Hash;

   procedure HW_Scrub_And_Load_Cell_Payload
     (Cell            : Cell_ID;
      Plan            : Cell_Scrub_Plan;
      Use_V2_Payload  : Boolean;
      Entry_PA_Out    : out Unsigned_64;
      Payload_SHA_Out : out Bytes_32)
   is
      Saved_VTTBR : constant Unsigned_64 := Cell_Ctx (Cell) (34);
      Rogue_Frame : constant Allocatable_Frame_Index :=
        (if Plan.Code_Frame = 10 or else Plan.Data_Frame = 10 then 8 else 10);
   begin
      Scrub_Frame_Pages
        (Plan.Code_Frame, Plan.Code_Start_Page_4K, Plan.Code_Page_Count_4K);
      Scrub_Frame_Pages
        (Plan.Data_Frame, Plan.Data_Start_Page_4K, Plan.Data_Page_Count_4K);

      Hash_Or_Load_Embedded_Payload
        (Use_V2_Payload, True, Plan.Code_Frame, Payload_SHA_Out);

      Build_ARM64_Initial_Context
        (Cell               => Cell,
         Code_Frame         => Plan.Code_Frame,
         Data_Frame         => Plan.Data_Frame,
         Rogue_Target_Frame => Rogue_Frame,
         Saved_VTTBR        => Saved_VTTBR,
         Ctx_Out            => Cell_Ctx (Cell),
         Entry_PA_Out       => Entry_PA_Out);

      Build_ARM64_Initial_Ext_Context (Cell_Ext_Ctx (Cell));

      Asm ("dsb ish", Volatile => True);
      Cell_Load_Ready (Cell)  := True;
      Ghost_Load_Flags (Cell) := True;
   end HW_Scrub_And_Load_Cell_Payload;

   function HW_Read_Cell_Arena_Counter
     (Data_Frame : Allocatable_Frame_Index) return Unsigned_64
   is
      Counter_PA : constant Unsigned_64 := Frame_To_ARM64_PA (Data_Frame) + 8;
      Val        : Unsigned_64
        with Address => To_Address (Integer_Address (Counter_PA)), Import, Volatile;
   begin
      return Val;
   end HW_Read_Cell_Arena_Counter;

   function HW_Read_Cell_SIMD_Status
     (Data_Frame : Allocatable_Frame_Index) return Unsigned_64
   is
      Status_PA : constant Unsigned_64 := Frame_To_ARM64_PA (Data_Frame) + 16;
      Val       : Unsigned_64
        with Address => To_Address (Integer_Address (Status_PA)), Import, Volatile;
   begin
      return Val;
   end HW_Read_Cell_SIMD_Status;

   --  ======================================================================
   --  5. Hardware Timer-Preempted & Dedicated World-Switch Primitives
   --  ======================================================================
   procedure HW_Run_Guest_Quantum
     (Core              : Guest_Core_ID;
      Cell              : Cell_ID;
      Inject_Ret        : Boolean;
      Ret_Val0          : Unsigned_64;
      Ret_Val1          : Unsigned_64;
      Quantum_Ticks     : Budget_Ticks;
      Guest_Elapsed_Out : out Monotonic_Ticks;
      Ctx_Overhead_Out  : out Monotonic_Ticks;
      Exit_Info         : out Guest_Exit_Info)
   is
      T0, T1, T2, T3 : Unsigned_64;
   begin
      if Quantum_Ticks <= 0 then
         --  Dedicated Mode Fast Path: zero periodic timer & zero unnecessary context-switch overhead!
         if Inject_Ret then
            Prepare_ARM64_Guest_Step (Cell_Ctx (Cell), Ret_Val0, Ret_Val1);
         end if;
         nh_el2_run_guest (Cell_Ctx (Cell)'Address);
         Exit_Info := Decode_ARM64_Guest_Exit (Cell_Ctx (Cell));
         if Exit_Info.Kind = Exit_Timer_Preempt then
            Ack_Pending_GIC_IRQ;
         end if;
         Guest_Elapsed_Out := 0;
         Ctx_Overhead_Out  := 0;
         return;
      end if;

      T0 := Read_CNTPCT;

      if Inject_Ret then
         Prepare_ARM64_Guest_Step (Cell_Ctx (Cell), Ret_Val0, Ret_Val1);
      end if;
      nh_arm64_save_ext_ctx (Host_Ext_Ctx (Core)'Address);
      nh_arm64_load_ext_ctx (Cell_Ext_Ctx (Cell)'Address);

      nh_arm64_arm_el2_timer (ARM64_TVAL_For_Quantum (Quantum_Ticks));

      T1 := Read_CNTPCT;
      nh_el2_run_guest (Cell_Ctx (Cell)'Address);
      T2 := Read_CNTPCT;

      nh_arm64_disarm_el2_timer;
      Ack_Pending_GIC_IRQ;
      nh_arm64_save_ext_ctx (Cell_Ext_Ctx (Cell)'Address);
      nh_arm64_load_ext_ctx (Host_Ext_Ctx (Core)'Address);

      Exit_Info := Decode_ARM64_Guest_Exit (Cell_Ctx (Cell));
      T3 := Read_CNTPCT;

      Guest_Elapsed_Out := Clamp_Elapsed (T1, T2);
      Ctx_Overhead_Out  := Clamp_Elapsed (T0, T1) + Clamp_Elapsed (T2, T3);
   end HW_Run_Guest_Quantum;

   procedure HW_Run_Guest_Step
     (Cell      : Cell_ID;
      Ret_Val0  : Unsigned_64;
      Ret_Val1  : Unsigned_64;
      Exit_Info : out Guest_Exit_Info)
   is
      Dummy_G, Dummy_C : Monotonic_Ticks;
   begin
      HW_Run_Guest_Quantum
        (Core              => 1,
         Cell              => Cell,
         Inject_Ret        => True,
         Ret_Val0          => Ret_Val0,
         Ret_Val1          => Ret_Val1,
         Quantum_Ticks     => 0,
         Guest_Elapsed_Out => Dummy_G,
         Ctx_Overhead_Out  => Dummy_C,
         Exit_Info         => Exit_Info);
      pragma Unreferenced (Dummy_G, Dummy_C);
   end HW_Run_Guest_Step;

   procedure HW_Poweroff is
      Rc : Unsigned_64 with Unreferenced;
   begin
      Rc := nh_arm64_smc (PSCI_SYSTEM_OFF, 0, 0, 0);
      loop
         Asm ("wfi", Volatile => True);
      end loop;
   end HW_Poweroff;

end NakedHyper_HW;
