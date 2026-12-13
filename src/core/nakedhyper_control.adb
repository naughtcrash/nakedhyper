pragma SPARK_Mode (On);

with NakedHyper_Bus; use NakedHyper_Bus;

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
      Payload      : Byte_Array (1 .. Max_Ctrl_Payload_Len) := (others => 0);
      Payload_Len  : Natural := 0;
      Auth_Status  : Status_Code;
      Saved_Nonce  : constant Unsigned_64 := H.Last_Nonce;
      New_Nonce    : Unsigned_64 := Saved_Nonce;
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
               Img_Hash     : Bytes_32 := (others => 0);
               Manifest     : Cell_Manifest_Bytes := (others => 0);
               Verified_Seq : Unsigned_64 := 0;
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

end NakedHyper_Control;
