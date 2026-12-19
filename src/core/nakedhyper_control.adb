pragma SPARK_Mode (On);

package body NakedHyper_Control is

   function Decode_U64_BE (Buf : Byte_Array; Start : Positive) return Unsigned_64
     with Pre => Buf'First = 1 and then Buf'Last >= 8 and then Start <= Buf'Last - 7
   is
      Res : Unsigned_64 := 0;
   begin
      for B in 0 .. 7 loop
         Res := Shift_Left (Res, 8) or Unsigned_64 (Buf (Start + B));
      end loop;
      return Res;
   end Decode_U64_BE;

   procedure Execute_Signed_Control_Frame
     (H            : in out Hypervisor_State;
      Signed_Frame : Byte_Array;
      Status       : out Status_Code)
   is
      Payload     : Byte_Array (1 .. Max_Ctrl_Payload_Len);
      Payload_Len : Natural;
      Auth_Status : Status_Code;
      Saved_Nonce : constant Unsigned_64 := H.Last_Nonce;
      New_Nonce   : Unsigned_64 := Saved_Nonce;
   begin
      Verify_Signed_Control_Command
        (Provider_PK  => H.Provider_PK,
         Last_Nonce   => New_Nonce,
         Signed_Frame => Signed_Frame,
         Status       => Auth_Status,
         Payload_Out  => Payload,
         Payload_Len  => Payload_Len);

      if Auth_Status /= Status_OK then
         Status := Auth_Status;
         return;
      end if;

      H.Last_Nonce := New_Nonce;

      if Payload (1) = Op_Boot_Cell and then Payload_Len = 10 then
         if Payload (2) in 1 .. Byte (Max_Cells) then
            declare
               C   : constant Cell_ID := Cell_ID (Payload (2));
               Seq : constant Unsigned_64 := Decode_U64_BE (Payload, 3);
            begin
               Boot_Configured_Cell (H, C, Seq, Status);
               return;
            end;
         end if;
         Status := Status_Permission_Denied;

      elsif Payload (1) = Op_Begin_Restart and then Payload_Len = 2 then
         if Payload (2) in 1 .. Byte (Max_Cells) then
            declare
               C : constant Cell_ID := Cell_ID (Payload (2));
            begin
               Begin_Cell_Restart (H, C, Status);
               return;
            end;
         end if;
         Status := Status_Permission_Denied;

      elsif Payload (1) = Op_Complete_Reload and then Payload_Len = 151 then
         if Payload (2) in 1 .. Byte (Max_Cells) then
            declare
               C            : constant Cell_ID := Cell_ID (Payload (2));
               Keep_Arena   : constant Boolean := (Payload (3) /= 0);
               Entry_PA     : constant Unsigned_64 := Decode_U64_BE (Payload, 4);
               Img_Hash     : Bytes_32;
               Manifest     : Cell_Manifest_Bytes;
               Verified_Seq : Unsigned_64;
               M_St         : Status_Code;
               S_St         : Status_Code;
            begin
               for I in 1 .. 32 loop
                  Img_Hash (I) := Payload (11 + I);
               end loop;
               for I in 1 .. Cell_Manifest_Len loop
                  Manifest (I) := Payload (43 + I);
               end loop;

               Verify_Signed_Cell_Manifest
                 (Provider_PK   => H.Provider_PK,
                  Expected_Cell => C,
                  Installed_Seq => H.Cells (C).Installed_Seq,
                  Actual_SHA256 => Img_Hash,
                  Manifest      => Manifest,
                  Verified_Seq  => Verified_Seq,
                  Status        => M_St);

               if M_St /= Status_OK then
                  Status := M_St;
                  return;
               end if;

               Mark_Cell_Frames_Scrubbed (H, C, Keep_Arena, S_St);
               if S_St /= Status_OK then
                  Status := S_St;
                  return;
               end if;

               Complete_Cell_Reload_And_Boot (H, C, Entry_PA, Verified_Seq, Status);
               return;
            end;
         end if;
         Status := Status_Permission_Denied;

      elsif Payload (1) = Op_Connect_Bus and then Payload_Len = 4 then
         if Payload (2) in 1 .. Byte (Max_Bus_Channels)
           and then Payload (3) in 1 .. Byte (Max_Cells)
           and then Payload (4) in 1 .. Byte (Max_Cells)
         then
            Configure_Channel
              (B        => H.Bus,
               Ch       => Channel_ID (Payload (2)),
               Producer => Cell_ID (Payload (3)),
               Consumer => Cell_ID (Payload (4)),
               Status   => Status);
            return;
         end if;
         Status := Status_Permission_Denied;

      else
         Status := Status_Invalid_State;
      end if;
   end Execute_Signed_Control_Frame;

   procedure Authorize_Signed_Control_Frame_Ex
     (H                  : in out Hypervisor_State;
      Signed_Frame       : Byte_Array;
      Allow_Fault_Inject : Boolean;
      Outcome            : out Control_Outcome_Kind;
      Target_Cell_Out    : out Cell_ID;
      Reload_Req_Out     : out Verified_Reload_Request;
      Sched_Req_Out      : out Verified_Sched_Request;
      Status             : out Status_Code)
   is
      Payload     : Byte_Array (1 .. Max_Ctrl_Payload_Len);
      Payload_Len : Natural;
      Auth_Status : Status_Code;
      New_Nonce   : Unsigned_64 := H.Last_Nonce;
   begin
      Outcome         := Outcome_Rejected;
      Target_Cell_Out := 1;
      Reload_Req_Out  := (Target_Cell     => 1,
                          Preserve_Arena  => False,
                          Entry_PA        => 0,
                          Expected_SHA256 => (others => 0),
                          Verified_Seq    => 0);
      Sched_Req_Out   := (others => <>);

      Verify_Signed_Control_Command
        (Provider_PK  => H.Provider_PK,
         Last_Nonce   => New_Nonce,
         Signed_Frame => Signed_Frame,
         Status       => Auth_Status,
         Payload_Out  => Payload,
         Payload_Len  => Payload_Len);

      if Auth_Status /= Status_OK then
         Status := Auth_Status;
         return;
      end if;

      --  Monotonically commit nonce immediately upon cryptographic verification
      --  so rejected/malformed signed commands can never be replayed.
      H.Last_Nonce := New_Nonce;

      if Payload (1) = Op_Boot_Cell and then Payload_Len = 10 then
         if Payload (2) in 1 .. Byte (Max_Cells) then
            declare
               C   : constant Cell_ID := Cell_ID (Payload (2));
               Seq : constant Unsigned_64 := Decode_U64_BE (Payload, 3);
            begin
               Target_Cell_Out := C;
               Boot_Configured_Cell (H, C, Seq, Status);
               if Status = Status_OK then
                  Outcome := Outcome_State_Executed;
               end if;
               return;
            end;
         end if;
         Status := Status_Permission_Denied;

      elsif Payload (1) = Op_Begin_Restart and then Payload_Len = 2 then
         if Payload (2) in 1 .. Byte (Max_Cells) then
            declare
               C : constant Cell_ID := Cell_ID (Payload (2));
            begin
               Target_Cell_Out := C;
               Begin_Cell_Restart (H, C, Status);
               if Status = Status_OK then
                  Outcome := Outcome_Pending_Quiesce_Ack;
               end if;
               return;
            end;
         end if;
         Status := Status_Permission_Denied;

      elsif Payload (1) = Op_Complete_Reload and then Payload_Len = 151 then
         if Payload (2) in 1 .. Byte (Max_Cells) then
            declare
               C            : constant Cell_ID := Cell_ID (Payload (2));
               Keep_Arena   : constant Boolean := (Payload (3) /= 0);
               Entry_PA     : constant Unsigned_64 := Decode_U64_BE (Payload, 4);
               Img_Hash     : Bytes_32;
               Manifest     : Cell_Manifest_Bytes;
               Verified_Seq : Unsigned_64;
               M_St         : Status_Code;
            begin
               Target_Cell_Out := C;
               for I in 1 .. 32 loop
                  Img_Hash (I) := Payload (11 + I);
               end loop;
               for I in 1 .. Cell_Manifest_Len loop
                  Manifest (I) := Payload (43 + I);
               end loop;

               Verify_Signed_Cell_Manifest
                 (Provider_PK   => H.Provider_PK,
                  Expected_Cell => C,
                  Installed_Seq => H.Cells (C).Installed_Seq,
                  Actual_SHA256 => Img_Hash,
                  Manifest      => Manifest,
                  Verified_Seq  => Verified_Seq,
                  Status        => M_St);

               if M_St /= Status_OK then
                  Status := M_St;
                  return;
               end if;

               if H.Cells (C).State /= Cell_Restarting then
                  Status := Status_Invalid_State;
                  return;
               end if;

               --  Ensure Code_Scrubbed remains False until physical memory is scrubbed!
               H.Cells (C).Code_Scrubbed := False;
               Reload_Req_Out :=
                 (Target_Cell     => C,
                  Preserve_Arena  => Keep_Arena,
                  Entry_PA        => Entry_PA,
                  Expected_SHA256 => Img_Hash,
                  Verified_Seq    => Verified_Seq);
               Outcome := Outcome_Pending_HW_Reload;
               Status  := Status_OK;
               return;
            end;
         end if;
         Status := Status_Permission_Denied;

      elsif Payload (1) = Op_Connect_Bus and then Payload_Len = 4 then
         if Payload (2) in 1 .. Byte (Max_Bus_Channels)
           and then Payload (3) in 1 .. Byte (Max_Cells)
           and then Payload (4) in 1 .. Byte (Max_Cells)
         then
            Configure_Channel
              (B        => H.Bus,
               Ch       => Channel_ID (Payload (2)),
               Producer => Cell_ID (Payload (3)),
               Consumer => Cell_ID (Payload (4)),
               Status   => Status);
            if Status = Status_OK then
               Outcome := Outcome_State_Executed;
            end if;
            return;
         end if;
         Status := Status_Permission_Denied;

      elsif Payload (1) = Op_Arm_Fault_Test and then Payload_Len = 2 then
         if not Allow_Fault_Inject then
            Status := Status_Permission_Denied;
            return;
         end if;
         if Payload (2) in 1 .. Byte (Max_Cells) then
            Target_Cell_Out := Cell_ID (Payload (2));
            Outcome         := Outcome_Authorized_Fault_Test;
            Status          := Status_OK;
            return;
         end if;
         Status := Status_Permission_Denied;

      elsif Payload (1) = Op_System_Poweroff and then Payload_Len = 1 then
         Outcome := Outcome_Authorized_Poweroff;
         Status  := Status_OK;

      elsif Payload (1) = Op_Reset_Topology and then Payload_Len = 1 then
         Outcome := Outcome_Authorized_Reset_Topology;
         Status  := Status_OK;

      elsif Payload (1) = Op_Config_Core and then Payload_Len = 13 then
         declare
            Raw_Core : constant Byte        := Payload (2);
            Raw_Mode : constant Byte        := Payload (3);
            Raw_Res  : constant Byte        := Payload (4);
            Raw_WC   : constant Byte        := Payload (5);
            Raw_Per  : constant Unsigned_64 := Decode_U64_BE (Payload, 6);
         begin
            if Raw_Core in 1 .. Byte (Max_Guest_Cores)
              and then Raw_Mode in 1 .. 2
              and then Natural (Raw_Res) < Max_CPU_Share_Units
              and then Raw_WC <= 1
              and then Raw_Per >= Unsigned_64 (Min_Sched_Period_Us)
              and then Raw_Per <= Unsigned_64 (Max_Sched_Period_Us)
            then
               Sched_Req_Out :=
                 (Target_Core     => Guest_Core_ID (Raw_Core),
                  Mode            => (if Raw_Mode = 1 then Core_Dedicated else Core_Fractional),
                  Period_Us       => Sched_Period_Us (Raw_Per),
                  Reserve_Share   => Reserve_CPU_Share (Raw_Res),
                  Work_Conserving => (Raw_WC = 1),
                  Target_Cell     => 1,
                  Share           => 100,
                  Use_V2          => False,
                  NonCoop         => False);
               Outcome := Outcome_Authorized_Config_Core;
               Status  := Status_OK;
            else
               Status := Status_Permission_Denied;
            end if;
         end;

      elsif Payload (1) = Op_Admit_Cell and then Payload_Len = 5 then
         declare
            Raw_Cell  : constant Byte := Payload (2);
            Raw_Core  : constant Byte := Payload (3);
            Raw_Share : constant Byte := Payload (4);
            Raw_Flags : constant Byte := Payload (5);
         begin
            if Raw_Cell in 1 .. Byte (Max_Cells)
              and then Raw_Core in 1 .. Byte (Max_Guest_Cores)
              and then Natural (Raw_Share) in 1 .. Max_CPU_Share_Units
              and then Raw_Flags <= 3
            then
               Target_Cell_Out := Cell_ID (Raw_Cell);
               Sched_Req_Out :=
                 (Target_Core     => Guest_Core_ID (Raw_Core),
                  Mode            => Core_Fractional,
                  Period_Us       => 1_000,
                  Reserve_Share   => 0,
                  Work_Conserving => False,
                  Target_Cell     => Cell_ID (Raw_Cell),
                  Share           => Valid_Cell_CPU_Share (Raw_Share),
                  Use_V2          => ((Raw_Flags and 1) /= 0),
                  NonCoop         => ((Raw_Flags and 2) /= 0));
               Outcome := Outcome_Authorized_Admit_Cell;
               Status  := Status_OK;
            else
               Status := Status_Permission_Denied;
            end if;
         end;

      elsif Payload (1) = Op_Set_NonCoop and then Payload_Len = 3 then
         if Payload (2) in 1 .. Byte (Max_Cells) and then Payload (3) <= 1 then
            Target_Cell_Out := Cell_ID (Payload (2));
            Sched_Req_Out.Target_Cell := Cell_ID (Payload (2));
            Sched_Req_Out.NonCoop     := (Payload (3) = 1);
            Outcome := Outcome_Authorized_Set_NonCoop;
            Status  := Status_OK;
         else
            Status := Status_Permission_Denied;
         end if;

      else
         Status := Status_Invalid_State;
      end if;
   end Authorize_Signed_Control_Frame_Ex;

   procedure Authorize_Signed_Control_Frame
     (H                  : in out Hypervisor_State;
      Signed_Frame       : Byte_Array;
      Allow_Fault_Inject : Boolean;
      Outcome            : out Control_Outcome_Kind;
      Target_Cell_Out    : out Cell_ID;
      Reload_Req_Out     : out Verified_Reload_Request;
      Status             : out Status_Code)
   is
      Sched_Unused : Verified_Sched_Request;
   begin
      Authorize_Signed_Control_Frame_Ex
        (H                  => H,
         Signed_Frame       => Signed_Frame,
         Allow_Fault_Inject => Allow_Fault_Inject,
         Outcome            => Outcome,
         Target_Cell_Out    => Target_Cell_Out,
         Reload_Req_Out     => Reload_Req_Out,
         Sched_Req_Out      => Sched_Unused,
         Status             => Status);
   end Authorize_Signed_Control_Frame;

   procedure Commit_Verified_Cell_Reload
     (H              : in out Hypervisor_State;
      Cell           : Cell_ID;
      Preserve_Arena : Boolean;
      Verified_Entry : Unsigned_64;
      Verified_Seq   : Unsigned_64;
      Status         : out Status_Code)
   is
      S_St : Status_Code;
   begin
      Mark_Cell_Frames_Scrubbed (H, Cell, Preserve_Arena, S_St);
      if S_St /= Status_OK then
         H.Cells (Cell).Code_Scrubbed := False;
         Status := S_St;
         return;
      end if;
      Complete_Cell_Reload_And_Boot (H, Cell, Verified_Entry, Verified_Seq, Status);
      if Status /= Status_OK then
         --  Fail-closed rollback of Code_Scrubbed flag if boot rejected
         H.Cells (Cell).Code_Scrubbed := False;
      end if;
   end Commit_Verified_Cell_Reload;

end NakedHyper_Control;
