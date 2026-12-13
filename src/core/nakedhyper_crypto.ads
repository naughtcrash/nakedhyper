pragma SPARK_Mode (On);

with Interfaces;       use Interfaces;
with NakedHyper_Types; use NakedHyper_Types;

package NakedHyper_Crypto is

   Ed25519_Sig_Len      : constant := 64;
   Nonce_Header_Len     : constant := 8;
   Signed_Hdr_Overhead  : constant := Ed25519_Sig_Len + Nonce_Header_Len; --  72 bytes
   Max_Ctrl_Payload_Len : constant := 256;
   Max_Signed_Ctrl_Len  : constant := Signed_Hdr_Overhead + Max_Ctrl_Payload_Len;

   --  Cell Manifest Wire Format (108 bytes):
   --    [1..64]   Ed25519 Signature over bytes [65..108]
   --    [65..68]  Target Cell_ID (Big-Endian Unsigned_32)
   --    [69..76]  Monotonic Build_Seq (Big-Endian Unsigned_64)
   --    [77..108] Expected Cell Binary SHA-256 Digest (32 bytes)
   Cell_Manifest_Len : constant := 108;
   subtype Cell_Manifest_Bytes is Byte_Array (1 .. Cell_Manifest_Len);

   procedure Derive_Ed25519_Public_Key
     (Secret_Seed : Bytes_32;
      Public_Key  : out Bytes_32)
   with
     Global => null;

   procedure Compute_SHA256
     (Data       : Byte_Array;
      Digest_Out : out Bytes_32)
   with
     Global => null,
     Pre    => Data'Length in 1 .. 1_048_576;

   procedure Sign_Control_Command
     (Provider_Seed : Bytes_32;
      Nonce         : Unsigned_64;
      Payload       : Byte_Array;
      Frame_Out     : out Byte_Array;
      Frame_Len     : out Natural)
   with
     Global => null,
     Pre    => Payload'Length in 1 .. Max_Ctrl_Payload_Len
               and then Frame_Out'First = 1
               and then Frame_Out'Length >= Max_Signed_Ctrl_Len,
     Post   => Frame_Len = Signed_Hdr_Overhead + Payload'Length;

   procedure Verify_Signed_Control_Command
     (Provider_PK  : Bytes_32;
      Last_Nonce   : in out Unsigned_64;
      Signed_Frame : Byte_Array;
      Status       : out Status_Code;
      Payload_Out  : out Byte_Array;
      Payload_Len  : out Natural)
   with
     Global => null,
     Pre    => Signed_Frame'Length <= Max_Signed_Ctrl_Len
               and then Payload_Out'First = 1
               and then Payload_Out'Length >= Max_Ctrl_Payload_Len,
     Post   => Status in Status_OK | Status_Auth_Failed | Status_Replay_Detected
               and then
               (if Status = Status_OK then
                   Payload_Len in 1 .. Max_Ctrl_Payload_Len
                   and then Last_Nonce > Last_Nonce'Old
                else
                   Payload_Len = 0
                   and then Last_Nonce = Last_Nonce'Old
                   and then (for all I in Payload_Out'Range => Payload_Out (I) = 0));

   procedure Sign_Cell_Manifest
     (Provider_Seed : Bytes_32;
      Target_Cell   : Cell_ID;
      Build_Seq     : Unsigned_64;
      Image_SHA256  : Bytes_32;
      Manifest_Out  : out Cell_Manifest_Bytes)
   with
     Global => null;

   procedure Verify_Signed_Cell_Manifest
     (Provider_PK    : Bytes_32;
      Expected_Cell  : Cell_ID;
      Installed_Seq  : Unsigned_64;
      Actual_SHA256  : Bytes_32;
      Manifest       : Cell_Manifest_Bytes;
      Verified_Seq   : out Unsigned_64;
      Status         : out Status_Code)
   with
     Global => null,
     Post   => Status not in Status_Auth_Failed | Status_Replay_Detected
               and then (if Status = Status_OK then
                   Verified_Seq > Installed_Seq
                else
                   Verified_Seq = 0);

end NakedHyper_Crypto;
