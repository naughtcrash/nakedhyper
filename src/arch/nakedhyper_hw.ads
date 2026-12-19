pragma SPARK_Mode (On);

with Interfaces;           use Interfaces;
with NakedHyper_Types;     use NakedHyper_Types;
with NakedHyper_S2MMU;     use NakedHyper_S2MMU;
with NakedHyper_Arch_Spec; use NakedHyper_Arch_Spec;

package NakedHyper_HW
  with Abstract_State =>
         (HW_Platform_State,
          HW_Lock_State,
          HW_Serial_State,
          HW_MMU_State,
          HW_Guest_Mem_State,
          HW_Guest_Ctx_State),
       Initializes =>
         (HW_Platform_State,
          HW_Lock_State,
          HW_Serial_State,
          HW_MMU_State,
          HW_Guest_Mem_State,
          HW_Guest_Ctx_State)
is

   --  ======================================================================
   --  1. Ghost Hardware Boundary State Queries (Caller Obligation Proofs)
   --  ======================================================================
   type Ghost_Cell_Flag_Map is array (Cell_ID) of Boolean with Ghost;

   function Ghost_Lock_Held return Boolean
     with Ghost, Global => HW_Lock_State;

   function Ghost_Boot_Published return Boolean
     with Ghost, Global => HW_Platform_State;

   function Ghost_S2_Map return Ghost_Cell_Flag_Map
     with Ghost, Global => HW_MMU_State;

   function Ghost_S2_Installed (Cell : Cell_ID) return Boolean is
     (Ghost_S2_Map (Cell))
     with Ghost, Global => HW_MMU_State;

   function Ghost_Payload_Map return Ghost_Cell_Flag_Map
     with Ghost, Global => HW_Guest_Mem_State;

   function Ghost_Payload_Loaded (Cell : Cell_ID) return Boolean is
     (Ghost_Payload_Map (Cell))
     with Ghost, Global => HW_Guest_Mem_State;

   function HW_Is_Cell_Ready (Cell : Cell_ID) return Boolean
   with
     Global => (Input => (HW_MMU_State, HW_Guest_Mem_State)),
     Post   => HW_Is_Cell_Ready'Result =
                 (Ghost_S2_Installed (Cell) and then Ghost_Payload_Loaded (Cell));

   --  ======================================================================
   --  2. Architecture Identification, Monotonic Timers & Platform Bring-Up
   --  ======================================================================
   function Current_Target_Arch return Target_Arch
     with Global => null;

   procedure HW_Init_Platform
     (Online_Cores   : out Positive;
      Virt_Supported : out Boolean)
   with
     Global  => (In_Out => (HW_Platform_State, HW_Serial_State, HW_Lock_State)),
     Depends => (Online_Cores      => HW_Platform_State,
                 Virt_Supported    => HW_Platform_State,
                 HW_Platform_State => HW_Platform_State,
                 HW_Serial_State   => (HW_Platform_State, HW_Serial_State),
                 HW_Lock_State     => HW_Lock_State),
     Post    => Online_Cores in 1 .. Max_Cores
                and then not Ghost_Boot_Published
                and then not Ghost_Lock_Held;

   function HW_Get_Timer_Hz return Valid_HW_Timer_Hz
   with
     Volatile_Function,
     Global => HW_Platform_State;

   function HW_Read_Timer_Ticks return Monotonic_Ticks
   with
     Volatile_Function,
     Global => HW_Platform_State,
     Post   => HW_Read_Timer_Ticks'Result <=
                 Max_Monotonic_Ticks - 2 * Max_Period_Ticks;

   --  Sends an immediate physical preemption interrupt (GIC SGI / LAPIC IPI)
   --  to force world-switch exit from a non-cooperative spinning guest core.
   procedure HW_Send_Preempt_IPI (Target_Core : Guest_Core_ID)
   with
     Global  => (In_Out => HW_Platform_State),
     Depends => (HW_Platform_State => (HW_Platform_State, Target_Core)),
     Post    => Ghost_Boot_Published = Ghost_Boot_Published'Old;

   --  Release-store publication barrier from Core 0 boot setup to AP cores 1..N
   procedure HW_Publish_Boot_Ready
   with
     Global  => (In_Out   => HW_Platform_State,
                 Proof_In => (HW_Lock_State, HW_MMU_State, HW_Guest_Mem_State)),
     Depends => (HW_Platform_State => HW_Platform_State),
     Pre     => not Ghost_Lock_Held
                and then Ghost_S2_Installed (1)
                and then Ghost_S2_Installed (2)
                and then Ghost_Payload_Loaded (1)
                and then Ghost_Payload_Loaded (2),
     Post    => Ghost_Boot_Published;

   --  Acquire-load barrier on AP cores 1..N before reading hypervisor state
   function HW_Is_Boot_Ready return Boolean
   with
     Volatile_Function,
     Global => (Input    => HW_Platform_State,
                Proof_In => (HW_MMU_State, HW_Guest_Mem_State)),
     Post   => (if HW_Is_Boot_Ready'Result then
                   Ghost_Boot_Published
                   and then Ghost_S2_Installed (1)
                   and then Ghost_S2_Installed (2)
                   and then Ghost_Payload_Loaded (1)
                   and then Ghost_Payload_Loaded (2));

   --  ======================================================================
   --  3. Bounded Serial UART MMIO Interface (Fixed Hardware Offsets Only)
   --  ======================================================================
   Max_Serial_Write_Len : constant := 1_024;

   procedure Serial_Put (S : String)
   with
     Global  => (In_Out => HW_Serial_State),
     Depends => (HW_Serial_State => (HW_Serial_State, S)),
     Pre     => S'Length <= Max_Serial_Write_Len;

   procedure Serial_Put_Line (S : String)
   with
     Global  => (In_Out => HW_Serial_State),
     Depends => (HW_Serial_State => (HW_Serial_State, S)),
     Pre     => S'Length <= Max_Serial_Write_Len;

   procedure Serial_Try_Get_Char (Ch : out Character; Got : out Boolean)
   with
     Global  => (In_Out => HW_Serial_State),
     Depends => (Ch              => HW_Serial_State,
                 Got             => HW_Serial_State,
                 HW_Serial_State => HW_Serial_State);

   --  ======================================================================
   --  4. SMP Mutual Exclusion & CPU Spin-Wait Primitives
   --  ======================================================================
   procedure HW_Spin_Lock
   with
     Global  => (In_Out => HW_Lock_State),
     Depends => (HW_Lock_State => HW_Lock_State),
     Pre     => not Ghost_Lock_Held,
     Post    => Ghost_Lock_Held;

   procedure HW_Spin_Unlock
   with
     Global  => (In_Out => HW_Lock_State),
     Depends => (HW_Lock_State => HW_Lock_State),
     Pre     => Ghost_Lock_Held,
     Post    => not Ghost_Lock_Held;

   procedure HW_Pause
   with
     Global  => (In_Out => HW_Platform_State),
     Depends => (HW_Platform_State => HW_Platform_State),
     Post    => Ghost_Boot_Published = Ghost_Boot_Published'Old;

   --  ======================================================================
   --  5. Frame-Bounded Stage-2 / NPT Installation & Cell Memory Scrub/Load
   --     (Zero arbitrary raw physical address arguments!)
   --  ======================================================================
   procedure HW_Install_Cell_S2_Table
     (Cell  : Cell_ID;
      Table : S2_L2_Table)
   with
     Global  => (In_Out => (HW_MMU_State, HW_Guest_Ctx_State)),
     Depends => (HW_MMU_State       => (HW_MMU_State, Cell, Table),
                 HW_Guest_Ctx_State => (HW_Guest_Ctx_State, HW_MMU_State, Cell, Table)),
     Pre     => S2_Table_Hardware_Safe (Table, Current_Target_Arch),
     Post    => Ghost_S2_Map = (Ghost_S2_Map'Old with delta Cell => True)
                and then Ghost_S2_Installed (Cell);

   procedure HW_Get_Default_Payload_Hash
     (Use_V2_Payload  : Boolean;
      Payload_SHA_Out : out Bytes_32)
   with
     Global  => (Input => HW_Guest_Mem_State),
     Depends => (Payload_SHA_Out => (HW_Guest_Mem_State, Use_V2_Payload));

   procedure HW_Scrub_And_Load_Cell_Payload
     (Cell            : Cell_ID;
      Plan            : Cell_Scrub_Plan;
      Use_V2_Payload  : Boolean;
      Entry_PA_Out    : out Unsigned_64;
      Payload_SHA_Out : out Bytes_32)
   with
     Global  => (In_Out   => (HW_Guest_Mem_State, HW_Guest_Ctx_State),
                 Proof_In => (HW_Platform_State, HW_Lock_State)),
     Depends => (HW_Guest_Mem_State => (HW_Guest_Mem_State, Plan, Use_V2_Payload, Cell),
                 HW_Guest_Ctx_State => (HW_Guest_Ctx_State, Plan, Cell),
                 Entry_PA_Out       => Plan,
                 Payload_SHA_Out    => (HW_Guest_Mem_State, Plan, Use_V2_Payload, Cell)),
     Pre     => Scrub_Plan_Covers_Required_Regions (Plan)
                and then (not Ghost_Boot_Published or else Ghost_Lock_Held),
     Post    => Ghost_Payload_Map =
                  (Ghost_Payload_Map'Old with delta Cell => True)
                and then Ghost_Payload_Loaded (Cell)
                and then Entry_PA_Out =
                           Expected_Cell_Frame_PA (Current_Target_Arch, Plan.Code_Frame)
                and then (Entry_PA_Out mod Frame_Size_Bytes) = 0
                and then Is_4K_Aligned_48Bit_PA (Entry_PA_Out);

   --  Frame-bounded read of a cell's persistent arena counter (+8 bytes in Data_Frame)
   --  for non-cooperative workload progress telemetry without raw address access.
   function HW_Read_Cell_Arena_Counter
     (Data_Frame : Allocatable_Frame_Index) return Unsigned_64
   with
     Volatile_Function,
     Global => HW_Guest_Mem_State;

   --  Frame-bounded read of a cell's SIMD context integrity sentinel (+16 bytes in Data_Frame).
   function HW_Read_Cell_SIMD_Status
     (Data_Frame : Allocatable_Frame_Index) return Unsigned_64
   with
     Volatile_Function,
     Global => HW_Guest_Mem_State;

   --  ======================================================================
   --  6. Hardware World-Switch (Dedicated Unbounded & Timer-Preempted Quantum)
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
   with
     Global  => (In_Out   => (HW_Guest_Ctx_State, HW_Guest_Mem_State, HW_Platform_State),
                 Input    => HW_MMU_State,
                 Proof_In => HW_Lock_State),
     Depends => (HW_Guest_Ctx_State => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Core, Cell, Inject_Ret, Ret_Val0, Ret_Val1, Quantum_Ticks),
                 HW_Guest_Mem_State => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Core, Cell, Inject_Ret, Ret_Val0, Ret_Val1, Quantum_Ticks),
                 HW_Platform_State  => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Core, Cell, Inject_Ret, Ret_Val0, Ret_Val1, Quantum_Ticks),
                 Guest_Elapsed_Out  => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Core, Cell, Inject_Ret, Ret_Val0, Ret_Val1, Quantum_Ticks),
                 Ctx_Overhead_Out   => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Core, Cell, Inject_Ret, Ret_Val0, Ret_Val1, Quantum_Ticks),
                 Exit_Info          => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Core, Cell, Inject_Ret, Ret_Val0, Ret_Val1, Quantum_Ticks)),
     Pre     => not Ghost_Lock_Held
                and then Ghost_Boot_Published
                and then Ghost_S2_Installed (Cell)
                and then Ghost_Payload_Loaded (Cell),
     Post    => Ghost_Payload_Map = Ghost_Payload_Map'Old
                and then Ghost_Boot_Published;

   procedure HW_Run_Guest_Step
     (Cell      : Cell_ID;
      Ret_Val0  : Unsigned_64;
      Ret_Val1  : Unsigned_64;
      Exit_Info : out Guest_Exit_Info)
   with
     Global  => (In_Out   => (HW_Guest_Ctx_State, HW_Guest_Mem_State, HW_Platform_State),
                 Input    => HW_MMU_State,
                 Proof_In => HW_Lock_State),
     Depends => (HW_Guest_Ctx_State => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Cell, Ret_Val0, Ret_Val1),
                 HW_Guest_Mem_State => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Cell, Ret_Val0, Ret_Val1),
                 HW_Platform_State  => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Cell, Ret_Val0, Ret_Val1),
                 Exit_Info          => (HW_Guest_Ctx_State, HW_Guest_Mem_State,
                                        HW_Platform_State, HW_MMU_State,
                                        Cell, Ret_Val0, Ret_Val1)),
     Pre     => not Ghost_Lock_Held
                and then Ghost_Boot_Published
                and then Ghost_S2_Installed (Cell)
                and then Ghost_Payload_Loaded (Cell),
     Post    => Ghost_Payload_Map = Ghost_Payload_Map'Old
                and then Ghost_Boot_Published;

   procedure HW_Poweroff
   with
     Global => null,
     No_Return;

end NakedHyper_HW;
