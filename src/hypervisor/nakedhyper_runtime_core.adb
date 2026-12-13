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

   procedure Parse_Serial_Line
     (Line                : String;
      Allow_Unsigned_Diag : Boolean;
      Allow_Fault_Inject  : Boolean;
      Kind_Out            : out Parsed_Serial_Kind;
      Hex_First_Out       : out Positive;
      Hex_Last_Out        : out Natural;
      Fault_Cell_Out      : out Cell_ID)
   is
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
      elsif Line'Length > 7
        and then Line (Line'First .. Line'First + 6) = "SIGNED "
      then
         Kind_Out      := Serial_Cmd_Signed_Hex;
         Hex_First_Out := Line'First + 7;
         Hex_Last_Out  := Line'Last;
      elsif Line = "INJECT_FAULT 1" or else Line = "INJECT_FAULT 2" then
         if not Allow_Unsigned_Diag or else not Allow_Fault_Inject then
            Kind_Out := Serial_Cmd_Rejected_Prod_Policy;
         else
            Fault_Cell_Out :=
              (if Line (Line'Last) = '2' then 2 else 1);
            Kind_Out := Serial_Cmd_Diag_Inject_Fault;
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

   function Resolve_Owned_Cell_For_Core
     (P    : Partition_Table;
      Core : Guest_Core_ID) return Opt_Cell_ID
   is
   begin
      return P.Core_Owners (Core);
   end Resolve_Owned_Cell_For_Core;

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
      RT.Telemetry := (others => (others => <>));
      RT.Leases    := (others => (Active      => False,
                                  Owner_Core  => 1,
                                  Lease_Epoch => 0));
      RT.Arch   := Arch;
      RT.Sha_V1 := Sha_V1;
      RT.Sha_V2 := Sha_V2;
      S2_Cell1  := (others => 0);
      S2_Cell2  := (others => 0);

      Configure_Static_Cell (RT.H, 1, 1, 8, 9, Entry_1, St);
      if St /= Status_OK then
         pragma Assert (Runtime_Well_Formed (RT));
         Status := St;
         return;
      end if;

      Configure_Static_Cell (RT.H, 2, 2, 10, 11, Entry_2, St);
      if St /= Status_OK then
         pragma Assert (Runtime_Well_Formed (RT));
         Status := St;
         return;
      end if;

      Assign_Device (RT.H.IOMMU, 1, 1, 16#0001_0000#, St);
      if St /= Status_OK then
         pragma Assert (Runtime_Well_Formed (RT));
         Status := St;
         return;
      end if;

      Assign_Device (RT.H.IOMMU, 2, 2, 16#0002_0000#, St);
      if St /= Status_OK then
         pragma Assert (Runtime_Well_Formed (RT));
         Status := St;
         return;
      end if;

      Configure_Channel (RT.H.Bus, 1, 1, 2, St);
      if St /= Status_OK then
         pragma Assert (Runtime_Well_Formed (RT));
         Status := St;
         return;
      end if;

      Build_Cell_S2_Table (RT.H.Partitions, 1, Arch, S2_Cell1);
      Build_Cell_S2_Table (RT.H.Partitions, 2, Arch, S2_Cell2);

      Boot_Configured_Cell (RT.H, 1, 1, St);
      if St /= Status_OK then
         pragma Assert (Runtime_Well_Formed (RT));
         Status := St;
         return;
      end if;

      Boot_Configured_Cell (RT.H, 2, 1, St);
      if St /= Status_OK then
         pragma Assert (Runtime_Well_Formed (RT));
         Status := St;
         return;
      end if;

      Mark_Cell_Arena_Initialized (RT.H, 1);
      Mark_Cell_Arena_Initialized (RT.H, 2);
      pragma Assert (Hypervisor_Well_Formed (RT.H));
      pragma Assert (for all C in Cell_ID => not RT.Leases (C).Active);
      pragma Assert (Runtime_Well_Formed (RT));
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
      Ret0_Out        := RT.Telemetry (Owned).Next_Ret0;
      Ret1_Out        := RT.Telemetry (Owned).Next_Ret1;

      RT.Leases (Owned) :=
        (Active      => True,
         Owner_Core  => Core,
         Lease_Epoch => RT.H.Cells (Owned).Epoch);
      Can_Run_Out := True;
   end Acquire_Guest_Step_Lease;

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
      pragma Unreferenced (Core);
      Pay     : Bus_Payload;
      Pay_Len : Bus_Payload_Len;
      Bus_Ep  : Unsigned_64;
      St      : Status_Code;
   begin
      --  Always release active guest execution lease upon world-switch exit
      RT.Leases (Cell).Active := False;
      Stale_Dropped_Out       := False;
      Fault_Trapped_Out       := False;

      --  Epoch & Lifecycle State Guard:
      --  If the control plane began a restart or completed an upgrade while this
      --  core was in EL1h/VMRUN, discard the stale exit completely!
      if RT.H.Cells (Cell).State /= Cell_Running
        or else RT.H.Cells (Cell).Epoch /= Lease_Epoch
      then
         Stale_Dropped_Out := True;
         return;
      end if;

      case Ex.Kind is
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
               else
                  RT.Telemetry (Cell).Inject_Next := False;
                  RT.Telemetry (Cell).Next_Ret0   := Action_Continue;
               end if;
               RT.Telemetry (Cell).Next_Ret1 := RT.H.Cells (Cell).Epoch;

            elsif Ex.Arg0 = HC_Bus_Send then
               Pay := (others => 0);
               for B in 0 .. 7 loop
                  Pay (1 + B) := Byte (Shift_Right (Ex.Arg2, (7 - B) * 8) and 16#FF#);
               end loop;
               Bus_Send (RT.H.Bus, 1, Cell, Pay, 8, St);
               RT.Telemetry (Cell).Next_Ret0 :=
                 (if St = Status_OK then 0 else 1);
               RT.Telemetry (Cell).Next_Ret1 := 0;

            elsif Ex.Arg0 = HC_Bus_Recv then
               Bus_Recv (RT.H.Bus, 1, Cell, Pay, Pay_Len, Bus_Ep, St);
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
               end if;

            else
               RT.Telemetry (Cell).Next_Ret0 := 0;
            end if;

         when Exit_Stage2_Violation | Exit_Unexpected_Trap =>
            Trap_Cell_Fault (RT.H, Cell, Ex.Syndrome);
            Fault_Trapped_Out := True;
      end case;

      pragma Assert (Hypervisor_Well_Formed (RT.H));
      pragma Assert (not RT.Leases (Cell).Active);
      pragma Assert
        (for all Other in Cell_ID =>
           (if Other /= Cell then
               Lease_Invariant (Other, RT.Leases (Other), RT.H)));
      pragma Assert (Runtime_Well_Formed (RT));
   end Commit_Guest_Step_Exit;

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
      Code_F  : Allocatable_Frame_Index;
      Data_F  : Allocatable_Frame_Index;
      Matched : Boolean;
      Plan_St : Status_Code;
   begin
      Use_V2_Out       := False;
      Unknown_Hash_Out := False;
      Plan_Out         := (others => <>);

      if Req.Target_Cell not in 1 .. 2 then
         Status := Status_Permission_Denied;
         return;
      end if;

      Code_F := Cell_Code_Frame (Req.Target_Cell);
      Data_F := Cell_Data_Frame (Req.Target_Cell);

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
   begin
      if Actual_Entry_PA /= Req.Entry_PA
        or else not Constant_Time_Eq_32 (Actual_Loaded_SHA, Req.Expected_SHA256)
      then
         Status := Status_Manifest_Invalid;
         return;
      end if;

      Commit_Verified_Cell_Reload
        (H              => RT.H,
         Cell           => Req.Target_Cell,
         Preserve_Arena => Req.Preserve_Arena,
         Verified_Entry => Actual_Entry_PA,
         Verified_Seq   => Req.Verified_Seq,
         Status         => Status);

      if Status = Status_OK then
         RT.Telemetry (Req.Target_Cell).Next_Ret0   := Action_Continue;
         RT.Telemetry (Req.Target_Cell).Next_Ret1   :=
           RT.H.Cells (Req.Target_Cell).Epoch;
         RT.Telemetry (Req.Target_Cell).Inject_Next := False;
      end if;
   end Finalize_Verified_Hardware_Reload;

end NakedHyper_Runtime_Core;
