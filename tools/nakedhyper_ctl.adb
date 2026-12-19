with Ada.Command_Line;     use Ada.Command_Line;
with Ada.Sequential_IO;
with Ada.Text_IO;          use Ada.Text_IO;
with Interfaces;           use Interfaces;
with NakedHyper_Types;     use NakedHyper_Types;
with NakedHyper_Crypto;    use NakedHyper_Crypto;
with NakedHyper_Control;   use NakedHyper_Control;

procedure NakedHyper_Ctl is

   Provider_Seed : constant Bytes_32 :=
     (16#4E#, 16#41#, 16#4B#, 16#45#, 16#44#, 16#48#, 16#59#, 16#50#,
      16#45#, 16#52#, 16#5F#, 16#52#, 16#4F#, 16#4F#, 16#54#, 16#5F#,
      16#53#, 16#45#, 16#45#, 16#44#, 16#5F#, 16#32#, 16#30#, 16#32#,
      16#36#, 16#5F#, 16#56#, 16#31#, 16#5F#, 16#4B#, 16#45#, 16#59#);

   Hex_Chars : constant String (1 .. 16) := "0123456789abcdef";

   function To_Hex (B : Byte_Array) return String is
      Out_S : String (1 .. B'Length * 2);
      Pos   : Positive := 1;
   begin
      for I in B'Range loop
         Out_S (Pos)     := Hex_Chars (Natural (Shift_Right (B (I), 4)) + 1);
         Out_S (Pos + 1) := Hex_Chars (Natural (B (I) and 16#0F#) + 1);
         Pos := Pos + 2;
      end loop;
      return Out_S;
   end To_Hex;

   function Nibble (C : Character) return Byte is
   begin
      if C in '0' .. '9' then
         return Byte (Character'Pos (C) - Character'Pos ('0'));
      elsif C in 'a' .. 'f' then
         return Byte (10 + Character'Pos (C) - Character'Pos ('a'));
      elsif C in 'A' .. 'F' then
         return Byte (10 + Character'Pos (C) - Character'Pos ('A'));
      else
         raise Constraint_Error with "Invalid hex digit";
      end if;
   end Nibble;

   function Parse_Hex_32 (S : String) return Bytes_32 is
      Res : Bytes_32 := (others => 0);
   begin
      if S'Length /= 64 then
         raise Constraint_Error with "Expected 64-char SHA-256 hex";
      end if;
      for I in 1 .. 32 loop
         Res (I) := Shift_Left (Nibble (S (S'First + (I - 1) * 2)), 4)
                    or Nibble (S (S'First + (I - 1) * 2 + 1));
      end loop;
      return Res;
   end Parse_Hex_32;

   procedure Encode_U64_BE (V : Unsigned_64; Buf : in out Byte_Array; Pos : Positive) is
   begin
      for B in 0 .. 7 loop
         Buf (Pos + B) := Byte (Shift_Right (V, (7 - B) * 8) and 16#FF#);
      end loop;
   end Encode_U64_BE;

   package Byte_IO is new Ada.Sequential_IO (Byte);

begin
   if Argument_Count < 1 then
      Put_Line ("Usage: nakedhyper_ctl <sign-elf|gen-restart|gen-reload|gen-fault|gen-poweroff|"
                & "gen-reset-topology|gen-config-core|gen-admit-cell|gen-set-noncoop|gen-connect-bus> ...");
      Set_Exit_Status (Failure);
      return;
   end if;

   declare
      Cmd : constant String := Argument (1);
   begin
      if Cmd = "sign-elf" and then Argument_Count = 3 then
         declare
            Path     : constant String := Argument (2);
            Seq      : constant Unsigned_64 := Unsigned_64'Value (Argument (3));
            Max_Size : constant := 1_048_576;
            Raw      : Byte_Array (1 .. Max_Size) := (others => 0);
            Len      : Natural := 0;
            F_In     : Byte_IO.File_Type;
            F_Out    : Byte_IO.File_Type;
            B_Val    : Byte;
            Sha      : Bytes_32 := (others => 0);
            Manifest : Cell_Manifest_Bytes := (others => 0);
         begin
            Byte_IO.Open (F_In, Byte_IO.In_File, Path);
            while not Byte_IO.End_Of_File (F_In) and then Len < Max_Size loop
               Byte_IO.Read (F_In, B_Val);
               Len := Len + 1;
               Raw (Len) := B_Val;
            end loop;
            Byte_IO.Close (F_In);

            Compute_SHA256 (Raw (1 .. Len), Sha);
            Sign_Cell_Manifest (Provider_Seed, 1, Seq, Sha, Manifest);

            Byte_IO.Create (F_Out, Byte_IO.Out_File, Path & ".manifest");
            for I in Manifest'Range loop
               Byte_IO.Write (F_Out, Manifest (I));
            end loop;
            Byte_IO.Close (F_Out);
            Put_Line ("[SIGN] Signed " & Path & " (" & Natural'Image (Len)
                      & " bytes, seq=" & Unsigned_64'Image (Seq)
                      & ") -> SHA256=" & To_Hex (Sha));
         end;

      elsif Cmd = "gen-restart" and then Argument_Count = 3 then
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Cell       : constant Cell_ID := Cell_ID'Value (Argument (3));
            Payload    : constant Byte_Array (1 .. 2) := (Op_Begin_Restart, Byte (Cell));
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      elsif Cmd = "gen-reload" and then Argument_Count = 7 then
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Cell       : constant Cell_ID := Cell_ID'Value (Argument (3));
            Keep_Arena : constant Byte := Byte (Natural'Value (Argument (4)));
            Entry_PA   : constant Unsigned_64 := Unsigned_64'Value (Argument (5));
            Img_Hash   : constant Bytes_32 := Parse_Hex_32 (Argument (6));
            Build_Seq  : constant Unsigned_64 := Unsigned_64'Value (Argument (7));
            Manifest   : Cell_Manifest_Bytes := (others => 0);
            Payload    : Byte_Array (1 .. 151) := (others => 0);
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Sign_Cell_Manifest (Provider_Seed, Cell, Build_Seq, Img_Hash, Manifest);
            Payload (1) := Op_Complete_Reload;
            Payload (2) := Byte (Cell);
            Payload (3) := Keep_Arena;
            Encode_U64_BE (Entry_PA, Payload, 4);
            for I in 1 .. 32 loop
               Payload (11 + I) := Img_Hash (I);
            end loop;
            for I in 1 .. Cell_Manifest_Len loop
               Payload (43 + I) := Manifest (I);
            end loop;
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      elsif Cmd = "gen-fault" and then Argument_Count = 3 then
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Cell       : constant Cell_ID := Cell_ID'Value (Argument (3));
            Payload    : constant Byte_Array (1 .. 2) := (Op_Arm_Fault_Test, Byte (Cell));
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      elsif Cmd = "gen-poweroff" and then Argument_Count = 2 then
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Payload    : constant Byte_Array (1 .. 1) := (1 => Op_System_Poweroff);
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      elsif Cmd = "gen-reset-topology" and then Argument_Count = 2 then
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Payload    : constant Byte_Array (1 .. 1) := (1 => Op_Reset_Topology);
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      elsif Cmd = "gen-config-core" and then Argument_Count = 7 then
         --  gen-config-core <nonce> <core> <mode:1=ded,2=frac> <reserve_0_99> <wc:0|1> <period_us>
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Core_B     : constant Byte := Byte (Natural'Value (Argument (3)));
            Mode_B     : constant Byte := Byte (Natural'Value (Argument (4)));
            Res_B      : constant Byte := Byte (Natural'Value (Argument (5)));
            WC_B       : constant Byte := Byte (Natural'Value (Argument (6)));
            Per_Us     : constant Unsigned_64 := Unsigned_64'Value (Argument (7));
            Payload    : Byte_Array (1 .. 13) := (others => 0);
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Payload (1) := Op_Config_Core;
            Payload (2) := Core_B;
            Payload (3) := Mode_B;
            Payload (4) := Res_B;
            Payload (5) := WC_B;
            Encode_U64_BE (Per_Us, Payload, 6);
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      elsif Cmd = "gen-admit-cell" and then Argument_Count = 6 then
         --  gen-admit-cell <nonce> <cell_id> <core> <share_1_100> <flags_0_3>
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Cell_B     : constant Byte := Byte (Natural'Value (Argument (3)));
            Core_B     : constant Byte := Byte (Natural'Value (Argument (4)));
            Share_B    : constant Byte := Byte (Natural'Value (Argument (5)));
            Flags_B    : constant Byte := Byte (Natural'Value (Argument (6)));
            Payload    : constant Byte_Array (1 .. 5) :=
              (Op_Admit_Cell, Cell_B, Core_B, Share_B, Flags_B);
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      elsif Cmd = "gen-set-noncoop" and then Argument_Count = 4 then
         --  gen-set-noncoop <nonce> <cell_id> <enable_0_1>
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Cell_B     : constant Byte := Byte (Natural'Value (Argument (3)));
            En_B       : constant Byte := Byte (Natural'Value (Argument (4)));
            Payload    : constant Byte_Array (1 .. 3) := (Op_Set_NonCoop, Cell_B, En_B);
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      elsif Cmd = "gen-connect-bus" and then Argument_Count = 5 then
         --  gen-connect-bus <nonce> <ch_id> <prod_cell> <cons_cell>
         declare
            Nonce      : constant Unsigned_64 := Unsigned_64'Value (Argument (2));
            Ch_B       : constant Byte := Byte (Natural'Value (Argument (3)));
            Prod_B     : constant Byte := Byte (Natural'Value (Argument (4)));
            Cons_B     : constant Byte := Byte (Natural'Value (Argument (5)));
            Payload    : constant Byte_Array (1 .. 4) := (Op_Connect_Bus, Ch_B, Prod_B, Cons_B);
            Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
            Signed_Len : Natural;
         begin
            Sign_Control_Command (Provider_Seed, Nonce, Payload, Signed_Buf, Signed_Len);
            Put_Line (To_Hex (Signed_Buf (1 .. Signed_Len)));
         end;

      else
         Put_Line ("ERROR: Invalid nakedhyper_ctl arguments");
         Set_Exit_Status (Failure);
      end if;
   end;
end NakedHyper_Ctl;
