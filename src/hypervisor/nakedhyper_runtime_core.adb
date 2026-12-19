pragma SPARK_Mode (On);

package body NakedHyper_Runtime_Core is

   Hex_Table : constant String (1 .. 16) := "0123456789ABCDEF";

   function Hex_Val (C : Character) return Integer is
   begin
      if C in '0' .. '9' then
         return Character'Pos (C) - Character'Pos ('0');
      elsif C in 'A' .. 'F' then
         return 10 + Character'Pos (C) - Character'Pos ('A');
      elsif C in 'a' .. 'f' then
         return 10 + Character'Pos (C) - Character'Pos ('a');
      else
         return -1;
      end if;
   end Hex_Val;

   function Encode_Hex_Byte (B : Byte) return Hex_Byte_Pair is
      Hi : constant Natural := Natural (Shift_Right (B, 4));
      Lo : constant Natural := Natural (B and 16#0F#);
   begin
      return (1 => Hex_Table (Hi + 1),
              2 => Hex_Table (Lo + 1));
   end Encode_Hex_Byte;

   function Format_Hex64 (V : Unsigned_64) return Hex64_String is
      Buf : Hex64_String := "0x0000000000000000";
   begin
      for I in 0 .. 15 loop
         declare
            Nib : constant Natural :=
              Natural (Shift_Right (V, (15 - I) * 4) and 16#0F#);
         begin
            Buf (3 + I) := Hex_Table (Nib + 1);
         end;
         pragma Loop_Invariant (Buf (1) = '0' and then Buf (2) = 'x');
         pragma Loop_Invariant
           (for all K in 3 .. 3 + I => Is_Upper_Hex_Digit (Buf (K)));
         pragma Loop_Invariant
           (for all K in 3 + I + 1 .. 18 => Buf (K) = '0');
      end loop;
      return Buf;
   end Format_Hex64;

   procedure Format_U64
     (V         : Unsigned_64;
      Buf_Out   : out U64_Dec_Buffer;
      First_Out : out Positive)
   is
      Tmp : Unsigned_64 := V;
      Pos : Positive    := U64_Dec_Buffer'Last;
   begin
      Buf_Out := (others => '0');
      if Tmp = 0 then
         First_Out := 20;
         return;
      end if;

      loop
         Buf_Out (Pos) :=
           Character'Val (Character'Pos ('0') + Integer (Tmp mod 10));
         Tmp := Tmp / 10;
         pragma Loop_Invariant (Pos in U64_Dec_Buffer'Range);
         pragma Loop_Invariant
           (for all K in Pos .. U64_Dec_Buffer'Last => Buf_Out (K) in '0' .. '9');
         exit when Tmp = 0 or else Pos = U64_Dec_Buffer'First;
         Pos := Pos - 1;
      end loop;

      First_Out := Pos;
   end Format_U64;

   procedure Decode_Signed_Hex_Frame
     (Hex_Str     : String;
      Frame_Out   : out Byte_Array;
      Raw_Len_Out : out Natural;
      Decode_St   : out Hex_Decode_Status)
   is
      Raw_Len : constant Natural := Hex_Str'Length / 2;
   begin
      Frame_Out   := (others => 0);
      Raw_Len_Out := 0;

      if Hex_Str'Length mod 2 /= 0
        or else Raw_Len = 0
        or else Raw_Len > Max_Signed_Ctrl_Len
      then
         Decode_St := Hex_Decode_Bad_Len;
         return;
      end if;

      for I in 1 .. Raw_Len loop
         declare
            Idx_Hi : constant Integer := Hex_Str'First + (I - 1) * 2;
            Idx_Lo : constant Integer := Idx_Hi + 1;
            Hi     : constant Integer := Hex_Val (Hex_Str (Idx_Hi));
            Lo     : constant Integer := Hex_Val (Hex_Str (Idx_Lo));
         begin
            if Hi < 0 or else Lo < 0 then
               Frame_Out := (others => 0);
               Decode_St := Hex_Decode_Bad_Char;
               return;
            end if;
            Frame_Out (I) := Byte (Hi * 16 + Lo);
         end;
      end loop;

      Raw_Len_Out := Raw_Len;
      Decode_St   := Hex_Decode_OK;
   end Decode_Signed_Hex_Frame;

   function State_Name (S : Cell_State) return String is
   begin
      case S is
         when Cell_Unconfigured => return "UNCONFIG";
         when Cell_Stopped      => return "STOPPED";
         when Cell_Running      => return "RUNNING";
         when Cell_Faulted      => return "FAULTED";
         when Cell_Restarting   => return "RESTARTING";
      end case;
   end State_Name;

   function Sched_State_Name (S : Sched_Cell_State) return String is
   begin
      case S is
         when Sched_Unregistered => return "UNREG";
         when Sched_Runnable     => return "RUNNABLE";
         when Sched_Running      => return "RUNNING";
         when Sched_Blocked      => return "BLOCKED";
         when Sched_Throttled    => return "THROTTLED";
         when Sched_Stopped      => return "STOPPED";
         when Sched_Faulted      => return "FAULTED";
      end case;
   end Sched_State_Name;

   function Core_Mode_Name (M : Core_Exec_Mode) return String is
   begin
      case M is
         when Core_Unassigned => return "UNASSIGNED";
         when Core_Dedicated  => return "DEDICATED";
         when Core_Fractional => return "FRACTIONAL";
      end case;
   end Core_Mode_Name;

   function Status_Name (S : Status_Code) return String is
   begin
      case S is
         when Status_OK                => return "OK";
         when Status_Invalid_State     => return "INVALID_STATE";
         when Status_Resource_Busy     => return "RESOURCE_BUSY";
         when Status_Out_Of_Capacity   => return "OUT_OF_CAPACITY";
         when Status_Permission_Denied => return "PERMISSION_DENIED";
         when Status_DMA_Not_Quiesced  => return "DMA_NOT_QUIESCED";
         when Status_Not_Scrubbed      => return "NOT_SCRUBBED";
         when Status_Auth_Failed       => return "AUTH_FAILED";
         when Status_Manifest_Invalid  => return "MANIFEST_INVALID";
         when Status_Replay_Detected   => return "REPLAY_DETECTED";
         when Status_Rollback_Blocked  => return "ROLLBACK_BLOCKED";
         when Status_Would_Block       => return "WOULD_BLOCK";
         when Status_Channel_Reset     => return "CHANNEL_RESET";
      end case;
   end Status_Name;

   procedure Feed_Serial_Char
     (Acc          : in out Serial_Line_Accumulator;
      Ch           : Character;
      Line_Out     : out String;
      Line_Len_Out : out Serial_Line_Range;
      Line_Ready   : out Boolean)
   is
   begin
      Line_Out     := (others => ' ');
      Line_Len_Out := 0;
      Line_Ready   := False;

      if Ch = ASCII.CR or else Ch = ASCII.LF then
         if Acc.Len > 0 then
            Line_Out (1 .. Acc.Len) := Acc.Buf (1 .. Acc.Len);
            Line_Len_Out := Acc.Len;
            Line_Ready   := True;
            Acc.Len      := 0;
            Acc.Buf      := (others => ' ');
         end if;
      elsif Acc.Len < Max_Serial_Line_Len then
         Acc.Len := Acc.Len + 1;
         Acc.Buf (Acc.Len) := Ch;
      end if;
   end Feed_Serial_Char;

   procedure Parse_Bounded_Positive
     (S       : String;
      Max_Val : Positive;
      Val_Out : out Positive;
      OK_Out  : out Boolean)
   with
     Global => null,
     Pre    => Max_Val <= 1_000,
     Post   => (if OK_Out then Val_Out in 1 .. Max_Val else Val_Out = 1)
   is
      Acc : Natural := 0;
   begin
      Val_Out := 1;
      OK_Out  := False;

      if S'Length = 0 or else S'Length > 4 then
         return;
      end if;

      for I in S'Range loop
         if S (I) not in '0' .. '9' then
            return;
         end if;
         Acc := Acc * 10 + (Character'Pos (S (I)) - Character'Pos ('0'));
         if Acc > Max_Val then
            return;
         end if;
         pragma Loop_Invariant (Acc <= Max_Val);
      end loop;

      if Acc >= 1 then
         Val_Out := Acc;
         OK_Out  := True;
      end if;
   end Parse_Bounded_Positive;

   procedure Parse_Serial_Line
     (Line                : String;
      Allow_Unsigned_Diag : Boolean;
      Allow_Fault_Inject  : Boolean;
      Kind_Out            : out Parsed_Serial_Kind;
      Hex_First_Out       : out Positive;
      Hex_Last_Out        : out Natural;
      Fault_Cell_Out      : out Cell_ID)
   is
      Parsed_Num : Positive;
      Num_OK     : Boolean;
   begin
      Hex_First_Out  := 1;
      Hex_Last_Out   := 0;
      Fault_Cell_Out := 1;

      if Line'Length = 0 then
         Kind_Out := Serial_Cmd_Empty;
         return;
      end if;

      if Line = "PING" then
         Kind_Out := Serial_Cmd_Ping;
      elsif Line = "STATUS" then
         Kind_Out := Serial_Cmd_Status;
      elsif Line = "SCHED_STATUS" then
         Kind_Out       := Serial_Cmd_Sched_Status;
         Fault_Cell_Out := 1;
      elsif Line'Length > 13
        and then Line (Line'First .. Line'First + 12) = "SCHED_STATUS "
      then
         Parse_Bounded_Positive
           (Line (Line'First + 13 .. Line'Last),
            Max_Guest_Cores,
            Parsed_Num,
            Num_OK);
         if Num_OK then
            Fault_Cell_Out := Cell_ID (Parsed_Num);
            Kind_Out       := Serial_Cmd_Sched_Status;
         else
            Kind_Out := Serial_Cmd_Unknown;
         end if;
      elsif Line'Length > 12
        and then Line (Line'First .. Line'First + 11) = "CELL_STATUS "
      then
         Parse_Bounded_Positive
           (Line (Line'First + 12 .. Line'Last),
            Max_Cells,
            Parsed_Num,
            Num_OK);
         if Num_OK then
            Fault_Cell_Out := Cell_ID (Parsed_Num);
            Kind_Out       := Serial_Cmd_Cell_Status;
         else
            Kind_Out := Serial_Cmd_Unknown;
         end if;
      elsif Line'Length > 7
        and then Line (Line'First .. Line'First + 6) = "SIGNED "
      then
         Kind_Out      := Serial_Cmd_Signed_Hex;
         Hex_First_Out := Line'First + 7;
         Hex_Last_Out  := Line'Last;
      elsif Line'Length > 13
        and then Line (Line'First .. Line'First + 12) = "INJECT_FAULT "
      then
         Parse_Bounded_Positive
           (Line (Line'First + 13 .. Line'Last),
            Max_Cells,
            Parsed_Num,
            Num_OK);
         if not Num_OK then
            Kind_Out := Serial_Cmd_Unknown;
         elsif not Allow_Unsigned_Diag or else not Allow_Fault_Inject then
            Kind_Out := Serial_Cmd_Rejected_Prod_Policy;
         else
            Fault_Cell_Out := Cell_ID (Parsed_Num);
            Kind_Out       := Serial_Cmd_Diag_Inject_Fault;
         end if;
      elsif Line = "POWEROFF" then
         if not Allow_Unsigned_Diag then
            Kind_Out := Serial_Cmd_Rejected_Prod_Policy;
         else
            Kind_Out := Serial_Cmd_Diag_Poweroff;
         end if;
      else
         Kind_Out := Serial_Cmd_Unknown;
      end if;
   end Parse_Serial_Line;

   procedure Theorem_No_Simultaneous_Core_Execution
     (RT : Runtime_Context;
      C1 : Cell_ID;
      C2 : Cell_ID)
   is
      K : constant Guest_Core_ID := RT.Leases (C1).Owner_Core;
   begin
      pragma Assert (Lease_Invariant (C1, RT.Leases (C1), RT.H));
      pragma Assert (Lease_Invariant (C2, RT.Leases (C2), RT.H));
      pragma Assert
        (Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, RT.Leases));
   end Theorem_No_Simultaneous_Core_Execution;

   function Resolve_Owned_Cell_For_Core
     (P    : Partition_Table;
      Core : Guest_Core_ID) return Opt_Cell_ID
   is
   begin
      return P.Core_Owners (Core);
   end Resolve_Owned_Cell_For_Core;

   procedure Init_All_Schedulers (Scheds : out Core_Scheduler_Array)
   with
     Global => null,
     Post   => (for all K in Guest_Core_ID =>
                  Scheduler_Well_Formed (Scheds (K))
                  and then not Scheds (K).Configured
                  and then Scheds (K).Active_Cell = No_Cell)
   is
   begin
      Scheds := (others => Empty_Core_Scheduler);
      for K in Guest_Core_ID loop
         Init_Core_Scheduler (Scheds (K));
         pragma Loop_Invariant
           (for all J in 1 .. K =>
              Scheduler_Well_Formed (Scheds (J))
              and then not Scheds (J).Configured
              and then Scheds (J).Active_Cell = No_Cell);
      end loop;
   end Init_All_Schedulers;

   --  ======================================================================
   --  Ghost frame lemmas for the lease/scheduler coupling invariant.
   --  Each lemma is proved once by GNATprove and instantiated by callers, so no
   --  single VC has to re-derive the coupling for all cores at once.
   --  ======================================================================

   function Registered (S : Core_Scheduler; C : Cell_ID) return Boolean is
     (S.Entries (C).State /= Sched_Unregistered)
   with Ghost;

   --  A lease change confined to cell X owned by Core cannot affect core K /= Core.
   procedure Lemma_One_Core_Lease_Frame
     (K, Core : Guest_Core_ID;
      X       : Cell_ID;
      S       : Core_Scheduler;
      P       : Partition_Table;
      L_Old   : Execution_Lease_Array;
      L_New   : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => K /= Core
               and then Core_Scheduler_Coupled (K, S, P, L_Old)
               and then (for all C in Cell_ID => (if C /= X then L_New (C) = L_Old (C)))
               and then (if L_New (X).Active then L_New (X).Owner_Core = Core)
               and then (if L_Old (X).Active then L_Old (X).Owner_Core = Core),
     Post   => Core_Scheduler_Coupled (K, S, P, L_New)
   is
   begin
      if P.Core_Modes (K) = Core_Fractional and then S.Active_Cell /= No_Cell then
         pragma Assert (L_Old (S.Active_Cell).Active
                        and then L_Old (S.Active_Cell).Owner_Core = K);
         pragma Assert (S.Active_Cell /= X);
      end if;
   end Lemma_One_Core_Lease_Frame;

   procedure Lemma_Others_Lease_Frame
     (Core   : Guest_Core_ID;
      X      : Cell_ID;
      Scheds : Core_Scheduler_Array;
      P      : Partition_Table;
      L_Old  : Execution_Lease_Array;
      L_New  : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => (for all K in Guest_Core_ID =>
                  (if K /= Core then Core_Scheduler_Coupled (K, Scheds (K), P, L_Old)))
               and then (for all C in Cell_ID => (if C /= X then L_New (C) = L_Old (C)))
               and then (if L_New (X).Active then L_New (X).Owner_Core = Core)
               and then (if L_Old (X).Active then L_Old (X).Owner_Core = Core),
     Post   => (for all K in Guest_Core_ID =>
                  (if K /= Core then Core_Scheduler_Coupled (K, Scheds (K), P, L_New)))
   is
   begin
      for K in Guest_Core_ID loop
         if K /= Core then
            Lemma_One_Core_Lease_Frame (K, Core, X, Scheds (K), P, L_Old, L_New);
         end if;
         pragma Loop_Invariant
           (for all J in 1 .. K =>
              (if J /= Core then Core_Scheduler_Coupled (J, Scheds (J), P, L_New)));
      end loop;
   end Lemma_Others_Lease_Frame;

   --  An idle core (no Active_Cell, no lease on it) is coupled.
   procedure Lemma_Core_Idle
     (K : Guest_Core_ID;
      S : Core_Scheduler;
      P : Partition_Table;
      L : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => Scheduler_Well_Formed (S)
               and then S.Active_Cell = No_Cell
               and then (if P.Core_Modes (K) = Core_Fractional then
                            S.Configured
                            and then S.Mode = Core_Fractional
                            and then (for all C in Cell_ID =>
                                        (if Registered (S, C) then
                                            Cell_Shares_Core_Fractionally (P, C, K)))
                            and then (for all C in Cell_ID =>
                                        not (L (C).Active and then L (C).Owner_Core = K))),
     Post   => Core_Scheduler_Coupled (K, S, P, L)
   is
   begin
      null;
   end Lemma_Core_Idle;

   --  A fractional core running exactly the cell Sel under an active lease is coupled.
   procedure Lemma_Core_Active
     (K   : Guest_Core_ID;
      Sel : Cell_ID;
      S   : Core_Scheduler;
      P   : Partition_Table;
      L   : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => P.Core_Modes (K) = Core_Fractional
               and then Scheduler_Well_Formed (S)
               and then S.Configured
               and then S.Mode = Core_Fractional
               and then (for all C in Cell_ID =>
                           (if Registered (S, C) then Cell_Shares_Core_Fractionally (P, C, K)))
               and then S.Active_Cell = Sel
               and then L (Sel).Active
               and then L (Sel).Owner_Core = K
               and then (for all C in Cell_ID =>
                           (if C /= Sel then not (L (C).Active and then L (C).Owner_Core = K))),
     Post   => Core_Scheduler_Coupled (K, S, P, L)
   is
   begin
      null;
   end Lemma_Core_Active;

   --  Scheduler updates that keep Mode/Active_Cell and only (re)register cells
   --  authorised on K preserve coupling (Wake/Activate/Admit).
   procedure Lemma_Sched_Update
     (K     : Guest_Core_ID;
      Extra : Opt_Cell_ID;
      S_Old : Core_Scheduler;
      S_New : Core_Scheduler;
      P     : Partition_Table;
      L     : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => Core_Scheduler_Coupled (K, S_Old, P, L)
               and then Scheduler_Well_Formed (S_New)
               and then S_New.Mode = S_Old.Mode
               and then S_New.Active_Cell = S_Old.Active_Cell
               and then (if P.Core_Modes (K) = Core_Fractional then
                            (for all C in Cell_ID =>
                               (if Registered (S_New, C) then
                                   Registered (S_Old, C)
                                   or else (C = Extra
                                            and then Cell_Shares_Core_Fractionally (P, C, K))))),
     Post   => Core_Scheduler_Coupled (K, S_New, P, L)
   is
   begin
      null;
   end Lemma_Sched_Update;

   --  Partition updates that (a) preserve fractional-ness of K and (b) only change
   --  the affinity of a previously unassigned cell preserve coupling of K.
   procedure Lemma_One_Core_Partition_Update
     (K       : Guest_Core_ID;
      Changed : Cell_ID;
      S       : Core_Scheduler;
      P_Old   : Partition_Table;
      P_New   : Partition_Table;
      L       : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => Core_Scheduler_Coupled (K, S, P_Old, L)
               and then (P_New.Core_Modes (K) = Core_Fractional) =
                        (P_Old.Core_Modes (K) = Core_Fractional)
               and then P_Old.Cell_Cores (Changed) = No_Core
               and then (for all C in Cell_ID =>
                           (if C /= Changed then P_New.Cell_Cores (C) = P_Old.Cell_Cores (C))),
     Post   => Core_Scheduler_Coupled (K, S, P_New, L)
   is
   begin
      if P_Old.Core_Modes (K) = Core_Fractional then
         pragma Assert (not Registered (S, Changed));
      end if;
   end Lemma_One_Core_Partition_Update;

   procedure Lemma_All_Partition_Update
     (Changed : Cell_ID;
      Scheds  : Core_Scheduler_Array;
      P_Old   : Partition_Table;
      P_New   : Partition_Table;
      L       : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => (for all K in Guest_Core_ID =>
                  Core_Scheduler_Coupled (K, Scheds (K), P_Old, L)
                  and then (P_New.Core_Modes (K) = Core_Fractional) =
                           (P_Old.Core_Modes (K) = Core_Fractional))
               and then P_Old.Cell_Cores (Changed) = No_Core
               and then (for all C in Cell_ID =>
                           (if C /= Changed then P_New.Cell_Cores (C) = P_Old.Cell_Cores (C))),
     Post   => (for all K in Guest_Core_ID =>
                  Core_Scheduler_Coupled (K, Scheds (K), P_New, L))
   is
   begin
      for K in Guest_Core_ID loop
         Lemma_One_Core_Partition_Update (K, Changed, Scheds (K), P_Old, P_New, L);
         pragma Loop_Invariant
           (for all J in 1 .. K => Core_Scheduler_Coupled (J, Scheds (J), P_New, L));
      end loop;
   end Lemma_All_Partition_Update;

   procedure Lemma_Same_Partitions
     (Scheds : Core_Scheduler_Array;
      P_Old  : Partition_Table;
      P_New  : Partition_Table;
      L      : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => P_New = P_Old
               and then (for all K in Guest_Core_ID =>
                           Core_Scheduler_Coupled (K, Scheds (K), P_Old, L)),
     Post   => (for all K in Guest_Core_ID =>
                  Core_Scheduler_Coupled (K, Scheds (K), P_New, L))
   is
   begin
      null;
   end Lemma_Same_Partitions;

   --  Hypervisor-state updates that keep every leased cell's core affinity and
   --  do not decrease its epoch preserve all lease invariants.
   procedure Lemma_Lease_Inv_Frame
     (H_Old : Hypervisor_State;
      H_New : Hypervisor_State;
      L     : Execution_Lease_Array)
   with
     Ghost,
     Global => null,
     Pre    => (for all C in Cell_ID =>
                  Lease_Invariant (C, L (C), H_Old)
                  and then (if L (C).Active then
                               H_New.Partitions.Cell_Cores (C) = H_Old.Partitions.Cell_Cores (C)
                               and then H_New.Cells (C).Epoch >= H_Old.Cells (C).Epoch)),
     Post   => (for all C in Cell_ID => Lease_Invariant (C, L (C), H_New))
   is
   begin
      null;
   end Lemma_Lease_Inv_Frame;

   --  Releases the active lease of Cell on Core and (on a fractional core)
   --  charges the executed slice to the scheduler, re-establishing the full
   --  runtime invariant via the frame lemmas above.
   procedure Release_Core_Lease
     (RT                   : in out Runtime_Context;
      Core                 : Guest_Core_ID;
      Cell                 : Cell_ID;
      Elapsed_Guest_Ticks  : Monotonic_Ticks;
      Ctx_Overhead_Ticks   : Monotonic_Ticks;
      Sched_Overhead_Ticks : Monotonic_Ticks;
      Reason               : Slice_Exit_Reason)
   with
     Global => null,
     Pre    => Runtime_Well_Formed (RT)
               and then RT.Leases (Cell).Active
               and then RT.Leases (Cell).Owner_Core = Core,
     Post   => Runtime_Well_Formed (RT)
               and then not RT.Leases (Cell).Active
               and then RT.H = RT'Old.H
               and then RT.Telemetry = RT'Old.Telemetry
               and then RT.Core_Paused = RT'Old.Core_Paused
               and then (for all C in Cell_ID =>
                           (if C /= Cell then RT.Leases (C) = RT'Old.Leases (C)))
               and then (for all K in Guest_Core_ID =>
                           (if K /= Core then RT.Schedulers (K) = RT'Old.Schedulers (K)))
               and then (if RT.H.Partitions.Core_Modes (Core) = Core_Fractional then
                            RT.Schedulers (Core).Active_Cell = No_Cell
                            and then
                            (if Reason = Slice_Stage2_Or_Trap_Fault then
                                RT.Schedulers (Core).Entries (Cell).State = Sched_Faulted
                             elsif Reason = Slice_Stopped_Or_Stale then
                                RT.Schedulers (Core).Entries (Cell).State = Sched_Stopped))
   is
      L0 : constant Execution_Lease_Array := RT.Leases with Ghost;
      P  : constant Partition_Table       := RT.H.Partitions with Ghost;
      Frac : constant Boolean := RT.H.Partitions.Core_Modes (Core) = Core_Fractional;
   begin
      pragma Assert
        (for all K in Guest_Core_ID =>
           Core_Scheduler_Coupled (K, RT.Schedulers (K), P, L0));
      pragma Assert
        (Core_Scheduler_Coupled (Core, RT.Schedulers (Core), P, L0));
      pragma Assert (if Frac then RT.Schedulers (Core).Active_Cell = Cell);
      pragma Assert
        (if Frac then
            (for all C in Cell_ID =>
               (if L0 (C).Active and then L0 (C).Owner_Core = Core then
                   RT.Schedulers (Core).Active_Cell = C)));
      pragma Assert
        (if Frac then
            (for all C in Cell_ID =>
               (if C /= Cell then
                   not (L0 (C).Active and then L0 (C).Owner_Core = Core))));
      pragma Assert
        (if Frac then
            RT.Schedulers (Core).Configured
            and then RT.Schedulers (Core).Mode = Core_Fractional
            and then RT.Schedulers (Core).Entries (Cell).State = Sched_Running
         else
            RT.Schedulers (Core).Active_Cell = No_Cell);

      RT.Leases (Cell).Active := False;

      if Frac then
         Commit_Executed_Slice
           (S                    => RT.Schedulers (Core),
            Cell                 => Cell,
            Elapsed_Guest_Ticks  => Elapsed_Guest_Ticks,
            Ctx_Switch_Ticks     => Ctx_Overhead_Ticks,
            Sched_Overhead_Ticks => Sched_Overhead_Ticks,
            Reason               => Reason);
      end if;

      pragma Assert
        (for all K in Guest_Core_ID =>
           (if K /= Core then Core_Scheduler_Coupled (K, RT.Schedulers (K), P, L0)));
      Lemma_Others_Lease_Frame (Core, Cell, RT.Schedulers, P, L0, RT.Leases);
      Lemma_Core_Idle (Core, RT.Schedulers (Core), P, RT.Leases);
      pragma Assert
        (for all K in Guest_Core_ID =>
           Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, RT.Leases));
      pragma Assert
        (for all C in Cell_ID => Lease_Invariant (C, RT.Leases (C), RT.H));
   end Release_Core_Lease;

   --  Ghost lemma: a topology with no Fractional cores, idle schedulers and no
   --  active leases trivially satisfies the lease/scheduler coupling invariant.
   function Idle_Non_Fractional_Topology (RT : Runtime_Context) return Boolean is
     ((for all K in Guest_Core_ID =>
         RT.H.Partitions.Core_Modes (K) /= Core_Fractional
         and then Scheduler_Well_Formed (RT.Schedulers (K))
         and then RT.Schedulers (K).Active_Cell = No_Cell)
      and then (for all C in Cell_ID => not RT.Leases (C).Active))
   with Ghost;

   procedure Lemma_Idle_Topology_Well_Formed (RT : Runtime_Context)
   with
     Ghost,
     Global => null,
     Pre    => Hypervisor_Well_Formed (RT.H)
               and then Idle_Non_Fractional_Topology (RT),
     Post   => Runtime_Well_Formed (RT)
   is
   begin
      pragma Assert
        (for all K in Guest_Core_ID =>
           Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, RT.Leases));
      pragma Assert
        (for all C in Cell_ID => Lease_Invariant (C, RT.Leases (C), RT.H));
   end Lemma_Idle_Topology_Well_Formed;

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
   is
      St : Status_Code;
   begin
      Init_Hypervisor (RT.H, Pinned_Provider_PK);
      Init_All_Schedulers (RT.Schedulers);
      RT.Core_Paused := (others => False);
      RT.Telemetry   := (others => Empty_Telemetry);
      RT.Leases      := (others => (Active      => False,
                                    Owner_Core  => 1,
                                    Lease_Epoch => 0));
      RT.Arch   := Arch;
      RT.Sha_V1 := Sha_V1;
      RT.Sha_V2 := Sha_V2;
      S2_Cell1  := (others => 0);
      S2_Cell2  := (others => 0);
      pragma Assert (Idle_Non_Fractional_Topology (RT));

      Configure_Static_Cell (RT.H, 1, 1, 8, 9, Entry_1, St);
      pragma Assert (Idle_Non_Fractional_Topology (RT));
      if St /= Status_OK then
         Lemma_Idle_Topology_Well_Formed (RT);
         Status := St;
         return;
      end if;

      Configure_Static_Cell (RT.H, 2, 2, 10, 11, Entry_2, St);
      pragma Assert (Idle_Non_Fractional_Topology (RT));
      if St /= Status_OK then
         Lemma_Idle_Topology_Well_Formed (RT);
         Status := St;
         return;
      end if;

      Assign_Device (RT.H.IOMMU, 1, 1, 16#0001_0000#, St);
      if St /= Status_OK then
         Lemma_Idle_Topology_Well_Formed (RT);
         Status := St;
         return;
      end if;

      Assign_Device (RT.H.IOMMU, 2, 2, 16#0002_0000#, St);
      if St /= Status_OK then
         Lemma_Idle_Topology_Well_Formed (RT);
         Status := St;
         return;
      end if;

      Configure_Channel (RT.H.Bus, 1, 1, 2, St);
      if St /= Status_OK then
         Lemma_Idle_Topology_Well_Formed (RT);
         Status := St;
         return;
      end if;

      Build_Cell_S2_Table (RT.H.Partitions, 1, Arch, S2_Cell1);
      Build_Cell_S2_Table (RT.H.Partitions, 2, Arch, S2_Cell2);

      Boot_Configured_Cell (RT.H, 1, 1, St);
      if St /= Status_OK then
         Lemma_Idle_Topology_Well_Formed (RT);
         Status := St;
         return;
      end if;

      Boot_Configured_Cell (RT.H, 2, 1, St);
      if St /= Status_OK then
         Lemma_Idle_Topology_Well_Formed (RT);
         Status := St;
         return;
      end if;

      Mark_Cell_Arena_Initialized (RT.H, 1);
      Mark_Cell_Arena_Initialized (RT.H, 2);
      pragma Assert (Hypervisor_Well_Formed (RT.H));
      pragma Assert (for all C in Cell_ID => not RT.Leases (C).Active);
      pragma Assert (Idle_Non_Fractional_Topology (RT));
      Lemma_Idle_Topology_Well_Formed (RT);
      Status := Status_OK;
   end Init_Runtime_State;

   procedure Acquire_Guest_Step_Lease
     (RT              : in out Runtime_Context;
      Core            : Guest_Core_ID;
      Can_Run_Out     : out Boolean;
      Cell_Out        : out Cell_ID;
      Lease_Epoch_Out : out Unsigned_64;
      Ret0_Out        : out Unsigned_64;
      Ret1_Out        : out Unsigned_64)
   is
      Owned : constant Opt_Cell_ID :=
        Resolve_Owned_Cell_For_Core (RT.H.Partitions, Core);
   begin
      Can_Run_Out     := False;
      Cell_Out        := 1;
      Lease_Epoch_Out := 0;
      Ret0_Out        := 0;
      Ret1_Out        := 0;

      if RT.Core_Paused (Core) or else Owned = No_Cell then
         return;
      end if;

      if RT.H.Cells (Owned).State /= Cell_Running
        or else RT.Leases (Owned).Active
      then
         return;
      end if;

      Cell_Out        := Owned;
      Lease_Epoch_Out := RT.H.Cells (Owned).Epoch;
      Ret0_Out        := RT.Telemetry (Owned).Next_Ret0;
      Ret1_Out        := RT.Telemetry (Owned).Next_Ret1;

      RT.Leases (Owned) :=
        (Active      => True,
         Owner_Core  => Core,
         Lease_Epoch => RT.H.Cells (Owned).Epoch);
      Can_Run_Out := True;
   end Acquire_Guest_Step_Lease;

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
   is
      L0        : constant Execution_Lease_Array := RT.Leases with Ghost;
      Sch0      : constant Core_Scheduler_Array  := RT.Schedulers with Ghost;
      Repl_Done : Boolean;
      Sel       : Opt_Cell_ID;
      Quant     : Budget_Ticks;
   begin
      pragma Assert
        (for all K in Guest_Core_ID =>
           Core_Scheduler_Coupled (K, Sch0 (K), RT.H.Partitions, L0));
      Can_Run_Out     := False;
      Cell_Out        := 1;
      Lease_Epoch_Out := 0;
      Quantum_Out     := 0;
      Inject_Ret_Out  := False;
      Ret0_Out        := 0;
      Ret1_Out        := 0;

      if RT.Core_Paused (Core) then
         return;
      end if;

      case RT.H.Partitions.Core_Modes (Core) is
         when Core_Unassigned =>
            return;

         when Core_Dedicated =>
            declare
               Owned : constant Opt_Cell_ID :=
                 Resolve_Owned_Cell_For_Core (RT.H.Partitions, Core);
            begin
               if Owned = No_Cell then
                  return;
               end if;
               if RT.H.Cells (Owned).State /= Cell_Running
                 or else RT.Leases (Owned).Active
               then
                  return;
               end if;

               Cell_Out        := Owned;
               Lease_Epoch_Out := RT.H.Cells (Owned).Epoch;
               Quantum_Out     := 0;
               Inject_Ret_Out  := RT.Telemetry (Owned).Pending_Ret_Inject;
               Ret0_Out        := RT.Telemetry (Owned).Next_Ret0;
               Ret1_Out        := RT.Telemetry (Owned).Next_Ret1;
               RT.Telemetry (Owned).Pending_Ret_Inject := False;

               pragma Assert (not L0 (Owned).Active);
               pragma Assert (RT.Schedulers = Sch0);
               RT.Leases (Owned) :=
                 (Active      => True,
                  Owner_Core  => Core,
                  Lease_Epoch => RT.H.Cells (Owned).Epoch);
               Can_Run_Out := True;
               Lemma_Others_Lease_Frame
                 (Core, Owned, RT.Schedulers, RT.H.Partitions, L0, RT.Leases);
               pragma Assert
                 (Core_Scheduler_Coupled
                    (Core, RT.Schedulers (Core), RT.H.Partitions, RT.Leases));
               pragma Assert (Runtime_Well_Formed (RT));
            end;

         when Core_Fractional =>
            if RT.Schedulers (Core).Active_Cell /= No_Cell then
               return;
            end if;

            pragma Assert
              (Core_Scheduler_Coupled
                 (Core, RT.Schedulers (Core), RT.H.Partitions, RT.Leases));
            pragma Assert
              (for all C in Cell_ID =>
                 not (RT.Leases (C).Active and then RT.Leases (C).Owner_Core = Core));
            pragma Assert
              (for all K in Cell_ID =>
                 (if RT.Schedulers (Core).Entries (K).State /= Sched_Unregistered then
                     Cell_Shares_Core_Fractionally (RT.H.Partitions, K, Core)));

            Replenish_If_Due (RT.Schedulers (Core), Now_Tick, Repl_Done);
            pragma Unreferenced (Repl_Done);

            pragma Assert
              (for all K in Cell_ID =>
                 (if RT.Schedulers (Core).Entries (K).State /= Sched_Unregistered then
                     Cell_Shares_Core_Fractionally (RT.H.Partitions, K, Core)));

            for C in Cell_ID loop
               if RT.Schedulers (Core).Entries (C).State /= Sched_Unregistered then
                  if RT.H.Cells (C).State = Cell_Faulted then
                     if RT.Schedulers (Core).Entries (C).State /= Sched_Faulted then
                        Fault_Cell (RT.Schedulers (Core), C);
                     end if;
                  elsif RT.H.Cells (C).State /= Cell_Running then
                     if RT.Schedulers (Core).Entries (C).State /= Sched_Stopped then
                        Stop_Cell (RT.Schedulers (Core), C);
                     end if;
                  elsif RT.Schedulers (Core).Entries (C).State in
                          Sched_Stopped | Sched_Faulted
                  then
                     Activate_Cell (RT.Schedulers (Core), C);
                  end if;
               end if;

               pragma Loop_Invariant (Scheduler_Well_Formed (RT.Schedulers (Core)));
               pragma Loop_Invariant (RT.Schedulers (Core).Configured);
               pragma Loop_Invariant (RT.Schedulers (Core).Mode = Core_Fractional);
               pragma Loop_Invariant (RT.Schedulers (Core).Active_Cell = No_Cell);
               pragma Loop_Invariant
                 (for all K in Cell_ID =>
                    (if RT.Schedulers (Core).Entries (K).State /= Sched_Unregistered then
                        Cell_Shares_Core_Fractionally (RT.H.Partitions, K, Core)));
               pragma Loop_Invariant
                 (for all K in 1 .. C =>
                    (if RT.Schedulers (Core).Entries (K).State in
                          Sched_Runnable | Sched_Throttled
                     then
                        RT.H.Cells (K).State = Cell_Running));
            end loop;

            Dispatch_Next_Cell (RT.Schedulers (Core), Now_Tick, Sel, Quant);
            pragma Assert
              (for all K in Cell_ID =>
                 (if RT.Schedulers (Core).Entries (K).State /= Sched_Unregistered then
                     Cell_Shares_Core_Fractionally (RT.H.Partitions, K, Core)));
            pragma Assert
              (for all K in Guest_Core_ID =>
                 (if K /= Core then RT.Schedulers (K) = Sch0 (K)));
            if Sel = No_Cell then
               Lemma_Core_Idle (Core, RT.Schedulers (Core), RT.H.Partitions, RT.Leases);
               pragma Assert (RT.Leases = L0);
               pragma Assert (Runtime_Well_Formed (RT));
               return;
            end if;

            pragma Assert (Cell_Shares_Core_Fractionally (RT.H.Partitions, Sel, Core));
            pragma Assert (RT.H.Cells (Sel).State = Cell_Running);
            pragma Assert
              (Cell_Invariant (Sel, RT.H.Cells (Sel), RT.H.Partitions, RT.H.IOMMU));
            pragma Assert (RT.H.Cells (Sel).Epoch >= 1);
            pragma Assert (not RT.Leases (Sel).Active);
            pragma Assert (RT.Leases = L0);
            pragma Assert
              (for all K in Guest_Core_ID =>
                 (if K /= Core then
                     Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, L0)));

            RT.Leases (Sel) :=
              (Active      => True,
               Owner_Core  => Core,
               Lease_Epoch => RT.H.Cells (Sel).Epoch);

            Cell_Out        := Sel;
            Lease_Epoch_Out := RT.H.Cells (Sel).Epoch;
            Quantum_Out     := Quant;
            Inject_Ret_Out  := RT.Telemetry (Sel).Pending_Ret_Inject;
            Ret0_Out        := RT.Telemetry (Sel).Next_Ret0;
            Ret1_Out        := RT.Telemetry (Sel).Next_Ret1;
            RT.Telemetry (Sel).Pending_Ret_Inject := False;
            Can_Run_Out     := True;

            Lemma_Others_Lease_Frame
              (Core, Sel, RT.Schedulers, RT.H.Partitions, L0, RT.Leases);
            Lemma_Core_Active
              (Core, Sel, RT.Schedulers (Core), RT.H.Partitions, RT.Leases);
            pragma Assert
              (for all C in Cell_ID => Lease_Invariant (C, RT.Leases (C), RT.H));
            pragma Assert (Runtime_Well_Formed (RT));
      end case;
   end Acquire_Scheduled_Step_Lease;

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
   is
      H0            : constant Hypervisor_State := RT.H with Ghost;
      Pay           : Bus_Payload;
      Pay_Len       : Bus_Payload_Len;
      Bus_Ep        : Unsigned_64;
      St            : Status_Code;
      Reason        : Slice_Exit_Reason := Slice_Cooperative_Yield;
      Wake_Consumer : Opt_Cell_ID       := No_Cell;
      Ch_ID         : Channel_ID;
   begin
      pragma Assert
        (for all K in Guest_Core_ID =>
           Core_Scheduler_Coupled (K, RT.Schedulers (K), H0.Partitions, RT.Leases));
      Stale_Dropped_Out := False;
      Fault_Trapped_Out := False;

      --  Epoch & Lifecycle State Guard:
      --  If the control plane began a restart or completed an upgrade while this
      --  core was in EL1h/VMRUN, discard the stale exit completely!
      if RT.H.Cells (Cell).State /= Cell_Running
        or else RT.H.Cells (Cell).Epoch /= Lease_Epoch
      then
         Release_Core_Lease
           (RT, Core, Cell, Elapsed_Guest_Ticks, Ctx_Overhead_Ticks,
            Sched_Overhead_Ticks, Slice_Stopped_Or_Stale);
         Stale_Dropped_Out := True;
         return;
      end if;

      case Ex.Kind is
         when Exit_Timer_Preempt =>
            Reason := Slice_Timer_Preempt;

         when Exit_Guest_Halt_Yield =>
            Reason := Slice_Cooperative_Yield;

         when Exit_Hypercall =>
            if Ex.Arg0 = HC_Heartbeat_Poll then
               if RT.Telemetry (Cell).Ticks < Unsigned_64'Last then
                  RT.Telemetry (Cell).Ticks := RT.Telemetry (Cell).Ticks + 1;
               end if;
               RT.Telemetry (Cell).Arena_Value := Ex.Arg1;
               RT.Telemetry (Cell).Running_Ver := Ex.Arg2;
               if Allow_Fault_Inject and then RT.Telemetry (Cell).Inject_Next then
                  RT.Telemetry (Cell).Inject_Next := False;
                  RT.Telemetry (Cell).Next_Ret0   := Action_Inject_Rogue_Read;
               elsif RT.Telemetry (Cell).NonCoop_Mode then
                  RT.Telemetry (Cell).Inject_Next := False;
                  RT.Telemetry (Cell).Next_Ret0   := Action_Enter_NonCoop_Spin;
               else
                  RT.Telemetry (Cell).Inject_Next := False;
                  RT.Telemetry (Cell).Next_Ret0   := Action_Continue;
               end if;
               RT.Telemetry (Cell).Next_Ret1          := RT.H.Cells (Cell).Epoch;
               RT.Telemetry (Cell).Pending_Ret_Inject := True;

            elsif Ex.Arg0 = HC_Bus_Send then
               Ch_ID :=
                 (if Ex.Arg1 in 1 .. Unsigned_64 (Max_Bus_Channels)
                  then Channel_ID (Ex.Arg1) else 1);
               Pay := (others => 0);
               for B in 0 .. 7 loop
                  Pay (1 + B) := Byte (Shift_Right (Ex.Arg2, (7 - B) * 8) and 16#FF#);
               end loop;
               Bus_Send (RT.H.Bus, Ch_ID, Cell, Pay, 8, St);
               RT.Telemetry (Cell).Next_Ret0 :=
                 (if St = Status_OK then 0 else 1);
               RT.Telemetry (Cell).Next_Ret1          := 0;
               RT.Telemetry (Cell).Pending_Ret_Inject := True;
               if St = Status_OK and then RT.H.Bus.Channels (Ch_ID).Configured then
                  Wake_Consumer := RT.H.Bus.Channels (Ch_ID).Consumer;
               end if;

            elsif Ex.Arg0 = HC_Bus_Recv then
               Ch_ID :=
                 (if Ex.Arg1 in 1 .. Unsigned_64 (Max_Bus_Channels)
                  then Channel_ID (Ex.Arg1) else 1);
               Bus_Recv (RT.H.Bus, Ch_ID, Cell, Pay, Pay_Len, Bus_Ep, St);
               if St = Status_OK then
                  if RT.Telemetry (Cell).Bus_Rx_Cnt < Unsigned_64'Last then
                     RT.Telemetry (Cell).Bus_Rx_Cnt := RT.Telemetry (Cell).Bus_Rx_Cnt + 1;
                  end if;
                  if RT.Telemetry (Cell).Bus_Rx_Bytes <=
                       Unsigned_64'Last - Unsigned_64 (Pay_Len)
                  then
                     RT.Telemetry (Cell).Bus_Rx_Bytes :=
                       RT.Telemetry (Cell).Bus_Rx_Bytes + Unsigned_64 (Pay_Len);
                  end if;
                  RT.Telemetry (Cell).Last_Rx_Byte := Pay (1);
                  RT.Telemetry (Cell).Next_Ret0    := 1;
                  RT.Telemetry (Cell).Next_Ret1    := Bus_Ep;
               elsif St = Status_Channel_Reset then
                  if RT.Telemetry (Cell).Bus_Resets < Unsigned_64'Last then
                     RT.Telemetry (Cell).Bus_Resets := RT.Telemetry (Cell).Bus_Resets + 1;
                  end if;
                  RT.Telemetry (Cell).Next_Ret0 := 2;
                  RT.Telemetry (Cell).Next_Ret1 := Bus_Ep;
               else
                  RT.Telemetry (Cell).Next_Ret0 := 0;
                  RT.Telemetry (Cell).Next_Ret1 := Bus_Ep;
                  if St = Status_Would_Block and then Ex.Arg2 = 1 then
                     Reason := Slice_Blocked_Wait;
                  end if;
               end if;
               RT.Telemetry (Cell).Pending_Ret_Inject := True;

            elsif Ex.Arg0 = HC_Sched_Yield then
               Reason                                 := Slice_Cooperative_Yield;
               RT.Telemetry (Cell).Next_Ret0          := 0;
               RT.Telemetry (Cell).Next_Ret1          := 0;
               RT.Telemetry (Cell).Pending_Ret_Inject := True;

            elsif Ex.Arg0 = HC_Sched_Block then
               Reason                                 := Slice_Blocked_Wait;
               RT.Telemetry (Cell).Next_Ret0          := 0;
               RT.Telemetry (Cell).Next_Ret1          := 0;
               RT.Telemetry (Cell).Pending_Ret_Inject := True;

            else
               RT.Telemetry (Cell).Next_Ret0          := 0;
               RT.Telemetry (Cell).Pending_Ret_Inject := True;
            end if;

         when Exit_Stage2_Violation | Exit_Unexpected_Trap =>
            Trap_Cell_Fault (RT.H, Cell, Ex.Syndrome);
            pragma Assert (RT.H.Partitions = H0.Partitions);
            Fault_Trapped_Out := True;
            Reason            := Slice_Stage2_Or_Trap_Fault;
      end case;

      --  Only H.Bus / H.Cells (Cell) changed; partitions & epochs preserved.
      pragma Assert (RT.H.Partitions = H0.Partitions);
      pragma Assert
        (for all Other in Cell_ID =>
           (if Other /= Cell then RT.H.Cells (Other) = H0.Cells (Other)));
      Lemma_Same_Partitions (RT.Schedulers, H0.Partitions, RT.H.Partitions, RT.Leases);
      Lemma_Lease_Inv_Frame (H0, RT.H, RT.Leases);
      pragma Assert (Runtime_Well_Formed (RT));

      Release_Core_Lease
        (RT, Core, Cell, Elapsed_Guest_Ticks, Ctx_Overhead_Ticks,
         Sched_Overhead_Ticks, Reason);
      pragma Assert (not RT.Leases (Cell).Active);
      pragma Assert (RT.H.Partitions = H0.Partitions);
      pragma Assert (RT.H.Provider_PK = H0.Provider_PK);
      pragma Assert (RT.H.Last_Nonce = H0.Last_Nonce);
      pragma Assert
        (for all Other in Cell_ID =>
           (if Other /= Cell then RT.H.Cells (Other) = H0.Cells (Other)));

      if Wake_Consumer in Cell_ID then
         declare
            Cons_Core : constant Opt_Core_ID :=
              RT.H.Partitions.Cell_Cores (Wake_Consumer);
         begin
            if Cons_Core in Guest_Core_ID
              and then RT.H.Partitions.Core_Modes (Cons_Core) = Core_Fractional
              and then RT.Schedulers (Cons_Core).Active_Cell /= Wake_Consumer
            then
               declare
                  S_Before : constant Core_Scheduler := RT.Schedulers (Cons_Core) with Ghost;
               begin
                  pragma Assert
                    (Core_Scheduler_Coupled
                       (Cons_Core, RT.Schedulers (Cons_Core), RT.H.Partitions, RT.Leases));
                  Wake_Blocked_Cell (RT.Schedulers (Cons_Core), Wake_Consumer);
                  Lemma_Sched_Update
                    (Cons_Core, No_Cell, S_Before, RT.Schedulers (Cons_Core),
                     RT.H.Partitions, RT.Leases);
                  pragma Assert (Runtime_Well_Formed (RT));
               end;
            end if;
         end;
      end if;
   end Commit_Scheduled_Step_Exit;

   procedure Commit_Guest_Step_Exit
     (RT                 : in out Runtime_Context;
      Core               : Guest_Core_ID;
      Cell               : Cell_ID;
      Lease_Epoch        : Unsigned_64;
      Ex                 : Guest_Exit_Info;
      Allow_Fault_Inject : Boolean;
      Stale_Dropped_Out  : out Boolean;
      Fault_Trapped_Out  : out Boolean)
   is
   begin
      Commit_Scheduled_Step_Exit
        (RT                   => RT,
         Core                 => Core,
         Cell                 => Cell,
         Lease_Epoch          => Lease_Epoch,
         Elapsed_Guest_Ticks  => 0,
         Ctx_Overhead_Ticks   => 0,
         Sched_Overhead_Ticks => 0,
         Ex                   => Ex,
         Allow_Fault_Inject   => Allow_Fault_Inject,
         Stale_Dropped_Out    => Stale_Dropped_Out,
         Fault_Trapped_Out    => Fault_Trapped_Out);
   end Commit_Guest_Step_Exit;

   procedure Set_Core_Admin_Pause
     (RT     : in out Runtime_Context;
      Core   : Guest_Core_ID;
      Paused : Boolean)
   is
   begin
      RT.Core_Paused (Core) := Paused;
   end Set_Core_Admin_Pause;

   procedure Record_Core_Idle_Ticks
     (RT         : in out Runtime_Context;
      Core       : Guest_Core_ID;
      Idle_Ticks : Monotonic_Ticks)
   is
   begin
      if RT.Schedulers (Core).Configured then
         Account_Idle_Ticks (RT.Schedulers (Core), Idle_Ticks);
      end if;
   end Record_Core_Idle_Ticks;

   procedure Abort_Active_Lease
     (RT   : in out Runtime_Context;
      Core : Guest_Core_ID;
      Cell : Cell_ID)
   is
   begin
      if RT.Leases (Cell).Active and then RT.Leases (Cell).Owner_Core = Core then
         Release_Core_Lease (RT, Core, Cell, 0, 0, 0, Slice_Stopped_Or_Stale);
      end if;
   end Abort_Active_Lease;

   procedure Reset_Runtime_Topology (RT : in out Runtime_Context) is
      Saved_PK    : constant Bytes_32    := RT.H.Provider_PK;
      Saved_Nonce : constant Unsigned_64 := RT.H.Last_Nonce;
   begin
      Init_Hypervisor (RT.H, Saved_PK);
      RT.H.Last_Nonce := Saved_Nonce;
      Init_All_Schedulers (RT.Schedulers);
      RT.Core_Paused := (others => False);
      RT.Telemetry   := (others => Empty_Telemetry);
      RT.Leases      := (others => (Active      => False,
                                    Owner_Core  => 1,
                                    Lease_Epoch => 0));
      pragma Assert (Idle_Non_Fractional_Topology (RT));
      Lemma_Idle_Topology_Well_Formed (RT);
   end Reset_Runtime_Topology;

   procedure Configure_Runtime_Core_Schedule
     (RT       : in out Runtime_Context;
      Req      : Verified_Sched_Request;
      Timer_Hz : Valid_HW_Timer_Hz;
      Now_Tick : Monotonic_Ticks;
      Status   : out Status_Code)
   is
      Core : constant Guest_Core_ID        := Req.Target_Core;
      P0   : constant Partition_Table      := RT.H.Partitions with Ghost;
      Sch0 : constant Core_Scheduler_Array := RT.Schedulers with Ghost;
      St   : Status_Code;
   begin
      if RT.H.Partitions.Core_Modes (Core) /= Core_Unassigned then
         Status := Status_Resource_Busy;
         return;
      end if;

      pragma Assert
        (for all C in Cell_ID =>
           not (RT.Leases (C).Active and then RT.Leases (C).Owner_Core = Core));

      if Req.Mode = Core_Fractional then
         Configure_Fractional_Core (RT.H.Partitions, Core, St);
         if St /= Status_OK then
            pragma Assert (RT.H.Partitions = P0);
            pragma Assert (Runtime_Well_Formed (RT));
            Status := St;
            return;
         end if;

         pragma Assert (RT.H.Partitions.Core_Modes (Core) = Core_Fractional);
         pragma Assert
           (for all K in Guest_Core_ID =>
              (if K /= Core then
                  RT.H.Partitions.Core_Modes (K) = P0.Core_Modes (K)
                  and then RT.H.Partitions.Cell_Cores = P0.Cell_Cores));
         pragma Assert
           (for all K in Guest_Core_ID =>
              (if K /= Core then
                  Core_Scheduler_Coupled
                    (K, Sch0 (K), RT.H.Partitions, RT.Leases)));

         Configure_Core_Scheduler
           (S               => RT.Schedulers (Core),
            Mode            => Core_Fractional,
            Period_Us       => Req.Period_Us,
            Timer_Hz        => Timer_Hz,
            Reserve_Share   => Req.Reserve_Share,
            Work_Conserving => Req.Work_Conserving,
            Initial_Tick    => Now_Tick,
            Status          => Status);
         Lemma_Core_Idle (Core, RT.Schedulers (Core), RT.H.Partitions, RT.Leases);
         pragma Assert
           (for all K in Guest_Core_ID =>
              (if K /= Core then RT.Schedulers (K) = Sch0 (K)));
         pragma Assert
           (for all K in Guest_Core_ID =>
              Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, RT.Leases));
         pragma Assert (Runtime_Well_Formed (RT));
      else
         Configure_Core_Scheduler
           (S               => RT.Schedulers (Core),
            Mode            => Core_Dedicated,
            Period_Us       => Req.Period_Us,
            Timer_Hz        => Timer_Hz,
            Reserve_Share   => 0,
            Work_Conserving => False,
            Initial_Tick    => Now_Tick,
            Status          => Status);
         pragma Assert (RT.H.Partitions = P0);
         pragma Assert
           (for all K in Guest_Core_ID =>
              (if K /= Core then RT.Schedulers (K) = Sch0 (K)));
         pragma Assert
           (Core_Scheduler_Coupled
              (Core, RT.Schedulers (Core), RT.H.Partitions, RT.Leases));
         pragma Assert
           (for all K in Guest_Core_ID =>
              Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, RT.Leases));
         pragma Assert (Runtime_Well_Formed (RT));
      end if;
   end Configure_Runtime_Core_Schedule;

   procedure Prepare_Admitted_Cell_Load
     (RT       : Runtime_Context;
      Req      : Verified_Sched_Request;
      Plan_Out : out Cell_Scrub_Plan;
      Status   : out Status_Code)
   is
      Cell   : constant Cell_ID                 := Req.Target_Cell;
      Core   : constant Guest_Core_ID           := Req.Target_Core;
      Code_F : constant Allocatable_Frame_Index := Cell_Code_Frame (Cell);
      Data_F : constant Allocatable_Frame_Index := Cell_Data_Frame (Cell);
   begin
      Plan_Out :=
        (Code_Frame         => Code_F,
         Code_Start_Page_4K => 0,
         Code_Page_Count_4K => Pages_4K_Per_Frame,
         Data_Frame         => Data_F,
         Data_Start_Page_4K => 0,
         Data_Page_Count_4K => Pages_4K_Per_Frame,
         Preserving_Arena   => False);

      if RT.H.Cells (Cell).State /= Cell_Unconfigured
        or else RT.Leases (Cell).Active
        or else RT.H.Partitions.Cell_Cores (Cell) /= No_Core
      then
         Status := Status_Invalid_State;
         return;
      end if;

      if RT.H.Partitions.Frames (Code_F).Kind /= Frame_Free
        or else RT.H.Partitions.Frames (Data_F).Kind /= Frame_Free
      then
         Status := Status_Resource_Busy;
         return;
      end if;

      if (for some D in Device_ID => RT.H.IOMMU.Devices (D).Owner = Cell)
        or else (for some Ch in Channel_ID =>
                   RT.H.Bus.Channels (Ch).Configured
                   and then (RT.H.Bus.Channels (Ch).Producer = Cell
                             or else RT.H.Bus.Channels (Ch).Consumer = Cell))
      then
         Status := Status_Resource_Busy;
         return;
      end if;

      if RT.H.Partitions.Core_Modes (Core) = Core_Fractional then
         declare
            S : Core_Scheduler renames RT.Schedulers (Core);
         begin
            if S.Entries (Cell).State /= Sched_Unregistered then
               Status := Status_Resource_Busy;
               return;
            end if;
            if S.Allocated_Share + Req.Share + S.Reserve_Share > Max_CPU_Share_Units
              or else S.Allocated_Quota_Ticks +
                        Compute_Share_Ticks (S.Period_Ticks, Req.Share) +
                        S.Reserve_Ticks > S.Period_Ticks
            then
               Status := Status_Out_Of_Capacity;
               return;
            end if;
         end;
      elsif RT.H.Partitions.Core_Modes (Core) = Core_Unassigned then
         if Req.Share /= Max_CPU_Share_Units then
            Status := Status_Permission_Denied;
            return;
         end if;
      else
         Status := Status_Resource_Busy;
         return;
      end if;

      Status := Status_OK;
   end Prepare_Admitted_Cell_Load;

   procedure Commit_Admitted_Cell
     (RT                : in out Runtime_Context;
      Req               : Verified_Sched_Request;
      Target_HW_Arch    : Target_Arch;
      Actual_Entry_PA   : Unsigned_64;
      Actual_Loaded_SHA : Bytes_32;
      S2_Table_Out      : out S2_L2_Table;
      Status            : out Status_Code)
   is
      Cell   : constant Cell_ID                 := Req.Target_Cell;
      Core   : constant Guest_Core_ID           := Req.Target_Core;
      Code_F : constant Allocatable_Frame_Index := Cell_Code_Frame (Cell);
      Data_F : constant Allocatable_Frame_Index := Cell_Data_Frame (Cell);
      Exp_SHA : constant Bytes_32 :=
        (if Req.Use_V2 then RT.Sha_V2 else RT.Sha_V1);
      H0     : constant Hypervisor_State     := RT.H with Ghost;
      Sch0   : constant Core_Scheduler_Array := RT.Schedulers with Ghost;
      Plan   : Cell_Scrub_Plan;
      St     : Status_Code;
   begin
      S2_Table_Out := (others => 0);

      Prepare_Admitted_Cell_Load (RT, Req, Plan, St);
      pragma Unreferenced (Plan);
      if St /= Status_OK then
         Status := St;
         return;
      end if;

      if not Validate_Cell_Entry_PA (Target_HW_Arch, Code_F, Actual_Entry_PA)
        or else not Constant_Time_Eq_32 (Actual_Loaded_SHA, Exp_SHA)
      then
         Status := Status_Manifest_Invalid;
         return;
      end if;

      --  Epoch headroom required by Boot_Configured_Cell (fail closed).
      if RT.H.Cells (Cell).Epoch = Unsigned_64'Last then
         Status := Status_Out_Of_Capacity;
         return;
      end if;

      pragma Assert (RT.H.Partitions.Cell_Cores (Cell) = No_Core);
      pragma Assert
        (for all K in Guest_Core_ID =>
           Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, RT.Leases));
      pragma Assert
        (if RT.H.Partitions.Core_Modes (Core) = Core_Fractional then
            RT.Schedulers (Core).Entries (Cell).State = Sched_Unregistered);

      if RT.H.Partitions.Core_Modes (Core) = Core_Fractional then
         pragma Assert (RT.Schedulers (Core).Configured
                        and then RT.Schedulers (Core).Mode = Core_Fractional);

         --  Re-check admission control against the live scheduler state at
         --  commit time (no TOCTOU between Prepare and Commit): strict capacity
         --  in both centi-CPU share units AND integer timer ticks.
         if RT.Schedulers (Core).Allocated_Share + Req.Share +
              RT.Schedulers (Core).Reserve_Share > Max_CPU_Share_Units
           or else RT.Schedulers (Core).Allocated_Quota_Ticks +
                     Compute_Share_Ticks (RT.Schedulers (Core).Period_Ticks, Req.Share) +
                     RT.Schedulers (Core).Reserve_Ticks > RT.Schedulers (Core).Period_Ticks
         then
            Status := Status_Out_Of_Capacity;
            return;
         end if;

         Configure_Fractional_Cell
           (H          => RT.H,
            Cell       => Cell,
            Core       => Core,
            CPU_Share  => Req.Share,
            Code_Frame => Code_F,
            Data_Frame => Data_F,
            Entry_PA   => Actual_Entry_PA,
            Status     => St);
         if St /= Status_OK then
            pragma Assert (RT.H = H0);
            pragma Assert (Runtime_Well_Formed (RT));
            Status := St;
            return;
         end if;

         pragma Assert
           (for all K in Guest_Core_ID =>
              (RT.H.Partitions.Core_Modes (K) = Core_Fractional) =
              (H0.Partitions.Core_Modes (K) = Core_Fractional));
         Lemma_All_Partition_Update
           (Cell, RT.Schedulers, H0.Partitions, RT.H.Partitions, RT.Leases);

         Admit_Cell
           (S             => RT.Schedulers (Core),
            Cell          => Cell,
            Share         => Req.Share,
            Initial_State => Sched_Runnable,
            Status        => St);
         pragma Assert (St = Status_OK);
         pragma Assert
           (for all K in Guest_Core_ID =>
              (if K /= Core then RT.Schedulers (K) = Sch0 (K)));
         Lemma_Sched_Update
           (Core, Cell, Sch0 (Core), RT.Schedulers (Core), RT.H.Partitions, RT.Leases);
      else
         Configure_Static_Cell
           (H          => RT.H,
            Cell       => Cell,
            Core       => Core,
            Code_Frame => Code_F,
            Data_Frame => Data_F,
            Entry_PA   => Actual_Entry_PA,
            Status     => St);
         if St /= Status_OK then
            pragma Assert (RT.H = H0);
            pragma Assert (Runtime_Well_Formed (RT));
            Status := St;
            return;
         end if;
         pragma Assert (H0.Partitions.Core_Modes (Core) /= Core_Fractional);
         pragma Assert
           (for all K in Guest_Core_ID =>
              (RT.H.Partitions.Core_Modes (K) = Core_Fractional) =
              (H0.Partitions.Core_Modes (K) = Core_Fractional));
         Lemma_All_Partition_Update
           (Cell, RT.Schedulers, H0.Partitions, RT.H.Partitions, RT.Leases);
      end if;

      pragma Assert (not RT.Leases (Cell).Active);
      Lemma_Lease_Inv_Frame (H0, RT.H, RT.Leases);
      pragma Assert (Runtime_Well_Formed (RT));

      declare
         H1 : constant Hypervisor_State := RT.H with Ghost;
      begin
         pragma Assert
           (for all K in Guest_Core_ID =>
              Core_Scheduler_Coupled (K, RT.Schedulers (K), H1.Partitions, RT.Leases));
         Boot_Configured_Cell (RT.H, Cell, 1, St);
         Lemma_Same_Partitions (RT.Schedulers, H1.Partitions, RT.H.Partitions, RT.Leases);
         Lemma_Lease_Inv_Frame (H1, RT.H, RT.Leases);
         pragma Assert (Runtime_Well_Formed (RT));
      end;
      if St /= Status_OK then
         --  Fail closed: cell remains configured but Stopped (never dispatched).
         Status := St;
         return;
      end if;
      declare
         H2 : constant Hypervisor_State := RT.H with Ghost;
      begin
         pragma Assert
           (for all K in Guest_Core_ID =>
              Core_Scheduler_Coupled (K, RT.Schedulers (K), H2.Partitions, RT.Leases));
         Mark_Cell_Arena_Initialized (RT.H, Cell);
         Lemma_Same_Partitions (RT.Schedulers, H2.Partitions, RT.H.Partitions, RT.Leases);
         Lemma_Lease_Inv_Frame (H2, RT.H, RT.Leases);
         pragma Assert (Runtime_Well_Formed (RT));
      end;
      Build_Cell_S2_Table (RT.H.Partitions, Cell, Target_HW_Arch, S2_Table_Out);

      pragma Assert
        (for all K in Guest_Core_ID =>
           Core_Scheduler_Coupled (K, RT.Schedulers (K), RT.H.Partitions, RT.Leases));

      RT.Telemetry (Cell) :=
        (Ticks              => 0,
         Arena_Value        => 0,
         Running_Ver        => (if Req.Use_V2 then 2 else 1),
         Bus_Rx_Cnt         => 0,
         Bus_Rx_Bytes       => 0,
         Last_Rx_Byte       => 0,
         Bus_Resets         => 0,
         Inject_Next        => False,
         NonCoop_Mode       => Req.NonCoop,
         Pending_Ret_Inject => False,
         Next_Ret0          => Action_Continue,
         Next_Ret1          => 1);

      Status := Status_OK;
   end Commit_Admitted_Cell;

   procedure Set_Cell_NonCoop_Mode
     (RT     : in out Runtime_Context;
      Cell   : Cell_ID;
      Enable : Boolean)
   is
   begin
      RT.Telemetry (Cell).NonCoop_Mode := Enable;
   end Set_Cell_NonCoop_Mode;

   procedure Arm_Diagnostic_Fault
     (RT                 : in out Runtime_Context;
      Cell               : Cell_ID;
      Allow_Fault_Inject : Boolean;
      Status             : out Status_Code)
   is
   begin
      if not Allow_Fault_Inject then
         Status := Status_Permission_Denied;
         return;
      end if;
      RT.Telemetry (Cell).Inject_Next := True;
      Status := Status_OK;
   end Arm_Diagnostic_Fault;

   procedure Select_Authorized_Payload
     (Requested_SHA : Bytes_32;
      Sha_V1        : Bytes_32;
      Sha_V2        : Bytes_32;
      Use_V2_Out    : out Boolean;
      Matched_Out   : out Boolean)
   is
   begin
      if Constant_Time_Eq_32 (Requested_SHA, Sha_V2) then
         Use_V2_Out  := True;
         Matched_Out := True;
      elsif Constant_Time_Eq_32 (Requested_SHA, Sha_V1) then
         Use_V2_Out  := False;
         Matched_Out := True;
      else
         Use_V2_Out  := False;
         Matched_Out := False;
      end if;
   end Select_Authorized_Payload;

   procedure Prepare_Verified_Hardware_Reload
     (RT               : Runtime_Context;
      Req              : Verified_Reload_Request;
      Use_V2_Out       : out Boolean;
      Unknown_Hash_Out : out Boolean;
      Plan_Out         : out Cell_Scrub_Plan;
      Status           : out Status_Code)
   is
      Code_F  : constant Allocatable_Frame_Index := Cell_Code_Frame (Req.Target_Cell);
      Data_F  : constant Allocatable_Frame_Index := Cell_Data_Frame (Req.Target_Cell);
      Matched : Boolean;
      Plan_St : Status_Code;
   begin
      Unknown_Hash_Out := False;
      Plan_Out         := (others => <>);

      Select_Authorized_Payload
        (Requested_SHA => Req.Expected_SHA256,
         Sha_V1        => RT.Sha_V1,
         Sha_V2        => RT.Sha_V2,
         Use_V2_Out    => Use_V2_Out,
         Matched_Out   => Matched);

      if not Matched then
         Unknown_Hash_Out := True;
         Status           := Status_Manifest_Invalid;
         return;
      end if;

      if not Validate_Cell_Entry_PA (RT.Arch, Code_F, Req.Entry_PA) then
         Status := Status_Manifest_Invalid;
         return;
      end if;

      Compute_Cell_Scrub_Plan
        (P              => RT.H.Partitions,
         Cell           => Req.Target_Cell,
         Code_Frame     => Code_F,
         Data_Frame     => Data_F,
         Preserve_Arena => Req.Preserve_Arena,
         Arena_Valid    => RT.H.Cells (Req.Target_Cell).Arena_Valid,
         Plan_Out       => Plan_Out,
         Status         => Plan_St);

      Status := Plan_St;
   end Prepare_Verified_Hardware_Reload;

   procedure Finalize_Verified_Hardware_Reload
     (RT                : in out Runtime_Context;
      Req               : Verified_Reload_Request;
      Actual_Entry_PA   : Unsigned_64;
      Actual_Loaded_SHA : Bytes_32;
      Status            : out Status_Code)
   is
      Assigned_Core : constant Opt_Core_ID :=
        RT.H.Partitions.Cell_Cores (Req.Target_Cell);
   begin
      if Actual_Entry_PA /= Req.Entry_PA
        or else not Constant_Time_Eq_32 (Actual_Loaded_SHA, Req.Expected_SHA256)
      then
         Status := Status_Manifest_Invalid;
         return;
      end if;

      declare
         H0 : constant Hypervisor_State := RT.H with Ghost;
      begin
         Commit_Verified_Cell_Reload
           (H              => RT.H,
            Cell           => Req.Target_Cell,
            Preserve_Arena => Req.Preserve_Arena,
            Verified_Entry => Actual_Entry_PA,
            Verified_Seq   => Req.Verified_Seq,
            Status         => Status);
         Lemma_Lease_Inv_Frame (H0, RT.H, RT.Leases);
         pragma Assert (Runtime_Well_Formed (RT));
      end;

      if Status = Status_OK then
         RT.Telemetry (Req.Target_Cell).Next_Ret0          := Action_Continue;
         RT.Telemetry (Req.Target_Cell).Next_Ret1          :=
           RT.H.Cells (Req.Target_Cell).Epoch;
         RT.Telemetry (Req.Target_Cell).Inject_Next        := False;
         RT.Telemetry (Req.Target_Cell).Pending_Ret_Inject := False;

         if Assigned_Core in Guest_Core_ID
           and then RT.H.Partitions.Core_Modes (Assigned_Core) = Core_Fractional
           and then RT.Schedulers (Assigned_Core).Entries (Req.Target_Cell).State /=
                      Sched_Unregistered
         then
            pragma Assert (RT.Schedulers (Assigned_Core).Active_Cell /= Req.Target_Cell);
            declare
               S_Before : constant Core_Scheduler :=
                 RT.Schedulers (Assigned_Core) with Ghost;
            begin
               pragma Assert
                 (Core_Scheduler_Coupled
                    (Assigned_Core, S_Before, RT.H.Partitions, RT.Leases));
               Activate_Cell (RT.Schedulers (Assigned_Core), Req.Target_Cell);
               Lemma_Sched_Update
                 (Assigned_Core, No_Cell, S_Before, RT.Schedulers (Assigned_Core),
                  RT.H.Partitions, RT.Leases);
               pragma Assert (Runtime_Well_Formed (RT));
            end;
         end if;
      end if;
   end Finalize_Verified_Hardware_Reload;

end NakedHyper_Runtime_Core;
