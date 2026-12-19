pragma SPARK_Mode (On);

with Interfaces; use Interfaces;

package NakedHyper_Types is

   --  System-wide bounded static capacities (Zero dynamic heap)
   --  Scaled to 104 cells so 100 x 0.01 CPU fractional cells + dedicated cells
   --  fit statically within the 248 allocatable 2 MiB frames (8..255).
   Max_Cells                  : constant := 104;
   Max_Cores                  : constant := 16;
   Max_Frames                 : constant := 256; --  256 x 2 MiB = 512 MiB window
   Hypervisor_Reserved_Frames : constant := 8;   --  0 .. 16 MiB owned strictly by EL2/SVM
   Frame_Size_Bytes           : constant Unsigned_64 := 16#0020_0000#; --  2 MiB block
   Max_Devices                : constant := 16;
   Max_Bus_Channels           : constant := 8;
   Bus_Ring_Capacity          : constant := 16;
   Bus_Msg_Max_Bytes          : constant := 128;

   subtype Cell_ID is Positive range 1 .. Max_Cells;
   subtype Opt_Cell_ID is Natural range 0 .. Max_Cells;
   No_Cell : constant Opt_Cell_ID := 0;

   subtype Core_ID is Natural range 0 .. Max_Cores - 1;
   Hypervisor_BSP_Core : constant Core_ID := 0;
   Max_Guest_Cores     : constant := Max_Cores - 1;
   subtype Guest_Core_ID is Core_ID range 1 .. Max_Guest_Cores;
   subtype Opt_Core_ID is Integer range -1 .. Max_Cores - 1;
   No_Core : constant Opt_Core_ID := -1;

   --  Per-core execution modes: Dedicated 1:1 pinning vs. Fractional sharing
   type Core_Exec_Mode is
     (Core_Unassigned,
      Core_Dedicated,
      Core_Fractional);

   --  Fixed-Point Integer CPU Share Accounting (Zero floating-point arithmetic!)
   --  1 centi-CPU unit = 0.01 CPU; 100 centi-CPU units = 1.00 physical CPU core.
   Max_CPU_Share_Units : constant := 100;
   subtype CPU_Share_Units      is Natural  range 0 .. Max_CPU_Share_Units;
   subtype Valid_Cell_CPU_Share is Positive range 1 .. Max_CPU_Share_Units;
   subtype Reserve_CPU_Share    is Natural  range 0 .. Max_CPU_Share_Units - 1;

   --  Scheduling Period & Monotonic Hardware Timer Bounds (64-bit Signed Integer
   --  Ticks: maps directly to native 64-bit registers AND Why3 mathematical Int!)
   Max_Monotonic_Ticks : constant Long_Long_Integer := 4_000_000_000_000_000_000;
   subtype Monotonic_Ticks is Long_Long_Integer range 0 .. Max_Monotonic_Ticks;

   Min_Sched_Period_Us : constant Long_Long_Integer := 100;            --  100 us
   Max_Sched_Period_Us : constant Long_Long_Integer := 1_000_000;      --  1 s
   subtype Sched_Period_Us is Long_Long_Integer range Min_Sched_Period_Us .. Max_Sched_Period_Us;

   Min_HW_Timer_Hz     : constant Long_Long_Integer := 1_000_000;      --  1 MHz
   Max_HW_Timer_Hz     : constant Long_Long_Integer := 10_000_000_000; --  10 GHz
   subtype Valid_HW_Timer_Hz is Long_Long_Integer range Min_HW_Timer_Hz .. Max_HW_Timer_Hz;

   Max_Period_Ticks    : constant Long_Long_Integer := 10_000_000_000; --  1 s @ 10 GHz
   subtype Budget_Ticks          is Long_Long_Integer range 0 .. Max_Period_Ticks;
   subtype Positive_Budget_Ticks is Long_Long_Integer range 1 .. Max_Period_Ticks;

   function Clamp_HW_Counter (Raw : Unsigned_64) return Monotonic_Ticks is
     (if Raw <= Unsigned_64 (Max_Monotonic_Ticks)
      then Monotonic_Ticks (Raw)
      else Max_Monotonic_Ticks);

   --  Per-Core Temporal Scheduler States
   type Sched_Cell_State is
     (Sched_Unregistered,
      Sched_Stopped,
      Sched_Runnable,
      Sched_Running,
      Sched_Blocked,
      Sched_Throttled,
      Sched_Faulted);

   subtype Frame_Index is Natural range 0 .. Max_Frames - 1;
   subtype Hypervisor_Frame_Index is Frame_Index range 0 .. Hypervisor_Reserved_Frames - 1;
   subtype Allocatable_Frame_Index is Frame_Index range Hypervisor_Reserved_Frames .. Max_Frames - 1;

   subtype Device_ID is Positive range 1 .. Max_Devices;
   subtype Channel_ID is Positive range 1 .. Max_Bus_Channels;

   type Status_Code is
     (Status_OK,
      Status_Invalid_State,
      Status_Resource_Busy,
      Status_Out_Of_Capacity,
      Status_Permission_Denied,
      Status_DMA_Not_Quiesced,
      Status_Not_Scrubbed,
      Status_Auth_Failed,
      Status_Manifest_Invalid,
      Status_Replay_Detected,
      Status_Rollback_Blocked,
      Status_Would_Block,
      Status_Channel_Reset);

   --  Hardware W^X-by-construction permission model: RWX cannot be represented.
   type Mem_Perm is (Perm_None, Perm_RO, Perm_RW, Perm_RX);

   function Is_Writable (P : Mem_Perm) return Boolean is (P = Perm_RW);
   function Is_Executable (P : Mem_Perm) return Boolean is (P = Perm_RX);
   function Is_WX_Compliant (P : Mem_Perm) return Boolean is
     (not (Is_Writable (P) and then Is_Executable (P)))
   with
     Post => Is_WX_Compliant'Result = True;

   type Mem_Attr is (Mem_Normal_WB, Mem_Device_MMIO);

   type Frame_Owner_Kind is (Frame_Free, Frame_Hypervisor, Frame_Cell);

   type Cell_State is
     (Cell_Unconfigured,
      Cell_Stopped,
      Cell_Running,
      Cell_Faulted,
      Cell_Restarting);

   type Target_Arch is (Arch_ARM64_EL2, Arch_X86_64_SVM);

   subtype Byte is Unsigned_8;
   type Byte_Array is array (Positive range <>) of Byte;
   subtype Bytes_32 is Byte_Array (1 .. 32);
   subtype Bytes_64 is Byte_Array (1 .. 64);
   subtype Bus_Payload is Byte_Array (1 .. Bus_Msg_Max_Bytes);
   subtype Bus_Payload_Len is Natural range 0 .. Bus_Msg_Max_Bytes;

   procedure Zeroize_Bytes (Buf : out Byte_Array)
   with
     Global => null,
     Post   => (for all I in Buf'Range => Buf (I) = 0);

   function Constant_Time_Eq_32 (A, B : Bytes_32) return Boolean
   with
     Global => null,
     Post   => Constant_Time_Eq_32'Result = (A = B);

   function Frame_To_Phys_Addr (F : Frame_Index) return Unsigned_64 is
     (Unsigned_64 (F) * Frame_Size_Bytes)
   with
     Post => (Frame_To_Phys_Addr'Result mod Frame_Size_Bytes) = 0
             and then Frame_To_Phys_Addr'Result <= Unsigned_64 (Max_Frames - 1) * Frame_Size_Bytes;

end NakedHyper_Types;
