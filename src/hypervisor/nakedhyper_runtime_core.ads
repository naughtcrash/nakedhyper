pragma SPARK_Mode (On);

with Interfaces;            use Interfaces;
with NakedHyper_Types;      use NakedHyper_Types;
with NakedHyper_Partitions; use NakedHyper_Partitions;
with NakedHyper_S2MMU;      use NakedHyper_S2MMU;
with NakedHyper_IOMMU;      use NakedHyper_IOMMU;
with NakedHyper_Bus;        use NakedHyper_Bus;
with NakedHyper_Crypto;     use NakedHyper_Crypto;
with NakedHyper_Lifecycle;  use NakedHyper_Lifecycle;
with NakedHyper_Control;    use NakedHyper_Control;
with NakedHyper_Arch_Spec;  use NakedHyper_Arch_Spec;
with NakedHyper_Sched;      use NakedHyper_Sched;

package NakedHyper_Runtime_Core is

   --  ======================================================================
   --  1. Pinned Root Provider Ed25519 Public Key (NO Private Seed in TCB!)
   --  ======================================================================
   Pinned_Provider_PK : constant Bytes_32 :=
     (16#38#, 16#06#, 16#BF#, 16#91#, 16#00#, 16#D7#, 16#64#, 16#5D#,
      16#BE#, 16#BA#, 16#8D#, 16#E8#, 16#C9#, 16#96#, 16#87#, 16#27#,
      16#A6#, 16#EA#, 16#53#, 16#DD#, 16#82#, 16#29#, 16#A3#, 16#80#,
      16#98#, 16#6B#, 16#04#, 16#7E#, 16#95#, 16#71#, 16#88#, 16#3F#);

   --  ======================================================================
   --  2. Pure Verified Hexadecimal, Decimal & Token Codecs
   --  ======================================================================
   subtype U64_Dec_Buffer is String (1 .. 20);
   subtype Hex64_String   is String (1 .. 18);
   subtype Hex_Byte_Pair  is String (1 .. 2);

   function Is_Hex_Digit (C : Character) return Boolean is
     (C in '0' .. '9' | 'A' .. 'F' | 'a' .. 'f');

   function Is_Upper_Hex_Digit (C : Character) return Boolean is
     (C in '0' .. '9' | 'A' .. 'F');

   function Hex_Val (C : Character) return Integer
   with
     Global => null,
     Post   => Hex_Val'Result in -1 .. 15
               and then (Is_Hex_Digit (C) = (Hex_Val'Result >= 0))
               and then (if C in '0' .. '9' then
                            Hex_Val'Result = Character'Pos (C) - Character'Pos ('0')
                         elsif C in 'A' .. 'F' then
                            Hex_Val'Result = 10 + Character'Pos (C) - Character'Pos ('A')
                         elsif C in 'a' .. 'f' then
                            Hex_Val'Result = 10 + Character'Pos (C) - Character'Pos ('a')
                         else
                            Hex_Val'Result = -1);

   function Encode_Hex_Byte (B : Byte) return Hex_Byte_Pair
   with
     Global => null,
     Post   => Is_Upper_Hex_Digit (Encode_Hex_Byte'Result (1))
               and then Is_Upper_Hex_Digit (Encode_Hex_Byte'Result (2))
               and then Hex_Val (Encode_Hex_Byte'Result (1)) * 16 +
                        Hex_Val (Encode_Hex_Byte'Result (2)) = Integer (B);

   function Format_Hex64 (V : Unsigned_64) return Hex64_String
   with
     Global => null,
     Post   => Format_Hex64'Result (1) = '0'
               and then Format_Hex64'Result (2) = 'x'
               and then (for all I in 3 .. 18 =>
                           Is_Upper_Hex_Digit (Format_Hex64'Result (I)));

   procedure Format_U64
     (V         : Unsigned_64;
      Buf_Out   : out U64_Dec_Buffer;
      First_Out : out Positive)
   with
     Global => null,
     Post   => First_Out in U64_Dec_Buffer'Range
               and then (for all I in First_Out .. U64_Dec_Buffer'Last =>
                           Buf_Out (I) in '0' .. '9')
               and then (if V = 0 then
                            First_Out = 20 and then Buf_Out (20) = '0');

   type Hex_Decode_Status is
     (Hex_Decode_OK,
      Hex_Decode_Bad_Len,
      Hex_Decode_Bad_Char);

   procedure Decode_Signed_Hex_Frame
     (Hex_Str     : String;
      Frame_Out   : out Byte_Array;
      Raw_Len_Out : out Natural;
      Decode_St   : out Hex_Decode_Status)
   with
     Global => null,
     Pre    => Frame_Out'First = 1
               and then Frame_Out'Last = Max_Signed_Ctrl_Len
               and then Hex_Str'Last < Integer'Last - 2,
     Post   => (if Decode_St = Hex_Decode_OK then
                   Hex_Str'Length mod 2 = 0
                   and then Raw_Len_Out = Hex_Str'Length / 2
                   and then Raw_Len_Out in 1 .. Max_Signed_Ctrl_Len
                else
                   Raw_Len_Out = 0
                   and then (for all I in Frame_Out'Range => Frame_Out (I) = 0));

   function State_Name (S : Cell_State) return String
   with
     Global => null,
     Post   => State_Name'Result'First = 1
               and then State_Name'Result'Length in 7 .. 10;

   function Sched_State_Name (S : Sched_Cell_State) return String
   with
     Global => null,
     Post   => Sched_State_Name'Result'First = 1
               and then Sched_State_Name'Result'Length in 5 .. 9;

   function Core_Mode_Name (M : Core_Exec_Mode) return String
   with
     Global => null,
     Post   => Core_Mode_Name'Result'First = 1
               and then Core_Mode_Name'Result'Length in 9 .. 10;

   function Status_Name (S : Status_Code) return String
   with
     Global => null,
     Post   => Status_Name'Result'First = 1
               and then Status_Name'Result'Length in 2 .. 17;

   --  ======================================================================
   --  3. Bounded Serial Line Framing & Control-Plane Command Parser
   --  ======================================================================
   Max_Serial_Line_Len : constant := 768;
   subtype Serial_Line_Range is Natural range 0 .. Max_Serial_Line_Len;

   type Serial_Line_Accumulator is record
      Buf : String (1 .. Max_Serial_Line_Len) := (others => ' ');
      Len : Serial_Line_Range                 := 0;
   end record;

   procedure Feed_Serial_Char
     (Acc          : in out Serial_Line_Accumulator;
      Ch           : Character;
      Line_Out     : out String;
      Line_Len_Out : out Serial_Line_Range;
      Line_Ready   : out Boolean)
   with
     Global => null,
     Pre    => Line_Out'First = 1 and then Line_Out'Last = Max_Serial_Line_Len,
     Post   => (if Line_Ready then
                   Line_Len_Out in 1 .. Max_Serial_Line_Len
                   and then Acc.Len = 0
                else
                   Line_Len_Out = 0);

   type Parsed_Serial_Kind is
     (Serial_Cmd_Empty,
      Serial_Cmd_Ping,
      Serial_Cmd_Status,
      Serial_Cmd_Sched_Status,
      Serial_Cmd_Cell_Status,
      Serial_Cmd_Signed_Hex,
      Serial_Cmd_Diag_Inject_Fault,
      Serial_Cmd_Diag_Poweroff,
      Serial_Cmd_Rejected_Prod_Policy,
      Serial_Cmd_Unknown);

   procedure Parse_Serial_Line
     (Line                : String;
      Allow_Unsigned_Diag : Boolean;
      Allow_Fault_Inject  : Boolean;
      Kind_Out            : out Parsed_Serial_Kind;
      Hex_First_Out       : out Positive;
      Hex_Last_Out        : out Natural;
      Fault_Cell_Out      : out Cell_ID)
   with
     Global => null,
     Pre    => Line'Last < Integer'Last - 16,
     Post   => (if Line'Length = 0 then
                   Kind_Out = Serial_Cmd_Empty)
               and then (if not Allow_Unsigned_Diag then
                            Kind_Out not in Serial_Cmd_Diag_Inject_Fault | Serial_Cmd_Diag_Poweroff)
               and then (if not Allow_Fault_Inject then
                            Kind_Out /= Serial_Cmd_Diag_Inject_Fault)
               and then (if Kind_Out = Serial_Cmd_Sched_Status then
                            Fault_Cell_Out in 1 .. Cell_ID (Max_Guest_Cores))
               and then (if Kind_Out = Serial_Cmd_Signed_Hex then
                            Hex_First_Out >= Line'First
                            and then Hex_Last_Out = Line'Last
                            and then Hex_First_Out <= Hex_Last_Out);

   --  ======================================================================
   --  4. Multi-Core Execution Lease, Scheduler Coupling & Runtime State
   --  ======================================================================
   type Cell_Telemetry is record
      Ticks              : Unsigned_64 := 0;
      Arena_Value        : Unsigned_64 := 0;
      Running_Ver        : Unsigned_64 := 0;
      Bus_Rx_Cnt         : Unsigned_64 := 0;
      Bus_Rx_Bytes       : Unsigned_64 := 0;
      Last_Rx_Byte       : Byte        := 0;
      Bus_Resets         : Unsigned_64 := 0;
      Inject_Next        : Boolean     := False;
      NonCoop_Mode       : Boolean     := False;
      Pending_Ret_Inject : Boolean     := False;
      Next_Ret0          : Unsigned_64 := 0;
      Next_Ret1          : Unsigned_64 := 0;
   end record;

   Empty_Telemetry : constant Cell_Telemetry :=
     (Ticks              => 0,
      Arena_Value        => 0,
      Running_Ver        => 0,
      Bus_Rx_Cnt         => 0,
      Bus_Rx_Bytes       => 0,
      Last_Rx_Byte       => 0,
      Bus_Resets         => 0,
      Inject_Next        => False,
      NonCoop_Mode       => False,
      Pending_Ret_Inject => False,
      Next_Ret0          => 0,
      Next_Ret1          => 0);

   type Telemetry_Array is array (Cell_ID) of Cell_Telemetry;

   type Cell_Execution_Lease is record
      Active      : Boolean       := False;
      Owner_Core  : Guest_Core_ID := 1;
      Lease_Epoch : Unsigned_64   := 0;
   end record;

   type Execution_Lease_Array is array (Cell_ID) of Cell_Execution_Lease;
   type Core_Scheduler_Array  is array (Guest_Core_ID) of Core_Scheduler;
   type Core_Pause_Array      is array (Guest_Core_ID) of Boolean;

   type Runtime_Context is record
      H           : Hypervisor_State;
      Schedulers  : Core_Scheduler_Array;
      Core_Paused : Core_Pause_Array := (others => False);
      Telemetry   : Telemetry_Array;
      Leases      : Execution_Lease_Array;
      Arch        : Target_Arch      := Arch_ARM64_EL2;
      Sha_V1      : Bytes_32         := (others => 0);
      Sha_V2      : Bytes_32         := (others => 0);
   end record;

   function Lease_Invariant
     (C     : Cell_ID;
      Lease : Cell_Execution_Lease;
      H     : Hypervisor_State) return Boolean
   is
     (if Lease.Active then
         Cell_Authorized_On_Core (H.Partitions, C, Lease.Owner_Core)
         and then Lease.Lease_Epoch >= 1
         and then Lease.Lease_Epoch <= H.Cells (C).Epoch);

   function Core_Scheduler_Coupled
     (Core   : Guest_Core_ID;
      S      : Core_Scheduler;
      P      : Partition_Table;
      Leases : Execution_Lease_Array) return Boolean
   is
     (Scheduler_Well_Formed (S)
      and then
      (if P.Core_Modes (Core) = Core_Fractional then
          S.Configured
          and then S.Mode = Core_Fractional
          and then (for all C in Cell_ID =>
                      (if S.Entries (C).State /= Sched_Unregistered then
                          Cell_Shares_Core_Fractionally (P, C, Core)))
          and then (for all C in Cell_ID =>
                      (if Leases (C).Active and then Leases (C).Owner_Core = Core then
                          S.Active_Cell = C))
          and then (if S.Active_Cell /= No_Cell then
                       Leases (S.Active_Cell).Active
                       and then Leases (S.Active_Cell).Owner_Core = Core)
       else
          S.Active_Cell = No_Cell));

   function Runtime_Well_Formed (RT : Runtime_Context) return Boolean is
     (Hypervisor_Well_Formed (RT.H)
      and then (for all C in Cell_ID =>
                   Lease_Invariant (C, RT.Leases (C), RT.H))
      and then (for all K in Guest_Core_ID =>
                   Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, RT.Leases)));

   function Cell_Execution_Quiesced
     (RT   : Runtime_Context;
      Cell : Cell_ID) return Boolean
   is
     (not RT.Leases (Cell).Active
      and then All_Cell_Devices_Quiesced (RT.H.IOMMU, Cell));

   function Core_Execution_Quiesced
     (RT   : Runtime_Context;
      Core : Guest_Core_ID) return Boolean
   is
     (RT.Schedulers (Core).Active_Cell = No_Cell
      and then (for all C in Cell_ID =>
                   not (RT.Leases (C).Active and then RT.Leases (C).Owner_Core = Core)));

   --  Property P4 (Runtime Level): At most one cell holds an active execution
   --  lease on any physical core across both Dedicated and Fractional modes.
   procedure Theorem_No_Simultaneous_Core_Execution
     (RT : Runtime_Context;
      C1 : Cell_ID;
      C2 : Cell_ID)
   with
     Ghost,
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then RT.Leases (C1).Active
               and then RT.Leases (C2).Active
               and then RT.Leases (C1).Owner_Core = RT.Leases (C2).Owner_Core,
     Post   => C1 = C2;

   function Resolve_Owned_Cell_For_Core
     (P    : Partition_Table;
      Core : Guest_Core_ID) return Opt_Cell_ID
   with
     Global => null,
     Pre    => Partition_Well_Formed (P),
     Post   => (if Resolve_Owned_Cell_For_Core'Result in Cell_ID then
                   Cell_Owns_Core (P, Resolve_Owned_Cell_For_Core'Result, Core)
                else
                   Resolve_Owned_Cell_For_Core'Result = No_Cell
                   and then P.Core_Owners (Core) = No_Cell);

   --  Disjoint 2 MiB Code & Data Frame Mapping for all 1..Max_Cells (1..104 -> frames 8..215)
   function Cell_Code_Frame (Cell : Cell_ID) return Allocatable_Frame_Index is
     (8 + (Cell - 1) * 2);

   function Cell_Data_Frame (Cell : Cell_ID) return Allocatable_Frame_Index is
     (9 + (Cell - 1) * 2);

   procedure Init_Runtime_State
     (RT       : out Runtime_Context;
      Arch     : Target_Arch;
      Sha_V1   : Bytes_32;
      Sha_V2   : Bytes_32;
      Entry_1  : Unsigned_64;
      Entry_2  : Unsigned_64;
      S2_Cell1 : out S2_L2_Table;
      S2_Cell2 : out S2_L2_Table;
      Status   : out Status_Code)
   with
     Global => null,
     Post   => Runtime_Well_Formed (RT)
               and then RT.H.Provider_PK = Pinned_Provider_PK
               and then (for all C in Cell_ID => not RT.Leases (C).Active)
               and then S2_Table_Hardware_Safe (S2_Cell1, Arch)
               and then S2_Table_Hardware_Safe (S2_Cell2, Arch)
               and then (if Status = Status_OK then
                            RT.H.Cells (1).State = Cell_Running
                            and then RT.H.Cells (2).State = Cell_Running
                            and then RT.H.Cells (1).Epoch = 1
                            and then RT.H.Cells (2).Epoch = 1
                            and then RT.H.Cells (1).Installed_Seq = 1
                            and then RT.H.Cells (2).Installed_Seq = 1
                            and then Cell_Owns_Core (RT.H.Partitions, 1, 1)
                            and then Cell_Owns_Core (RT.H.Partitions, 2, 2)
                            and then Cell_Owns_Frame (RT.H.Partitions, 1, 8)
                            and then Cell_Owns_Frame (RT.H.Partitions, 1, 9)
                            and then Cell_Owns_Frame (RT.H.Partitions, 2, 10)
                            and then Cell_Owns_Frame (RT.H.Partitions, 2, 11));

   --  ======================================================================
   --  5. Dedicated & Fractional Execution Lease Acquisition & Slice Commit
   --  ======================================================================

   --  Legacy Dedicated-Mode lease acquisition (preserved 100% compatible with
   --  existing host unit & 5,000-step concurrency tests).
   procedure Acquire_Guest_Step_Lease
     (RT              : in out Runtime_Context;
      Core            : Guest_Core_ID;
      Can_Run_Out     : out Boolean;
      Cell_Out        : out Cell_ID;
      Lease_Epoch_Out : out Unsigned_64;
      Ret0_Out        : out Unsigned_64;
      Ret1_Out        : out Unsigned_64)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT),
     Post   => Runtime_Well_Formed (RT)
               and then RT.H = RT'Old.H
               and then RT.Telemetry = RT'Old.Telemetry
               and then (if Can_Run_Out then
                            Cell_Owns_Core (RT.H.Partitions, Cell_Out, Core)
                            and then RT.H.Cells (Cell_Out).State = Cell_Running
                            and then RT.Leases (Cell_Out).Active
                            and then RT.Leases (Cell_Out).Owner_Core = Core
                            and then Lease_Epoch_Out = RT.H.Cells (Cell_Out).Epoch
                            and then Lease_Epoch_Out >= 1
                            and then (for all Other in Cell_ID =>
                                        (if Other /= Cell_Out then
                                            RT.Leases (Other) = RT'Old.Leases (Other)))
                         else
                            RT = RT'Old);

   --  Unified Dedicated + Fractional lease & quantum dispatcher:
   --    - Dedicated Mode: Quantum_Out = 0 (zero periodic timer / context-switch overhead)
   --    - Fractional Mode: Replenishes due period, syncs lifecycle, dispatches next cell
   --      with hardware preemption budget Quantum_Out >= 1!
   procedure Acquire_Scheduled_Step_Lease
     (RT              : in out Runtime_Context;
      Core            : Guest_Core_ID;
      Now_Tick        : Monotonic_Ticks;
      Can_Run_Out     : out Boolean;
      Cell_Out        : out Cell_ID;
      Lease_Epoch_Out : out Unsigned_64;
      Quantum_Out     : out Budget_Ticks;
      Inject_Ret_Out  : out Boolean;
      Ret0_Out        : out Unsigned_64;
      Ret1_Out        : out Unsigned_64)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then Now_Tick <= Max_Monotonic_Ticks - 2 * Max_Period_Ticks,
     Post   => Runtime_Well_Formed (RT)
               and then RT.H = RT'Old.H
               and then (if Can_Run_Out then
                            Cell_Authorized_On_Core (RT.H.Partitions, Cell_Out, Core)
                            and then RT.H.Cells (Cell_Out).State = Cell_Running
                            and then RT.Leases (Cell_Out).Active
                            and then RT.Leases (Cell_Out).Owner_Core = Core
                            and then Lease_Epoch_Out = RT.H.Cells (Cell_Out).Epoch
                            and then Lease_Epoch_Out >= 1
                            and then (if RT.H.Partitions.Core_Modes (Core) = Core_Dedicated then
                                         Quantum_Out = 0
                                      else
                                         Quantum_Out >= 1)
                            and then (for all Other in Cell_ID =>
                                        (if Other /= Cell_Out then
                                            RT.Leases (Other) = RT'Old.Leases (Other)))
                         else
                            RT.Leases = RT'Old.Leases);

   procedure Commit_Scheduled_Step_Exit
     (RT                   : in out Runtime_Context;
      Core                 : Guest_Core_ID;
      Cell                 : Cell_ID;
      Lease_Epoch          : Unsigned_64;
      Elapsed_Guest_Ticks  : Monotonic_Ticks;
      Ctx_Overhead_Ticks   : Monotonic_Ticks;
      Sched_Overhead_Ticks : Monotonic_Ticks;
      Ex                   : Guest_Exit_Info;
      Allow_Fault_Inject   : Boolean;
      Stale_Dropped_Out    : out Boolean;
      Fault_Trapped_Out    : out Boolean)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then RT.Leases (Cell).Active
               and then RT.Leases (Cell).Owner_Core = Core
               and then RT.H.Cells (Cell).Fault_Count < Unsigned_64'Last,
     Post   => Runtime_Well_Formed (RT)
               and then not RT.Leases (Cell).Active
               and then RT.H.Partitions = RT'Old.H.Partitions
               and then RT.H.Provider_PK = RT'Old.H.Provider_PK
               and then RT.H.Last_Nonce = RT'Old.H.Last_Nonce
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               RT.Leases (Other) = RT'Old.Leases (Other)
                               and then RT.H.Cells (Other) = RT'Old.H.Cells (Other)
                               and then RT.Telemetry (Other) = RT'Old.Telemetry (Other)))
               and then
               (if RT'Old.H.Cells (Cell).State /= Cell_Running
                  or else RT'Old.H.Cells (Cell).Epoch /= Lease_Epoch
                then
                   Stale_Dropped_Out
                   and then not Fault_Trapped_Out
                   and then RT.H = RT'Old.H
                   and then RT.Telemetry = RT'Old.Telemetry
                elsif Ex.Kind in Exit_Stage2_Violation | Exit_Unexpected_Trap then
                   not Stale_Dropped_Out
                   and then Fault_Trapped_Out
                   and then RT.H.Cells (Cell).State = Cell_Faulted
                   and then Cell_Execution_Quiesced (RT, Cell)
                else
                   not Stale_Dropped_Out
                   and then not Fault_Trapped_Out
                   and then RT.H.Cells (Cell).State = Cell_Running
                   and then RT.H.Cells (Cell).Epoch = Lease_Epoch);

   procedure Commit_Guest_Step_Exit
     (RT                 : in out Runtime_Context;
      Core               : Guest_Core_ID;
      Cell               : Cell_ID;
      Lease_Epoch        : Unsigned_64;
      Ex                 : Guest_Exit_Info;
      Allow_Fault_Inject : Boolean;
      Stale_Dropped_Out  : out Boolean;
      Fault_Trapped_Out  : out Boolean)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then RT.Leases (Cell).Active
               and then RT.Leases (Cell).Owner_Core = Core
               and then RT.H.Cells (Cell).Fault_Count < Unsigned_64'Last,
     Post   => Runtime_Well_Formed (RT)
               and then not RT.Leases (Cell).Active
               and then RT.H.Partitions = RT'Old.H.Partitions
               and then RT.H.Provider_PK = RT'Old.H.Provider_PK
               and then RT.H.Last_Nonce = RT'Old.H.Last_Nonce
               and then (for all Other in Cell_ID =>
                           (if Other /= Cell then
                               RT.Leases (Other) = RT'Old.Leases (Other)
                               and then RT.H.Cells (Other) = RT'Old.H.Cells (Other)
                               and then RT.Telemetry (Other) = RT'Old.Telemetry (Other)))
               and then
               (if RT'Old.H.Cells (Cell).State /= Cell_Running
                  or else RT'Old.H.Cells (Cell).Epoch /= Lease_Epoch
                then
                   Stale_Dropped_Out
                   and then not Fault_Trapped_Out
                   and then RT.H = RT'Old.H
                   and then RT.Telemetry = RT'Old.Telemetry
                elsif Ex.Kind in Exit_Stage2_Violation | Exit_Unexpected_Trap then
                   not Stale_Dropped_Out
                   and then Fault_Trapped_Out
                   and then RT.H.Cells (Cell).State = Cell_Faulted
                   and then Cell_Execution_Quiesced (RT, Cell)
                else
                   not Stale_Dropped_Out
                   and then not Fault_Trapped_Out
                   and then RT.H.Cells (Cell).State = Cell_Running
                   and then RT.H.Cells (Cell).Epoch = Lease_Epoch);

   --  ======================================================================
   --  6. Dynamic Topology, Core Scheduling & Multi-Cell Admission Control
   --  ======================================================================

   procedure Set_Core_Admin_Pause
     (RT     : in out Runtime_Context;
      Core   : Guest_Core_ID;
      Paused : Boolean)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT),
     Post   => Runtime_Well_Formed (RT)
               and then RT.Core_Paused (Core) = Paused
               and then RT.H = RT'Old.H
               and then RT.Leases = RT'Old.Leases
               and then RT.Schedulers = RT'Old.Schedulers;

   procedure Record_Core_Idle_Ticks
     (RT         : in out Runtime_Context;
      Core       : Guest_Core_ID;
      Idle_Ticks : Monotonic_Ticks)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT),
     Post   => Runtime_Well_Formed (RT)
               and then RT.H = RT'Old.H
               and then RT.Leases = RT'Old.Leases;

   procedure Abort_Active_Lease
     (RT   : in out Runtime_Context;
      Core : Guest_Core_ID;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT),
     Post   => Runtime_Well_Formed (RT)
               and then (if RT'Old.Leases (Cell).Active
                            and then RT'Old.Leases (Cell).Owner_Core = Core
                         then not RT.Leases (Cell).Active);

   procedure Reset_Runtime_Topology (RT : in out Runtime_Context)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then (for all C in Cell_ID => not RT.Leases (C).Active),
     Post   => Runtime_Well_Formed (RT)
               and then RT.H.Provider_PK = RT'Old.H.Provider_PK
               and then RT.H.Last_Nonce = RT'Old.H.Last_Nonce
               and then (for all C in Cell_ID =>
                           not RT.Leases (C).Active
                           and then RT.H.Cells (C).State = Cell_Unconfigured)
               and then (for all K in Guest_Core_ID =>
                           RT.H.Partitions.Core_Modes (K) = Core_Unassigned
                           and then not RT.Schedulers (K).Configured);

   procedure Configure_Runtime_Core_Schedule
     (RT       : in out Runtime_Context;
      Req      : Verified_Sched_Request;
      Timer_Hz : Valid_HW_Timer_Hz;
      Now_Tick : Monotonic_Ticks;
      Status   : out Status_Code)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then Req.Mode in Core_Dedicated | Core_Fractional
               and then Now_Tick <= Max_Monotonic_Ticks - 2 * Max_Period_Ticks,
     Post   => Runtime_Well_Formed (RT)
               and then RT.H.Provider_PK = RT'Old.H.Provider_PK
               and then RT.H.Last_Nonce = RT'Old.H.Last_Nonce
               and then RT.Leases = RT'Old.Leases
               and then (if Status = Status_OK then
                            (if Req.Mode = Core_Fractional then
                                RT.H.Partitions.Core_Modes (Req.Target_Core) = Core_Fractional
                                and then RT.Schedulers (Req.Target_Core).Configured
                                and then RT.Schedulers (Req.Target_Core).Mode = Core_Fractional
                             else
                                RT.H.Partitions.Core_Modes (Req.Target_Core) = Core_Unassigned));

   procedure Prepare_Admitted_Cell_Load
     (RT       : Runtime_Context;
      Req      : Verified_Sched_Request;
      Plan_Out : out Cell_Scrub_Plan;
      Status   : out Status_Code)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT),
     Post   => (if Status = Status_OK then
                   RT.H.Cells (Req.Target_Cell).State = Cell_Unconfigured
                   and then not RT.Leases (Req.Target_Cell).Active
                   and then RT.H.Partitions.Cell_Cores (Req.Target_Cell) = No_Core
                   and then Plan_Out.Code_Frame = Cell_Code_Frame (Req.Target_Cell)
                   and then Plan_Out.Data_Frame = Cell_Data_Frame (Req.Target_Cell)
                   and then Scrub_Plan_Covers_Required_Regions (Plan_Out));

   procedure Commit_Admitted_Cell
     (RT                : in out Runtime_Context;
      Req               : Verified_Sched_Request;
      Target_HW_Arch    : Target_Arch;
      Actual_Entry_PA   : Unsigned_64;
      Actual_Loaded_SHA : Bytes_32;
      S2_Table_Out      : out S2_L2_Table;
      Status            : out Status_Code)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then not RT.Leases (Req.Target_Cell).Active
               and then RT.Schedulers (Req.Target_Core).Active_Cell = No_Cell,
     Post   => Runtime_Well_Formed (RT)
               and then RT.H.Provider_PK = RT'Old.H.Provider_PK
               and then RT.H.Last_Nonce = RT'Old.H.Last_Nonce
               and then RT.Leases = RT'Old.Leases
               and then S2_Table_Hardware_Safe (S2_Table_Out, Target_HW_Arch)
               and then (if Status = Status_OK then
                            RT.H.Cells (Req.Target_Cell).State = Cell_Running
                            and then Cell_Authorized_On_Core
                                       (RT.H.Partitions, Req.Target_Cell, Req.Target_Core));

   procedure Set_Cell_NonCoop_Mode
     (RT     : in out Runtime_Context;
      Cell   : Cell_ID;
      Enable : Boolean)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT),
     Post   => Runtime_Well_Formed (RT)
               and then RT.H = RT'Old.H
               and then RT.Leases = RT'Old.Leases
               and then RT.Schedulers = RT'Old.Schedulers
               and then RT.Telemetry (Cell).NonCoop_Mode = Enable;

   --  ======================================================================
   --  7. Fault Arming & Verified Two-Phase Hardware Live Reload (Cells 1..104)
   --  ======================================================================

   procedure Arm_Diagnostic_Fault
     (RT                 : in out Runtime_Context;
      Cell               : Cell_ID;
      Allow_Fault_Inject : Boolean;
      Status             : out Status_Code)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT),
     Post   => Runtime_Well_Formed (RT)
               and then RT.H = RT'Old.H
               and then RT.Leases = RT'Old.Leases
               and then RT.Schedulers = RT'Old.Schedulers
               and then (if not Allow_Fault_Inject then
                            Status = Status_Permission_Denied and then RT = RT'Old
                         else
                            Status = Status_OK
                            and then RT.Telemetry (Cell).Inject_Next);

   procedure Select_Authorized_Payload
     (Requested_SHA : Bytes_32;
      Sha_V1        : Bytes_32;
      Sha_V2        : Bytes_32;
      Use_V2_Out    : out Boolean;
      Matched_Out   : out Boolean)
   with
     Global => null,
     Post   => (if Matched_Out then
                   (if Use_V2_Out then Requested_SHA = Sha_V2
                    else Requested_SHA = Sha_V1)
                else
                   Requested_SHA /= Sha_V1 and then Requested_SHA /= Sha_V2);

   procedure Prepare_Verified_Hardware_Reload
     (RT               : Runtime_Context;
      Req              : Verified_Reload_Request;
      Use_V2_Out       : out Boolean;
      Unknown_Hash_Out : out Boolean;
      Plan_Out         : out Cell_Scrub_Plan;
      Status           : out Status_Code)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then RT.H.Cells (Req.Target_Cell).State = Cell_Restarting
               and then not RT.H.Cells (Req.Target_Cell).Code_Scrubbed
               and then Cell_Execution_Quiesced (RT, Req.Target_Cell),
     Post   => (if Unknown_Hash_Out then Status /= Status_OK)
               and then
               (if Status = Status_OK then
                   not Unknown_Hash_Out
                   and then not RT.Leases (Req.Target_Cell).Active
                   and then All_Cell_Devices_Quiesced (RT.H.IOMMU, Req.Target_Cell)
                   and then Plan_Out.Code_Frame = Cell_Code_Frame (Req.Target_Cell)
                   and then Plan_Out.Data_Frame = Cell_Data_Frame (Req.Target_Cell)
                   and then Validate_Cell_Entry_PA (RT.Arch, Plan_Out.Code_Frame, Req.Entry_PA)
                   and then Scrub_Plan_Covers_Required_Regions (Plan_Out)
                   and then (if Use_V2_Out then Req.Expected_SHA256 = RT.Sha_V2
                             else Req.Expected_SHA256 = RT.Sha_V1));

   procedure Finalize_Verified_Hardware_Reload
     (RT                : in out Runtime_Context;
      Req               : Verified_Reload_Request;
      Actual_Entry_PA   : Unsigned_64;
      Actual_Loaded_SHA : Bytes_32;
      Status            : out Status_Code)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then RT.H.Cells (Req.Target_Cell).State = Cell_Restarting
               and then not RT.H.Cells (Req.Target_Cell).Code_Scrubbed
               and then Cell_Execution_Quiesced (RT, Req.Target_Cell)
               and then Req.Verified_Seq > RT.H.Cells (Req.Target_Cell).Installed_Seq
               and then RT.H.Cells (Req.Target_Cell).Epoch < Unsigned_64'Last,
     Post   => Runtime_Well_Formed (RT)
               and then RT.Leases = RT'Old.Leases
               and then RT.H.Partitions = RT'Old.H.Partitions
               and then RT.H.Provider_PK = RT'Old.H.Provider_PK
               and then RT.H.Last_Nonce = RT'Old.H.Last_Nonce
               and then (for all Other in Cell_ID =>
                           (if Other /= Req.Target_Cell then
                               RT.H.Cells (Other) = RT'Old.H.Cells (Other)
                               and then RT.Telemetry (Other) = RT'Old.Telemetry (Other)))
               and then
               (if Status = Status_OK then
                   Actual_Loaded_SHA = Req.Expected_SHA256
                   and then Actual_Entry_PA = Req.Entry_PA
                   and then RT.H.Cells (Req.Target_Cell).State = Cell_Running
                   and then RT.H.Cells (Req.Target_Cell).Epoch =
                              RT'Old.H.Cells (Req.Target_Cell).Epoch + 1
                   and then RT.H.Cells (Req.Target_Cell).Installed_Seq = Req.Verified_Seq
                else
                   RT.H.Cells (Req.Target_Cell).State = Cell_Restarting
                   and then not RT.H.Cells (Req.Target_Cell).Code_Scrubbed
                   and then Cell_Execution_Quiesced (RT, Req.Target_Cell));

end NakedHyper_Runtime_Core;
