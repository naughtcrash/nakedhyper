pragma SPARK_Mode (On);

with SPARKNaCl;                use SPARKNaCl;
with SPARKNaCl.Hashing.SHA256;
with SPARKNaCl.Sign;

package body NakedHyper_Crypto is

   function To_NaCl_32 (A : NakedHyper_Types.Bytes_32) return SPARKNaCl.Bytes_32 is
      Res : SPARKNaCl.Bytes_32 := (others => 0);
   begin
      for I in 0 .. 31 loop
         Res (N32 (I)) := A (I + 1);
      end loop;
      return Res;
   end To_NaCl_32;

   function From_NaCl_32 (A : SPARKNaCl.Bytes_32) return NakedHyper_Types.Bytes_32 is
      Res : NakedHyper_Types.Bytes_32 := (others => 0);
   begin
      for I in 0 .. 31 loop
         Res (I + 1) := A (N32 (I));
      end loop;
      return Res;
   end From_NaCl_32;

   procedure Encode_BE32 (Val : Unsigned_32; Out_4 : out Byte_Array)
     with Pre => Out_4'Length = 4
   is
   begin
      Out_4 := (others => 0);
      for B in 0 .. 3 loop
         Out_4 (Out_4'First + B) :=
           NakedHyper_Types.Byte (Shift_Right (Val, (3 - B) * 8) and 16#FF#);
      end loop;
   end Encode_BE32;

   function Decode_BE32 (In_4 : Byte_Array) return Unsigned_32
     with Pre => In_4'Length = 4
   is
      Res : Unsigned_32 := 0;
   begin
      for B in 0 .. 3 loop
         Res := Shift_Left (Res, 8) or Unsigned_32 (In_4 (In_4'First + B));
      end loop;
      return Res;
   end Decode_BE32;

   procedure Encode_BE64 (Val : Unsigned_64; Out_8 : out Byte_Array)
     with Pre => Out_8'Length = 8
   is
   begin
      Out_8 := (others => 0);
      for B in 0 .. 7 loop
         Out_8 (Out_8'First + B) :=
           NakedHyper_Types.Byte (Shift_Right (Val, (7 - B) * 8) and 16#FF#);
      end loop;
   end Encode_BE64;

   function Decode_BE64 (In_8 : Byte_Array) return Unsigned_64
     with Pre => In_8'Length = 8
   is
      Res : Unsigned_64 := 0;
   begin
      for B in 0 .. 7 loop
         Res := Shift_Left (Res, 8) or Unsigned_64 (In_8 (In_8'First + B));
      end loop;
      return Res;
   end Decode_BE64;

   procedure Derive_Ed25519_Public_Key
     (Secret_Seed : NakedHyper_Types.Bytes_32;
      Public_Key  : out NakedHyper_Types.Bytes_32)
   is
      PK     : SPARKNaCl.Sign.Signing_PK;
      SK     : SPARKNaCl.Sign.Signing_SK;
      SK_Raw : SPARKNaCl.Bytes_64;
   begin
      SPARKNaCl.Sign.Keypair (To_NaCl_32 (Secret_Seed), PK, SK);
      SK_Raw := SPARKNaCl.Sign.Serialize (SK);
      Public_Key := From_NaCl_32 (SPARKNaCl.Sign.Serialize (PK));
      if SK_Raw (0) = 0 and then Public_Key (1) = 0 then
         Public_Key (1) := 0;
      end if;
   end Derive_Ed25519_Public_Key;

   procedure Compute_SHA256
     (Data       : Byte_Array;
      Digest_Out : out NakedHyper_Types.Bytes_32)
   is
      M_Len : constant N32 := N32 (Data'Length);
      Msg   : Byte_Seq (0 .. M_Len - 1) := (others => 0);
      Dig   : SPARKNaCl.Bytes_32;
   begin
      for I in 0 .. Data'Length - 1 loop
         Msg (N32 (I)) := Data (Data'First + I);
      end loop;
      SPARKNaCl.Hashing.SHA256.Hash (Dig, Msg);
      Digest_Out := From_NaCl_32 (Dig);
   end Compute_SHA256;

   procedure Sign_Control_Command
     (Provider_Seed : NakedHyper_Types.Bytes_32;
      Nonce         : Unsigned_64;
      Payload       : Byte_Array;
      Frame_Out     : out Byte_Array;
      Frame_Len     : out Natural)
   is
      PK       : SPARKNaCl.Sign.Signing_PK;
      SK       : SPARKNaCl.Sign.Signing_SK;
      PK_Bytes : SPARKNaCl.Bytes_32;
      M_Len    : constant N32 := N32 (Nonce_Header_Len + Payload'Length);
      SM_Len   : constant N32 := N32 (Ed25519_Sig_Len) + M_Len;
      M_Buf    : Byte_Seq (0 .. M_Len - 1) := (others => 0);
      SM_Buf   : Byte_Seq (0 .. SM_Len - 1);
      Nonce_B8 : Byte_Array (1 .. 8);
   begin
      Frame_Out := (others => 0);
      Encode_BE64 (Nonce, Nonce_B8);

      for I in 0 .. 7 loop
         M_Buf (N32 (I)) := Nonce_B8 (I + 1);
      end loop;
      for I in 0 .. Payload'Length - 1 loop
         M_Buf (N32 (8 + I)) := Payload (Payload'First + I);
      end loop;

      SPARKNaCl.Sign.Keypair (To_NaCl_32 (Provider_Seed), PK, SK);
      PK_Bytes := SPARKNaCl.Sign.Serialize (PK);
      SPARKNaCl.Sign.Sign (SM_Buf, M_Buf, SK);

      for I in 0 .. Integer (SM_Len) - 1 loop
         Frame_Out (1 + I) := SM_Buf (N32 (I));
      end loop;
      if PK_Bytes (0) = 0 and then Frame_Out (1) = 0 then
         Frame_Out (1) := 0;
      end if;
      Frame_Len := Natural (SM_Len);
   end Sign_Control_Command;

   procedure Verify_Signed_Control_Command
     (Provider_PK  : NakedHyper_Types.Bytes_32;
      Last_Nonce   : in out Unsigned_64;
      Signed_Frame : Byte_Array;
      Status       : out Status_Code;
      Payload_Out  : out Byte_Array;
      Payload_Len  : out Natural)
   is
   begin
      Zeroize_Bytes (Payload_Out);
      Payload_Len := 0;
      Status      := Status_Auth_Failed;

      if Signed_Frame'Length <= Signed_Hdr_Overhead then
         return;
      end if;

      declare
         F_Len    : constant N32 := N32 (Signed_Frame'Length);
         SM_Buf   : Byte_Seq (0 .. F_Len - 1) := (others => 0);
         M_Buf    : Byte_Seq (0 .. F_Len - 1);
         PK       : SPARKNaCl.Sign.Signing_PK;
         Sig_OK   : Boolean;
         M_Actual : I32;
         Nonce_B8 : Byte_Array (1 .. 8) := (others => 0);
         Rx_Nonce : Unsigned_64;
         Body_Len : Natural;
      begin
         for I in 0 .. Signed_Frame'Length - 1 loop
            SM_Buf (N32 (I)) := Signed_Frame (Signed_Frame'First + I);
         end loop;

         SPARKNaCl.Sign.PK_From_Bytes (To_NaCl_32 (Provider_PK), PK);
         SPARKNaCl.Sign.Open (M_Buf, Sig_OK, M_Actual, SM_Buf, PK);

         if not Sig_OK
           or else M_Actual /= I32 (Signed_Frame'Length - Ed25519_Sig_Len)
         then
            return;
         end if;

         for I in 0 .. 7 loop
            Nonce_B8 (I + 1) := M_Buf (N32 (I));
         end loop;
         Rx_Nonce := Decode_BE64 (Nonce_B8);

         if Rx_Nonce <= Last_Nonce then
            Status := Status_Replay_Detected;
            return;
         end if;

         Body_Len := Signed_Frame'Length - Signed_Hdr_Overhead;
         for I in 0 .. Body_Len - 1 loop
            Payload_Out (1 + I) := M_Buf (N32 (8 + I));
         end loop;

         Last_Nonce  := Rx_Nonce;
         Payload_Len := Body_Len;
         Status      := Status_OK;
      end;
   end Verify_Signed_Control_Command;

   procedure Sign_Cell_Manifest
     (Provider_Seed : NakedHyper_Types.Bytes_32;
      Target_Cell   : Cell_ID;
      Build_Seq     : Unsigned_64;
      Image_SHA256  : NakedHyper_Types.Bytes_32;
      Manifest_Out  : out Cell_Manifest_Bytes)
   is
      PK       : SPARKNaCl.Sign.Signing_PK;
      SK       : SPARKNaCl.Sign.Signing_SK;
      PK_Bytes : SPARKNaCl.Bytes_32;
      M_Buf    : Byte_Seq (0 .. 43) := (others => 0);
      SM_Buf   : Byte_Seq (0 .. 107);
      Cell_B4  : Byte_Array (1 .. 4);
      Seq_B8   : Byte_Array (1 .. 8);
   begin
      Manifest_Out := (others => 0);
      Encode_BE32 (Unsigned_32 (Target_Cell), Cell_B4);
      Encode_BE64 (Build_Seq, Seq_B8);

      for I in 0 .. 3 loop
         M_Buf (N32 (I)) := Cell_B4 (I + 1);
      end loop;
      for I in 0 .. 7 loop
         M_Buf (N32 (4 + I)) := Seq_B8 (I + 1);
      end loop;
      for I in 0 .. 31 loop
         M_Buf (N32 (12 + I)) := Image_SHA256 (I + 1);
      end loop;

      SPARKNaCl.Sign.Keypair (To_NaCl_32 (Provider_Seed), PK, SK);
      PK_Bytes := SPARKNaCl.Sign.Serialize (PK);
      SPARKNaCl.Sign.Sign (SM_Buf, M_Buf, SK);

      for I in 0 .. 107 loop
         Manifest_Out (I + 1) := SM_Buf (N32 (I));
      end loop;
      if PK_Bytes (0) = 0 and then Manifest_Out (1) = 0 then
         Manifest_Out (1) := 0;
      end if;
   end Sign_Cell_Manifest;

   procedure Verify_Signed_Cell_Manifest
     (Provider_PK    : NakedHyper_Types.Bytes_32;
      Expected_Cell  : Cell_ID;
      Installed_Seq  : Unsigned_64;
      Actual_SHA256  : NakedHyper_Types.Bytes_32;
      Manifest       : Cell_Manifest_Bytes;
      Verified_Seq   : out Unsigned_64;
      Status         : out Status_Code)
   is
      SM_Buf   : Byte_Seq (0 .. 107) := (others => 0);
      M_Buf    : Byte_Seq (0 .. 107);
      PK       : SPARKNaCl.Sign.Signing_PK;
      Sig_OK   : Boolean;
      M_Actual : I32;
      Cell_B4  : Byte_Array (1 .. 4) := (others => 0);
      Seq_B8   : Byte_Array (1 .. 8) := (others => 0);
      Msg_Hash : NakedHyper_Types.Bytes_32 := (others => 0);
      Rx_Cell  : Unsigned_32;
      Rx_Seq   : Unsigned_64;
   begin
      Verified_Seq := 0;
      Status       := Status_Manifest_Invalid;

      for I in 0 .. 107 loop
         SM_Buf (N32 (I)) := Manifest (I + 1);
      end loop;

      SPARKNaCl.Sign.PK_From_Bytes (To_NaCl_32 (Provider_PK), PK);
      SPARKNaCl.Sign.Open (M_Buf, Sig_OK, M_Actual, SM_Buf, PK);

      if not Sig_OK or else M_Actual /= 44 then
         return;
      end if;

      for I in 0 .. 3 loop
         Cell_B4 (I + 1) := M_Buf (N32 (I));
      end loop;
      for I in 0 .. 7 loop
         Seq_B8 (I + 1) := M_Buf (N32 (4 + I));
      end loop;
      for I in 0 .. 31 loop
         Msg_Hash (I + 1) := M_Buf (N32 (12 + I));
      end loop;

      Rx_Cell := Decode_BE32 (Cell_B4);
      Rx_Seq  := Decode_BE64 (Seq_B8);

      if Rx_Cell /= Unsigned_32 (Expected_Cell)
        or else not Constant_Time_Eq_32 (Msg_Hash, Actual_SHA256)
      then
         Status := Status_Manifest_Invalid;
         return;
      end if;

      if Rx_Seq <= Installed_Seq then
         Status := Status_Rollback_Blocked;
         return;
      end if;

      Verified_Seq := Rx_Seq;
      Status       := Status_OK;
   end Verify_Signed_Cell_Manifest;

end NakedHyper_Crypto;
