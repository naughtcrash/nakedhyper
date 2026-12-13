with Ada.Text_IO;             use Ada.Text_IO;
with Interfaces;              use Interfaces;
with NakedHyper_Types;        use NakedHyper_Types;
with NakedHyper_Partitions;   use NakedHyper_Partitions;
with NakedHyper_S2MMU;        use NakedHyper_S2MMU;
with NakedHyper_IOMMU;        use NakedHyper_IOMMU;
with NakedHyper_Bus;          use NakedHyper_Bus;
with NakedHyper_Crypto;       use NakedHyper_Crypto;
with NakedHyper_Lifecycle;    use NakedHyper_Lifecycle;
with NakedHyper_Control;      use NakedHyper_Control;
with NakedHyper_Arch_Spec;    use NakedHyper_Arch_Spec;
with NakedHyper_Runtime_Core; use NakedHyper_Runtime_Core;

procedure Test_NakedHyper_Suite is

   Total_Checks : Natural := 0;

   procedure Check (Cond : Boolean; Msg : String) is
   begin
      if not Cond then
         Put_Line ("[FAIL] " & Msg);
         raise Program_Error with Msg;
      end if;
      Total_Checks := Total_Checks + 1;
   end Check;

   Seed_State : Unsigned_64 := 16#9E37_79B9_7F4A_7C15#;

   function Next_Rand return Unsigned_64 is
      X : Unsigned_64 := Seed_State;
   begin
      X := X xor Shift_Left (X, 13);
      X := X xor Shift_Right (X, 7);
      X := X xor Shift_Left (X, 17);
      Seed_State := X;
      return X;
   end Next_Rand;

   procedure Encode_U64_BE (V : Unsigned_64; Buf : in out Byte_Array; Pos : Positive) is
   begin
      for B in 0 .. 7 loop
         Buf (Pos + B) := Byte (Shift_Right (V, (7 - B) * 8) and 16#FF#);
      end loop;
   end Encode_U64_BE;

   Provider_Seed : constant Bytes_32 :=
     (16#4E#, 16#41#, 16#4B#, 16#45#, 16#44#, 16#48#, 16#59#, 16#50#,
      16#45#, 16#52#, 16#5F#, 16#52#, 16#4F#, 16#4F#, 16#54#, 16#5F#,
      16#53#, 16#45#, 16#45#, 16#44#, 16#5F#, 16#32#, 16#30#, 16#32#,
      16#36#, 16#5F#, 16#56#, 16#31#, 16#5F#, 16#4B#, 16#45#, 16#59#);
   Provider_PK   : Bytes_32 := (others => 0);

begin
   Put_Line ("=== NakedHyper Unit, Property, Fuzz & Crypto Isolation Suite ===");

   Derive_Ed25519_Public_Key (Provider_Seed, Provider_PK);
   Check (Provider_PK = Pinned_Provider_PK,
          "Pinned_Provider_PK matches derived Ed25519 root public key");

   ---------------------------------------------------------------------------
   --  1. Spatial Partitioning, Second-Level W^X MMU & IOMMU Isolation
   ---------------------------------------------------------------------------
   declare
      P      : Partition_Table;
      IO     : IOMMU_Table;
      S2_A1  : S2_L2_Table;
      S2_A2  : S2_L2_Table;
      S2_X1  : S2_L2_Table;
      S2_X2  : S2_L2_Table;
      St     : Status_Code;
   begin
      Init_Partitions (P);
      Init_IOMMU (IO);

      --  Hypervisor frames 0..7 are strictly protected
      for F in Hypervisor_Frame_Index loop
         Check (P.Frames (F).Kind = Frame_Hypervisor, "Hyp frame kind");
         Check (not Cell_Owns_Frame (P, 1, F), "Hyp frame never owned by cell");
      end loop;

      Assign_Core (P, 1, 1, St);
      Check (St = Status_OK, "Assign core 1 -> Cell 1");
      Assign_Core (P, 2, 1, St);
      Check (St = Status_Resource_Busy, "Reject duplicate core 1 -> Cell 2");
      Assign_Core (P, 2, 2, St);
      Check (St = Status_OK, "Assign core 2 -> Cell 2");

      --  Reject executable device MMIO
      Allocate_Cell_Frame (P, 1, 16, Perm_RX, Mem_Device_MMIO, False, St);
      Check (St = Status_Permission_Denied, "Reject RX on Device MMIO");

      --  Allocate disjoint code (RX) and arena (RW) frames for Cell 1 & Cell 2
      Allocate_Cell_Frame (P, 1, 8,  Perm_RX, Mem_Normal_WB, False, St);
      Check (St = Status_OK, "Cell 1 RX code frame 8");
      Allocate_Cell_Frame (P, 1, 9,  Perm_RW, Mem_Normal_WB, True,  St);
      Check (St = Status_OK, "Cell 1 RW arena frame 9");
      Allocate_Cell_Frame (P, 2, 8,  Perm_RW, Mem_Normal_WB, False, St);
      Check (St = Status_Resource_Busy, "Reject overlapping frame 8 for Cell 2");
      Allocate_Cell_Frame (P, 2, 10, Perm_RX, Mem_Normal_WB, False, St);
      Check (St = Status_OK, "Cell 2 RX code frame 10");
      Allocate_Cell_Frame (P, 2, 11, Perm_RW, Mem_Normal_WB, True,  St);
      Check (St = Status_OK, "Cell 2 RW arena frame 11");

      --  Build ARM64 Stage-2 & x86-64 NPT tables and verify W^X + Disjointness
      Build_Cell_S2_Table (P, 1, Arch_ARM64_EL2, S2_A1);
      Build_Cell_S2_Table (P, 2, Arch_ARM64_EL2, S2_A2);
      Build_Cell_S2_Table (P, 1, Arch_X86_64_SVM, S2_X1);
      Build_Cell_S2_Table (P, 2, Arch_X86_64_SVM, S2_X2);

      for F in Frame_Index loop
         if F in Hypervisor_Frame_Index then
            Check (S2_A1 (F) = 0 and then S2_A2 (F) = 0, "ARM64 S2 unmaps hypervisor");
            Check (S2_X1 (F) = 0 and then S2_X2 (F) = 0, "x86 NPT unmaps hypervisor");
         end if;
         Check (not (S2_A1 (F) /= 0 and then S2_A2 (F) /= 0), "ARM64 S2 strictly disjoint");
         Check (not (S2_X1 (F) /= 0 and then S2_X2 (F) /= 0), "x86 NPT strictly disjoint");
         Check (not (ARM64_S2_Is_Writable (S2_A1 (F)) and then ARM64_S2_Is_Executable (S2_A1 (F))),
                "ARM64 S2 W^X");
         Check (not (X86_NPT_Is_Writable (S2_X1 (F)) and then X86_NPT_Is_Executable (S2_X1 (F))),
                "x86 NPT W^X");
      end loop;

      --  IOMMU DMA isolation & quiescing checks
      Assign_Device (IO, 1, 1, 16#0A00_0000#, St);
      Check (St = Status_OK, "Assign dev 1 -> Cell 1");
      Check (not Authorize_DMA_Transfer (IO, P, 1, 9, True), "DMA blocked before enable");
      Enable_Cell_Devices (IO, 1);
      Check (Authorize_DMA_Transfer (IO, P, 1, 9, True), "DMA allowed to Cell 1 RW frame 9");
      Check (not Authorize_DMA_Transfer (IO, P, 1, 8, True), "Write DMA blocked to Cell 1 RX frame 8");
      Check (not Authorize_DMA_Transfer (IO, P, 1, 11, True), "Cross-cell DMA blocked to Cell 2 frame 11");
      Check (not Authorize_DMA_Transfer (IO, P, 1, 0, False), "Hypervisor DMA blocked to frame 0");
      Quiesce_Cell_Devices (IO, 1);
      Check (not Authorize_DMA_Transfer (IO, P, 1, 9, True), "DMA blocked immediately on quiesce");
   end;

   ---------------------------------------------------------------------------
   --  2. Independent Cell Restart, Hitless Arena Warm-Upgrade & NakedBus IPC
   ---------------------------------------------------------------------------
   declare
      H        : Hypervisor_State;
      St       : Status_Code;
      Send_Buf : Bus_Payload := (others => 16#AA#);
      Recv_Buf : Bus_Payload := (others => 0);
      Recv_Len : Bus_Payload_Len;
      Ep       : Unsigned_64;
   begin
      Init_Hypervisor (H, Provider_PK);
      Configure_Static_Cell (H, 1, 1, 8,  9,  16#0100_0000#, St);
      Check (St = Status_OK, "Configure Cell 1");
      Configure_Static_Cell (H, 2, 2, 10, 11, 16#0140_0000#, St);
      Check (St = Status_OK, "Configure Cell 2");
      Configure_Static_Cell (H, 3, 3, 12, 13, 16#0180_0000#, St);
      Check (St = Status_OK, "Configure Cell 3");

      Configure_Channel (H.Bus, 1, 1, 2, St);
      Check (St = Status_OK, "NakedBus Ch1: Cell 1 -> Cell 2");
      Configure_Channel (H.Bus, 2, 2, 3, St);
      Check (St = Status_OK, "NakedBus Ch2: Cell 2 -> Cell 3");

      --  Anti-rollback enforced even on initial Boot_Configured_Cell (Build_Seq = 0 rejected)
      Boot_Configured_Cell (H, 1, 0, St);
      Check (St = Status_Rollback_Blocked and then H.Cells (1).State = Cell_Stopped,
             "Reject Build_Seq = 0 on initial cell boot");

      Boot_Configured_Cell (H, 1, 1, St);
      Check (St = Status_OK and then H.Cells (1).State = Cell_Running, "Boot Cell 1");
      Boot_Configured_Cell (H, 2, 1, St);
      Check (St = Status_OK and then H.Cells (2).State = Cell_Running, "Boot Cell 2");
      Boot_Configured_Cell (H, 3, 1, St);
      Check (St = Status_OK and then H.Cells (3).State = Cell_Running, "Boot Cell 3");
      Mark_Cell_Arena_Initialized (H, 1);
      Mark_Cell_Arena_Initialized (H, 2);

      --  Send IPC on Ch1 (1->2) and Ch2 (2->3)
      Bus_Send (H.Bus, 1, 1, Send_Buf, 32, St);
      Check (St = Status_OK, "Bus_Send Ch1");
      Bus_Send (H.Bus, 2, 2, Send_Buf, 16, St);
      Check (St = Status_OK, "Bus_Send Ch2");

      --  Wrong caller rejected
      Bus_Send (H.Bus, 1, 2, Send_Buf, 16, St);
      Check (St = Status_Permission_Denied, "Reject unauthorized Bus_Send");

      --  Simulate Stage-2 fault in Cell 1: Cell 2 and Cell 3 stay Running!
      Trap_Cell_Fault (H, 1, 16#9200_004F#);
      Check (H.Cells (1).State = Cell_Faulted, "Cell 1 quarantined");
      Check (H.Cells (2).State = Cell_Running and then H.Cells (2).Epoch = 1,
             "Cell 2 uninterrupted during Cell 1 fault");
      Check (H.Cells (3).State = Cell_Running and then H.Cells (3).Epoch = 1,
             "Cell 3 uninterrupted during Cell 1 fault");

      --  Restart Cell 1 with Preserve_Arena => True (Hitless Warm Restart)
      Begin_Cell_Restart (H, 1, St);
      Check (St = Status_OK, "Begin_Cell_Restart Cell 1");

      --  Attempt to boot BEFORE scrubbing frames must fail closed!
      Complete_Cell_Reload_And_Boot (H, 1, 16#0100_0000#, 2, St);
      Check (St = Status_Not_Scrubbed, "Block boot before memory scrub");

      Mark_Cell_Frames_Scrubbed (H, 1, Preserve_Arena => True, Status => St);
      Check (St = Status_OK and then H.Cells (1).Arena_Valid, "Warm scrub preserves Arena_Valid");

      --  Attempt rollback Build_Seq = 1 <= Installed_Seq = 1 directly on Lifecycle -> blocked!
      Complete_Cell_Reload_And_Boot (H, 1, 16#0100_0000#, 1, St);
      Check (St = Status_Rollback_Blocked and then H.Cells (1).State = Cell_Restarting,
             "Lifecycle enforces strict Build_Seq > Installed_Seq");

      Complete_Cell_Reload_And_Boot (H, 1, 16#0100_0000#, 2, St);
      Check (St = Status_OK and then H.Cells (1).State = Cell_Running and then H.Cells (1).Epoch = 2,
             "Cell 1 independently rebooted at Epoch 2");
      Check (H.Cells (2).State = Cell_Running and then H.Cells (2).Epoch = 1,
             "Cell 2 remained at Epoch 1 throughout Cell 1 restart");

      --  Cell 2 reading Ch1 gets clean Status_Channel_Reset notification first,
      --  while Ch2 (Cell 2 -> Cell 3) was completely untouched!
      Bus_Recv (H.Bus, 1, 2, Recv_Buf, Recv_Len, Ep, St);
      Check (St = Status_Channel_Reset and then Ep = 2, "Ch1 reports epoch reset");
      Bus_Recv (H.Bus, 2, 3, Recv_Buf, Recv_Len, Ep, St);
      Check (St = Status_OK and then Recv_Len = 16 and then Ep = 1,
             "Unrelated Ch2 (2->3) completely unaffected by Cell 1 restart");
   end;

   ---------------------------------------------------------------------------
   --  3. Ed25519 Signed Control Plane, Anti-Replay & Anti-Rollback Verification
   ---------------------------------------------------------------------------
   declare
      H            : Hypervisor_State;
      St           : Status_Code;
      Cmd_Boot     : Byte_Array (1 .. 10) := (others => 0);
      Cmd_Rest     : Byte_Array (1 .. 2)  := (Op_Begin_Restart, 1);
      Cmd_Fault    : Byte_Array (1 .. 2)  := (Op_Arm_Fault_Test, 1);
      Cmd_Pwr      : Byte_Array (1 .. 1)  := (1 => Op_System_Poweroff);
      Cmd_Reload   : Byte_Array (1 .. 151) := (others => 0);
      Signed_Buf   : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
      Signed_Len   : Natural;
      Fake_Img     : constant Byte_Array (1 .. 64) := (others => 16#5A#);
      Img_Hash     : Bytes_32 := (others => 0);
      Manifest_V2  : Cell_Manifest_Bytes := (others => 0);
      Manifest_V1  : Cell_Manifest_Bytes := (others => 0);
      Outcome      : Control_Outcome_Kind;
      Tgt_Cell     : Cell_ID;
      Rel_Req      : Verified_Reload_Request;
   begin
      Init_Hypervisor (H, Provider_PK);
      Configure_Static_Cell (H, 1, 1, 8, 9, 16#0100_0000#, St);
      Check (St = Status_OK, "Configure Cell 1 for signed control test");

      Cmd_Boot (1) := Op_Boot_Cell;
      Cmd_Boot (2) := 1;
      Encode_U64_BE (2, Cmd_Boot, 3);

      Sign_Control_Command (Provider_Seed, 100, Cmd_Boot, Signed_Buf, Signed_Len);
      Execute_Signed_Control_Frame (H, Signed_Buf (1 .. Signed_Len), St);
      Check (St = Status_OK and then H.Cells (1).State = Cell_Running
             and then H.Cells (1).Installed_Seq = 2,
             "Signed CMD_BOOT_CELL accepted (seq=2)");

      --  Replay identical signed frame -> blocked!
      Execute_Signed_Control_Frame (H, Signed_Buf (1 .. Signed_Len), St);
      Check (St = Status_Replay_Detected, "Monotonic anti-replay blocks duplicate nonce");

      --  Tamper 1 bit of signed payload with higher nonce -> blocked & nonce NOT burned!
      Sign_Control_Command (Provider_Seed, 101, Cmd_Rest, Signed_Buf, Signed_Len);
      Signed_Buf (Signed_Len) := Signed_Buf (Signed_Len) xor 16#01#;
      Execute_Signed_Control_Frame (H, Signed_Buf (1 .. Signed_Len), St);
      Check (St = Status_Auth_Failed and then H.Cells (1).State = Cell_Running
             and then H.Last_Nonce = 100,
             "Ed25519 signature verification rejects 1-bit tamper without burning nonce");

      --  Signed Op_Arm_Fault_Test MUST be rejected in production mode (Allow_Fault_Inject=False)
      --  AND MUST burn its valid nonce so an attacker/operator cannot replay it later!
      Sign_Control_Command (Provider_Seed, 101, Cmd_Fault, Signed_Buf, Signed_Len);
      Authorize_Signed_Control_Frame
        (H                  => H,
         Signed_Frame       => Signed_Buf (1 .. Signed_Len),
         Allow_Fault_Inject => False,
         Outcome            => Outcome,
         Target_Cell_Out    => Tgt_Cell,
         Reload_Req_Out     => Rel_Req,
         Status             => St);
      Check (Outcome = Outcome_Rejected and then St = Status_Permission_Denied
             and then H.Last_Nonce = 101,
             "Production mode rejects signed Op_Arm_Fault_Test and burns nonce");

      --  Signed Op_System_Poweroff authorized cleanly via Ed25519 control plane
      Sign_Control_Command (Provider_Seed, 102, Cmd_Pwr, Signed_Buf, Signed_Len);
      Authorize_Signed_Control_Frame
        (H                  => H,
         Signed_Frame       => Signed_Buf (1 .. Signed_Len),
         Allow_Fault_Inject => False,
         Outcome            => Outcome,
         Target_Cell_Out    => Tgt_Cell,
         Reload_Req_Out     => Rel_Req,
         Status             => St);
      Check (Outcome = Outcome_Authorized_Poweroff and then St = Status_OK
             and then H.Last_Nonce = 102,
             "Signed Op_System_Poweroff authorized");

      --  Valid signed restart
      Sign_Control_Command (Provider_Seed, 103, Cmd_Rest, Signed_Buf, Signed_Len);
      Execute_Signed_Control_Frame (H, Signed_Buf (1 .. Signed_Len), St);
      Check (St = Status_OK and then H.Cells (1).State = Cell_Restarting,
             "Valid signed CMD_BEGIN_RESTART");

      --  Attempt downgrade manifest (Build_Seq = 1 <= Installed_Seq = 2) -> blocked!
      Compute_SHA256 (Fake_Img, Img_Hash);
      Sign_Cell_Manifest (Provider_Seed, 1, 1, Img_Hash, Manifest_V1);
      Cmd_Reload (1) := Op_Complete_Reload;
      Cmd_Reload (2) := 1;
      Cmd_Reload (3) := 1;
      Encode_U64_BE (16#0100_0000#, Cmd_Reload, 4);
      for I in 1 .. 32 loop
         Cmd_Reload (11 + I) := Img_Hash (I);
      end loop;
      for I in 1 .. Cell_Manifest_Len loop
         Cmd_Reload (43 + I) := Manifest_V1 (I);
      end loop;
      Sign_Control_Command (Provider_Seed, 104, Cmd_Reload, Signed_Buf, Signed_Len);
      Execute_Signed_Control_Frame (H, Signed_Buf (1 .. Signed_Len), St);
      Check (St = Status_Rollback_Blocked and then H.Cells (1).State = Cell_Restarting,
             "Anti-rollback blocks downgraded cell manifest (seq 1 <= 2)");

      --  Valid upgrade manifest (Build_Seq = 3 > 2) -> accepted!
      Sign_Cell_Manifest (Provider_Seed, 1, 3, Img_Hash, Manifest_V2);
      for I in 1 .. Cell_Manifest_Len loop
         Cmd_Reload (43 + I) := Manifest_V2 (I);
      end loop;
      Sign_Control_Command (Provider_Seed, 105, Cmd_Reload, Signed_Buf, Signed_Len);
      Execute_Signed_Control_Frame (H, Signed_Buf (1 .. Signed_Len), St);
      Check (St = Status_OK and then H.Cells (1).State = Cell_Running
             and then H.Cells (1).Installed_Seq = 3,
             "Signed live cell upgrade to seq=3 succeeded");
   end;

   ---------------------------------------------------------------------------
   --  4. Randomized Property-Based Partition/MMU/IOMMU/Lifecycle Stress (5,000)
   --     & Adversarial Control-Plane Protocol Fuzzer (2,000 mutations)
   ---------------------------------------------------------------------------
   declare
      H  : Hypervisor_State;
      S2 : S2_L2_Table;
      St : Status_Code;
   begin
      Init_Hypervisor (H, Provider_PK);
      for Step in 1 .. 5_000 loop
         declare
            R    : constant Unsigned_64 := Next_Rand;
            C    : constant Cell_ID := Cell_ID (1 + Natural (R mod Unsigned_64 (Max_Cells)));
            Act  : constant Natural := Natural (Shift_Right (R, 8) mod 6);
            Frm1 : constant Allocatable_Frame_Index :=
              Allocatable_Frame_Index (8 + Natural (Shift_Right (R, 16) mod 120));
            Frm2 : constant Allocatable_Frame_Index :=
              Allocatable_Frame_Index (128 + Natural (Shift_Right (R, 24) mod 120));
            Cr   : constant Guest_Core_ID :=
              Guest_Core_ID (1 + Natural (Shift_Right (R, 32) mod 15));
         begin
            case Act is
               when 0 =>
                  Configure_Static_Cell (H, C, Cr, Frm1, Frm2, 16#0100_0000#, St);
               when 1 =>
                  Boot_Configured_Cell (H, C, H.Cells (C).Installed_Seq + 1, St);
               when 2 =>
                  if H.Cells (C).State = Cell_Running then
                     Trap_Cell_Fault (H, C, R);
                  end if;
               when 3 =>
                  Begin_Cell_Restart (H, C, St);
               when 4 =>
                  Mark_Cell_Frames_Scrubbed (H, C, (R and 1) = 1, St);
               when others =>
                  Complete_Cell_Reload_And_Boot
                    (H, C, 16#0100_0000#, H.Cells (C).Installed_Seq + 1, St);
            end case;

            Check (Hypervisor_Well_Formed (H), "Hypervisor_Well_Formed invariant");
            Build_Cell_S2_Table (H.Partitions, C, Arch_ARM64_EL2, S2);
            Check (S2 (0) = 0 and then S2 (7) = 0, "Hyp frames unmapped in S2");
         end;
      end loop;

      --  2,000 adversarial fuzzed control frames: must NEVER mutate state or crash
      declare
         Snap : constant Hypervisor_State := H;
      begin
         for Fuzz in 1 .. 2_000 loop
            declare
               Len : constant Natural := Natural (Next_Rand mod Unsigned_64 (Max_Signed_Ctrl_Len + 1));
               Buf : Byte_Array (1 .. Len) := (others => 0);
            begin
               for I in Buf'Range loop
                  Buf (I) := Byte (Next_Rand and 16#FF#);
               end loop;
               Execute_Signed_Control_Frame (H, Buf, St);
               Check (St in Status_Auth_Failed | Status_Replay_Detected,
                      "Fuzzed unsigned control frame rejected");
               Check (H = Snap, "Fuzzed frame causes zero state mutation");
            end;
         end loop;
      end;
   end;

   ---------------------------------------------------------------------------
   --  5. Verified Runtime Codecs, Serial Parser & Production Policy Lockdown
   ---------------------------------------------------------------------------
   declare
      Dec_Buf   : U64_Dec_Buffer;
      First_Idx : Positive;
      Acc       : Serial_Line_Accumulator;
      Line_Buf  : String (1 .. Max_Serial_Line_Len);
      Line_Len  : Serial_Line_Range;
      Ready     : Boolean;
      Kind      : Parsed_Serial_Kind;
      Hex_F     : Positive;
      Hex_L     : Natural;
      F_Cell    : Cell_ID;
      Raw_Frame : Byte_Array (1 .. Max_Signed_Ctrl_Len);
      Raw_Len   : Natural;
      Dec_St    : Hex_Decode_Status;
   begin
      --  Exhaustive byte-to-hex-to-byte bijection over 0 .. 255
      for B in Byte'Range loop
         declare
            Pair : constant Hex_Byte_Pair := Encode_Hex_Byte (B);
            Hi   : constant Integer := Hex_Val (Pair (1));
            Lo   : constant Integer := Hex_Val (Pair (2));
         begin
            Check (Hi in 0 .. 15 and then Lo in 0 .. 15
                   and then Byte (Hi * 16 + Lo) = B,
                   "Hex_Val / Encode_Hex_Byte round-trip bijection");
         end;
      end loop;

      --  Lowercase hex acceptance & non-hex rejection over all 256 characters
      for Code in 0 .. 255 loop
         declare
            Ch : constant Character := Character'Val (Code);
            V  : constant Integer   := Hex_Val (Ch);
         begin
            if Ch in '0' .. '9' | 'A' .. 'F' | 'a' .. 'f' then
               Check (V in 0 .. 15, "Valid hex digit accepted");
            else
               Check (V = -1, "Non-hex character rejected with -1");
            end if;
         end;
      end loop;

      --  Format_U64 & Format_Hex64 boundary checks
      Format_U64 (0, Dec_Buf, First_Idx);
      Check (Dec_Buf (First_Idx .. 20) = "0", "Format_U64 (0)");
      Format_U64 (Unsigned_64'Last, Dec_Buf, First_Idx);
      Check (Dec_Buf (First_Idx .. 20) = "18446744073709551615", "Format_U64 (U64'Last)");
      Check (Format_Hex64 (0) = "0x0000000000000000", "Format_Hex64 (0)");
      Check (Format_Hex64 (16#DEAD_BEEF_CAFE_0123#) = "0xDEADBEEFCAFE0123",
             "Format_Hex64 canonical uppercase");

      --  Feed_Serial_Char bounded line framing (including >768 overflow clamp)
      for I in 1 .. 900 loop
         Feed_Serial_Char (Acc, 'A', Line_Buf, Line_Len, Ready);
         Check (not Ready, "No premature line ready without CR/LF");
      end loop;
      Feed_Serial_Char (Acc, ASCII.LF, Line_Buf, Line_Len, Ready);
      Check (Ready and then Line_Len = Max_Serial_Line_Len and then Acc.Len = 0,
             "Overlong serial input clamped cleanly without buffer overflow");

      --  Production vs Diagnostic serial command policy checks (Defect B-4 regression)
      Parse_Serial_Line ("PING", False, False, Kind, Hex_F, Hex_L, F_Cell);
      Check (Kind = Serial_Cmd_Ping, "PING allowed in production");
      Parse_Serial_Line ("STATUS", False, False, Kind, Hex_F, Hex_L, F_Cell);
      Check (Kind = Serial_Cmd_Status, "STATUS allowed in production");

      Parse_Serial_Line ("INJECT_FAULT 1", False, False, Kind, Hex_F, Hex_L, F_Cell);
      Check (Kind = Serial_Cmd_Rejected_Prod_Policy,
             "Unsigned INJECT_FAULT 1 blocked in production profile");
      Parse_Serial_Line ("POWEROFF", False, False, Kind, Hex_F, Hex_L, F_Cell);
      Check (Kind = Serial_Cmd_Rejected_Prod_Policy,
             "Unsigned POWEROFF blocked in production profile");

      Parse_Serial_Line ("INJECT_FAULT 2", True, True, Kind, Hex_F, Hex_L, F_Cell);
      Check (Kind = Serial_Cmd_Diag_Inject_Fault and then F_Cell = 2,
             "Diagnostic profile parses INJECT_FAULT 2");
      Parse_Serial_Line ("POWEROFF", True, False, Kind, Hex_F, Hex_L, F_Cell);
      Check (Kind = Serial_Cmd_Diag_Poweroff,
             "Diagnostic profile parses POWEROFF");

      Parse_Serial_Line ("SIGNED 01abEF", False, False, Kind, Hex_F, Hex_L, F_Cell);
      Check (Kind = Serial_Cmd_Signed_Hex and then Hex_F = 8 and then Hex_L = 13,
             "SIGNED hex payload slice extracted accurately");

      --  Decode_Signed_Hex_Frame valid & adversarial fuzz tests (1,000 inputs)
      Decode_Signed_Hex_Frame ("01abEF", Raw_Frame, Raw_Len, Dec_St);
      Check (Dec_St = Hex_Decode_OK and then Raw_Len = 3
             and then Raw_Frame (1) = 16#01#
             and then Raw_Frame (2) = 16#AB#
             and then Raw_Frame (3) = 16#EF#,
             "Decode_Signed_Hex_Frame decodes mixed-case hex");

      Decode_Signed_Hex_Frame ("01A", Raw_Frame, Raw_Len, Dec_St);
      Check (Dec_St = Hex_Decode_Bad_Len and then Raw_Len = 0,
             "Odd-length hex rejected");

      for Fuzz in 1 .. 1_000 loop
         declare
            SLen : constant Natural := Natural (Next_Rand mod 600);
            S    : String (1 .. SLen);
         begin
            for K in S'Range loop
               S (K) := Character'Val (Natural (Next_Rand and 16#FF#));
            end loop;
            Decode_Signed_Hex_Frame (S, Raw_Frame, Raw_Len, Dec_St);
            if Dec_St /= Hex_Decode_OK then
               Check (Raw_Len = 0 and then Raw_Frame (1) = 0
                      and then Raw_Frame (Max_Signed_Ctrl_Len) = 0,
                      "Rejected hex frame leaves zeroed output buffer");
            else
               Check (SLen mod 2 = 0 and then Raw_Len = SLen / 2
                      and then Raw_Len in 1 .. Max_Signed_Ctrl_Len,
                      "Accepted hex frame satisfies length contract");
            end if;
         end;
      end loop;
   end;

   ---------------------------------------------------------------------------
   --  6. Verified Hardware Data Construction, Full 2 MiB Scrub Plans & Exits
   ---------------------------------------------------------------------------
   declare
      P          : Partition_Table;
      S2_ARM     : S2_L2_Table;
      S2_X86     : S2_L2_Table;
      Plan       : Cell_Scrub_Plan;
      St         : Status_Code;
      ARM_L1     : Page_512_U64;
      ARM_L2     : Page_512_U64;
      ARM_Ctx    : ARM64_Guest_Ctx;
      VMCB       : Page_4K_Bytes;
      GPRs       : X86_Guest_GPRs;
      X86_PML4   : Page_512_U64;
      X86_PDPT   : Page_512_U64;
      X86_PD     : Page_512_U64;
      G_PML4     : Page_512_U64;
      G_PDPT     : Page_512_U64;
      G_PD       : Page_512_U64;
      Entry_PA   : Unsigned_64;
      Ex         : Guest_Exit_Info;
      VTTBR_1    : Unsigned_64;
      VTTBR_2    : Unsigned_64;
   begin
      Init_Partitions (P);
      Allocate_Cell_Frame (P, 1, 8,  Perm_RX, Mem_Normal_WB, False, St);
      Allocate_Cell_Frame (P, 1, 9,  Perm_RW, Mem_Normal_WB, True,  St);
      Allocate_Cell_Frame (P, 2, 10, Perm_RX, Mem_Normal_WB, False, St);
      Allocate_Cell_Frame (P, 2, 11, Perm_RW, Mem_Normal_WB, True,  St);

      --  Defect B-2 Regression: Full 512 x 4 KiB (2 MiB) frame scrubbing plans
      Compute_Cell_Scrub_Plan (P, 1, 8, 9, False, True, Plan, St);
      Check (St = Status_OK
             and then Plan.Code_Start_Page_4K = 0
             and then Plan.Code_Page_Count_4K = 512
             and then Plan.Data_Start_Page_4K = 0
             and then Plan.Data_Page_Count_4K = 512
             and then not Plan.Preserving_Arena,
             "Cold scrub covers full 2 MiB code + full 2 MiB data frames");

      Compute_Cell_Scrub_Plan (P, 1, 8, 9, True, True, Plan, St);
      Check (St = Status_OK
             and then Plan.Code_Page_Count_4K = 512
             and then Plan.Data_Start_Page_4K = 1
             and then Plan.Data_Page_Count_4K = 511
             and then Plan.Preserving_Arena,
             "Authorized warm scrub preserves 4 KiB arena page 0 and scrubs pages 1..511");

      --  Preserve_Arena=True when Arena_Valid=False MUST scrub all 512 pages!
      Compute_Cell_Scrub_Plan (P, 1, 8, 9, True, False, Plan, St);
      Check (St = Status_OK
             and then Plan.Data_Start_Page_4K = 0
             and then Plan.Data_Page_Count_4K = 512
             and then not Plan.Preserving_Arena,
             "Uninitialized arena forces full 512-page data scrub even if Preserve_Arena=True");

      --  Cross-cell frame ownership mismatch rejected
      Compute_Cell_Scrub_Plan (P, 1, 8, 11, False, False, Plan, St);
      Check (St = Status_Permission_Denied,
             "Scrub plan rejects unowned cross-cell Data_Frame");

      --  Boot config & Entry_PA validation
      Check (not Validate_Boot_Config (2, True), "Reject < 3 physical cores");
      Check (not Validate_Boot_Config (4, False), "Reject missing hardware virtualization");
      Check (Validate_Boot_Config (4, True), "Accept 4-core hardware virtualization");
      Check (Validate_Cell_Entry_PA (Arch_ARM64_EL2, 8, 16#4100_0000#), "Valid ARM64 Cell 1 Entry_PA");
      Check (not Validate_Cell_Entry_PA (Arch_ARM64_EL2, 8, 16#4000_0000#),
             "Reject hypervisor physical address as guest Entry_PA");
      Check (Validate_Cell_Entry_PA (Arch_X86_64_SVM, 8, 16#0100_0000#), "Valid x86 Cell 1 Entry_PA");
      Check (not Validate_Cell_Entry_PA (Arch_X86_64_SVM, 8, 16#0140_0000#),
             "Reject Cell 2 code PA as Cell 1 Entry_PA");

      --  ARM64 VTTBR_EL2 VMID isolation, Stage-2 hierarchy & guest exit decoding
      VTTBR_1 := Encode_ARM64_VTTBR (1, 16#4020_0000#);
      VTTBR_2 := Encode_ARM64_VTTBR (2, 16#4020_2000#);
      Check (Shift_Right (VTTBR_1, 48) = 1 and then Shift_Right (VTTBR_2, 48) = 2
             and then Shift_Right (VTTBR_1, 48) /= Shift_Right (VTTBR_2, 48),
             "Distinct non-zero hardware VMIDs encoded in VTTBR_EL2[63:48]");

      Build_Cell_S2_Table (P, 1, Arch_ARM64_EL2, S2_ARM);
      Build_ARM64_S2_Hierarchy (S2_ARM, 16#4020_1000#, ARM_L1, ARM_L2);
      Check (ARM_L1 (1) = 16#4020_1003# and then ARM_L1 (0) = 0 and then ARM_L2 (0) = 0,
             "ARM64 Stage-2 L1/L2 hierarchy unmaps hypervisor & MMIO");

      Build_ARM64_Initial_Context (1, 8, 9, 11, VTTBR_1, ARM_Ctx, Entry_PA);
      Check (ARM64_Context_Isolation_Safe (ARM_Ctx, 8, 9)
             and then Entry_PA = 16#4100_0000#,
             "ARM64 initial context enforces EL1h mode and cell frame bounds");

      Prepare_ARM64_Guest_Step (ARM_Ctx, Action_Continue, 42);
      ARM_Ctx (35) := Shift_Left (16#16#, 26); --  EC = 0x16 (HVC64)
      ARM_Ctx (0)  := HC_Heartbeat_Poll;
      ARM_Ctx (1)  := 777;
      ARM_Ctx (2)  := 1;
      Ex := Decode_ARM64_Guest_Exit (ARM_Ctx);
      Check (Ex.Kind = Exit_Hypercall and then Ex.Arg0 = HC_Heartbeat_Poll
             and then Ex.Arg1 = 777 and then Ex.Arg2 = 1,
             "Decode_ARM64_Guest_Exit decodes HVC64 hypercall");

      ARM_Ctx (35) := Shift_Left (16#24#, 26); --  EC = 0x24 (Stage-2 Data Abort)
      ARM_Ctx (36) := 16#0000_0ABC#;
      ARM_Ctx (37) := 16#0000_0000_0041_6000#;
      Ex := Decode_ARM64_Guest_Exit (ARM_Ctx);
      Check (Ex.Kind = Exit_Stage2_Violation and then Ex.Fault_GPA = 16#4160_0ABC#,
             "Decode_ARM64_Guest_Exit reconstructs exact 48-bit Fault_GPA from HPFAR_EL2");

      ARM_Ctx (35) := 0; --  .Lel2_lower_async zeroed ESR_EL2
      Ex := Decode_ARM64_Guest_Exit (ARM_Ctx);
      Check (Ex.Kind = Exit_Unexpected_Trap,
             "Async exception zeroed ESR_EL2 classifies as Exit_Unexpected_Trap (never HVC)");

      --  x86-64 Byte-Packed VMCB, NPT & VMEXIT decoding
      Build_Cell_S2_Table (P, 1, Arch_X86_64_SVM, S2_X86);
      Build_X86_NPT_Hierarchy (S2_X86, 16#0030_1000#, 16#0030_2000#, X86_PML4, X86_PDPT, X86_PD);
      Check (X86_PML4 (0) = 16#0030_1007# and then X86_PDPT (0) = 16#0030_2007#
             and then X86_PD (0) = 0,
             "x86-64 3-level NPT hierarchy unmaps hypervisor frames 0..7");

      Build_X86_Guest_Identity_PT (9, G_PML4, G_PDPT, G_PD);
      Check (G_PML4 (0) = (Frame_To_Phys_Addr (9) + 16#001F_D000# or 16#07#),
             "x86-64 guest Stage-1 identity page tables anchored in Data_Frame");

      Build_X86_Initial_VMCB (1, 8, 9, 11, 16#0030_0000#, VMCB, GPRs, Entry_PA);
      Check (X86_VMCB_Isolation_Safe (VMCB, 1)
             and then VMCB_Read_U64 (VMCB, VMCB_Off_RIP) = 16#0100_0000#
             and then VMCB_Read_U64 (VMCB, VMCB_Off_RSP) = 16#0120_0000# + X86_Guest_Stack_Offset,
             "x86-64 byte-packed VMCB enforces NP_Enable=1, ASID=1, and isolated stack");

      Prepare_X86_Guest_Step (VMCB, GPRs, Action_Inject_Rogue_Read, 99);
      Check (VMCB_Read_U64 (VMCB, VMCB_Off_RAX) = Action_Inject_Rogue_Read
             and then GPRs (0) = 99,
             "Prepare_X86_Guest_Step injects RAX/RBX without altering NP_Enable/NCR3");

      VMCB_Write_U64 (VMCB, VMCB_Off_Exit_Code, 16#0081#); --  VMMCALL
      GPRs (4) := HC_Bus_Send;
      GPRs (3) := 1;
      GPRs (2) := 16#55#;
      Decode_X86_Guest_Exit (VMCB, GPRs, Ex);
      Check (Ex.Kind = Exit_Hypercall and then Ex.Arg0 = HC_Bus_Send
             and then VMCB_Read_U64 (VMCB, VMCB_Off_RIP) = 16#0100_0003#,
             "Decode_X86_Guest_Exit decodes VMMCALL and advances RIP by 3 bytes");

      VMCB_Write_U64 (VMCB, VMCB_Off_Exit_Code, 16#0400#); --  Nested Page Fault (#NPF)
      VMCB_Write_U64 (VMCB, VMCB_Off_Exit_Info2, 16#0160_0000#);
      Decode_X86_Guest_Exit (VMCB, GPRs, Ex);
      Check (Ex.Kind = Exit_Stage2_Violation and then Ex.Fault_GPA = 16#0160_0000#,
             "Decode_X86_Guest_Exit decodes Nested Page Fault GPA");
   end;

   ---------------------------------------------------------------------------
   --  7. Multi-Core Lease Race Freedom, Stale-Epoch Drops, Post-Load SHA
   --     Memory-Corruption Fault Injection & 5,000-Step Concurrent Stress
   ---------------------------------------------------------------------------
   declare
      RT         : Runtime_Context;
      S2_C1      : S2_L2_Table;
      S2_C2      : S2_L2_Table;
      St         : Status_Code;
      Img_V1     : constant Byte_Array (1 .. 64) := (others => 16#11#);
      Img_V2     : constant Byte_Array (1 .. 64) := (others => 16#22#);
      Sha_V1     : Bytes_32 := (others => 0);
      Sha_V2     : Bytes_32 := (others => 0);
      Bad_Sha    : Bytes_32 := (others => 16#FF#);
      Can_Run    : Boolean;
      Run_Cell   : Cell_ID;
      Lease_Ep   : Unsigned_64;
      R0, R1     : Unsigned_64;
      Stale_Drop : Boolean;
      Trapped    : Boolean;
      Ex         : Guest_Exit_Info;
      Cmd_Rest   : constant Byte_Array (1 .. 2) := (Op_Begin_Restart, 1);
      Cmd_Reload : Byte_Array (1 .. 151) := (others => 0);
      Manifest   : Cell_Manifest_Bytes := (others => 0);
      Signed_Buf : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
      Signed_Len : Natural;
      Outcome    : Control_Outcome_Kind;
      Tgt_Cell   : Cell_ID;
      Rel_Req    : Verified_Reload_Request;
      Use_V2     : Boolean;
      Unk_Hash   : Boolean;
      Plan       : Cell_Scrub_Plan;
      Nonce_Ctr  : Unsigned_64 := 1;
   begin
      Compute_SHA256 (Img_V1, Sha_V1);
      Compute_SHA256 (Img_V2, Sha_V2);

      Init_Runtime_State
        (RT       => RT,
         Arch     => Arch_ARM64_EL2,
         Sha_V1   => Sha_V1,
         Sha_V2   => Sha_V2,
         Entry_1  => 16#4100_0000#,
         Entry_2  => 16#4140_0000#,
         S2_Cell1 => S2_C1,
         S2_Cell2 => S2_C2,
         Status   => St);
      Check (St = Status_OK and then Runtime_Well_Formed (RT),
             "Init_Runtime_State boots Cell 1 & Cell 2 cleanly");

      --  DEFECT B-1 REGRESSION: Core 1 enters guest execution at Epoch 1,
      --  Core 0 initiates signed restart while Core 1 is in-flight!
      Acquire_Guest_Step_Lease (RT, 1, Can_Run, Run_Cell, Lease_Ep, R0, R1);
      Check (Can_Run and then Run_Cell = 1 and then Lease_Ep = 1
             and then RT.Leases (1).Active,
             "Core 1 acquires execution lease at Epoch 1");

      Sign_Control_Command (Provider_Seed, Nonce_Ctr, Cmd_Rest, Signed_Buf, Signed_Len);
      Nonce_Ctr := Nonce_Ctr + 1;
      Authorize_Signed_Control_Frame
        (RT.H, Signed_Buf (1 .. Signed_Len), False, Outcome, Tgt_Cell, Rel_Req, St);
      Check (Outcome = Outcome_Pending_Quiesce_Ack and then St = Status_OK
             and then not Cell_Execution_Quiesced (RT, 1),
             "Cell 1 NOT quiesced while Core 1 still holds in-flight guest step lease");

      --  Core 1 exits from prior guest step with a hypercall (or Stage-2 fault):
      --  Commit_Guest_Step_Exit MUST drop the stale exit and release the lease!
      Ex := (Kind      => Exit_Hypercall,
             Arg0      => HC_Heartbeat_Poll,
             Arg1      => 16#CAFE#,
             Arg2      => 1,
             Fault_GPA => 0,
             Syndrome  => 0);
      Commit_Guest_Step_Exit (RT, 1, 1, Lease_Ep, Ex, False, Stale_Drop, Trapped);
      Check (Stale_Drop and then not Trapped
             and then Cell_Execution_Quiesced (RT, 1)
             and then RT.H.Cells (1).State = Cell_Restarting
             and then RT.Telemetry (1).Arena_Value = 0,
             "Stale guest exit dropped cleanly and Cell 1 now fully quiesced");

      --  Core 1 attempting to acquire another lease while Restarting is blocked
      Acquire_Guest_Step_Lease (RT, 1, Can_Run, Run_Cell, Lease_Ep, R0, R1);
      Check (not Can_Run and then not RT.Leases (1).Active,
             "Core 1 blocked from entering guest while Cell 1 is Restarting");

      --  DEFECT B-3 REGRESSION A: Wrong Entry_PA in signed Complete_Reload rejected!
      Sign_Cell_Manifest (Provider_Seed, 1, 2, Sha_V2, Manifest);
      Cmd_Reload (1) := Op_Complete_Reload;
      Cmd_Reload (2) := 1;
      Cmd_Reload (3) := 1;
      Encode_U64_BE (16#4140_0000#, Cmd_Reload, 4); --  Cell 2's PA instead of Cell 1!
      for I in 1 .. 32 loop
         Cmd_Reload (11 + I) := Sha_V2 (I);
      end loop;
      for I in 1 .. Cell_Manifest_Len loop
         Cmd_Reload (43 + I) := Manifest (I);
      end loop;
      Sign_Control_Command (Provider_Seed, Nonce_Ctr, Cmd_Reload, Signed_Buf, Signed_Len);
      Nonce_Ctr := Nonce_Ctr + 1;
      Authorize_Signed_Control_Frame
        (RT.H, Signed_Buf (1 .. Signed_Len), False, Outcome, Tgt_Cell, Rel_Req, St);
      Check (Outcome = Outcome_Pending_HW_Reload and then St = Status_OK,
             "Phase 1 authorizes signed reload request without prematurely booting");

      Prepare_Verified_Hardware_Reload (RT, Rel_Req, Use_V2, Unk_Hash, Plan, St);
      Check (St = Status_Manifest_Invalid and then RT.H.Cells (1).State = Cell_Restarting,
             "Prepare_Verified_Hardware_Reload rejects out-of-frame Entry_PA");

      --  DEFECT B-3 REGRESSION B: Post-load RAM SHA-256 memory-corruption fault injection!
      Encode_U64_BE (16#4100_0000#, Cmd_Reload, 4); --  Valid Cell 1 Entry_PA
      Sign_Control_Command (Provider_Seed, Nonce_Ctr, Cmd_Reload, Signed_Buf, Signed_Len);
      Nonce_Ctr := Nonce_Ctr + 1;
      Authorize_Signed_Control_Frame
        (RT.H, Signed_Buf (1 .. Signed_Len), False, Outcome, Tgt_Cell, Rel_Req, St);
      Prepare_Verified_Hardware_Reload (RT, Rel_Req, Use_V2, Unk_Hash, Plan, St);
      Check (St = Status_OK and then Use_V2 and then not Unk_Hash,
             "Valid reload hardware plan prepared");

      --  Inject corrupted post-load RAM hash -> MUST fail closed in Cell_Restarting!
      Finalize_Verified_Hardware_Reload (RT, Rel_Req, 16#4100_0000#, Bad_Sha, St);
      Check (St = Status_Manifest_Invalid
             and then RT.H.Cells (1).State = Cell_Restarting
             and then not RT.H.Cells (1).Code_Scrubbed
             and then Cell_Execution_Quiesced (RT, 1),
             "Corrupted post-load RAM SHA-256 fails closed without booting cell");

      --  Valid post-load RAM hash -> commits Epoch 2 and boots Cell 1!
      Finalize_Verified_Hardware_Reload (RT, Rel_Req, 16#4100_0000#, Sha_V2, St);
      Check (St = Status_OK
             and then RT.H.Cells (1).State = Cell_Running
             and then RT.H.Cells (1).Epoch = 2
             and then RT.H.Cells (1).Installed_Seq = 2,
             "Verified post-load RAM SHA-256 commits Epoch 2 live upgrade");

      --  5,000-Step Randomized Multi-Core Concurrent Execution, IPC & Restart Stress
      for Step in 1 .. 5_000 loop
         declare
            R      : constant Unsigned_64 := Next_Rand;
            Core   : constant Guest_Core_ID := (if (R and 1) = 0 then 1 else 2);
            Cell   : constant Cell_ID := (if Core = 1 then 1 else 2);
            Action : constant Natural := Natural (Shift_Right (R, 4) mod 6);
            Ent_PA : constant Unsigned_64 :=
              (if Cell = 1 then 16#4100_0000# else 16#4140_0000#);
         begin
            case Action is
               when 0 =>
                  if not RT.Leases (Cell).Active then
                     Acquire_Guest_Step_Lease (RT, Core, Can_Run, Run_Cell, Lease_Ep, R0, R1);
                  end if;
               when 1 =>
                  if RT.Leases (Cell).Active then
                     Ex := (Kind      => Exit_Hypercall,
                            Arg0      => 1 + (Shift_Right (R, 12) mod 3),
                            Arg1      => (if Cell = 1 then 1 else 2),
                            Arg2      => Shift_Right (R, 20) and 16#FF#,
                            Fault_GPA => 0,
                            Syndrome  => 0);
                     Commit_Guest_Step_Exit
                       (RT, Core, Cell, RT.Leases (Cell).Lease_Epoch, Ex, False, Stale_Drop, Trapped);
                  end if;
               when 2 =>
                  if RT.Leases (Cell).Active then
                     Ex := (Kind      => Exit_Stage2_Violation,
                            Arg0      => 0,
                            Arg1      => 0,
                            Arg2      => 0,
                            Fault_GPA => 16#4160_0000#,
                            Syndrome  => 16#9200_004F#);
                     Commit_Guest_Step_Exit
                       (RT, Core, Cell, RT.Leases (Cell).Lease_Epoch, Ex, False, Stale_Drop, Trapped);
                  end if;
               when 3 =>
                  if RT.H.Cells (Cell).State in Cell_Running | Cell_Faulted then
                     declare
                        CR : constant Byte_Array (1 .. 2) := (Op_Begin_Restart, Byte (Cell));
                     begin
                        Sign_Control_Command (Provider_Seed, Nonce_Ctr, CR, Signed_Buf, Signed_Len);
                        Nonce_Ctr := Nonce_Ctr + 1;
                        Authorize_Signed_Control_Frame
                          (RT.H, Signed_Buf (1 .. Signed_Len), False, Outcome, Tgt_Cell, Rel_Req, St);
                     end;
                  end if;
               when 4 =>
                  --  Attempt stale-epoch exit check whenever lease is active
                  if RT.Leases (Cell).Active then
                     Ex := (Kind      => Exit_Hypercall,
                            Arg0      => HC_Heartbeat_Poll,
                            Arg1      => 999,
                            Arg2      => 2,
                            Fault_GPA => 0,
                            Syndrome  => 0);
                     Commit_Guest_Step_Exit
                       (RT, Core, Cell, RT.Leases (Cell).Lease_Epoch, Ex, False, Stale_Drop, Trapped);
                     if RT.H.Cells (Cell).State = Cell_Restarting then
                        Check (Stale_Drop, "In-flight exit during restart MUST be dropped");
                     end if;
                  end if;
               when others =>
                  if RT.H.Cells (Cell).State = Cell_Restarting
                    and then Cell_Execution_Quiesced (RT, Cell)
                  then
                     declare
                        Next_Seq : constant Unsigned_64 := RT.H.Cells (Cell).Installed_Seq + 1;
                        Pick_Sha : constant Bytes_32 :=
                          (if (R and 8) = 0 then Sha_V1 else Sha_V2);
                        Inject_Bad_RAM : constant Boolean := (Shift_Right (R, 28) mod 8) = 0;
                     begin
                        Sign_Cell_Manifest (Provider_Seed, Cell, Next_Seq, Pick_Sha, Manifest);
                        Cmd_Reload (1) := Op_Complete_Reload;
                        Cmd_Reload (2) := Byte (Cell);
                        Cmd_Reload (3) := Byte (if (R and 16) = 0 then 0 else 1);
                        Encode_U64_BE (Ent_PA, Cmd_Reload, 4);
                        for I in 1 .. 32 loop
                           Cmd_Reload (11 + I) := Pick_Sha (I);
                        end loop;
                        for I in 1 .. Cell_Manifest_Len loop
                           Cmd_Reload (43 + I) := Manifest (I);
                        end loop;
                        Sign_Control_Command
                          (Provider_Seed, Nonce_Ctr, Cmd_Reload, Signed_Buf, Signed_Len);
                        Nonce_Ctr := Nonce_Ctr + 1;
                        Authorize_Signed_Control_Frame
                          (RT.H, Signed_Buf (1 .. Signed_Len), False, Outcome, Tgt_Cell, Rel_Req, St);
                        Check (Outcome = Outcome_Pending_HW_Reload, "Reload authorized");
                        Prepare_Verified_Hardware_Reload (RT, Rel_Req, Use_V2, Unk_Hash, Plan, St);
                        Check (St = Status_OK and then Scrub_Plan_Covers_Required_Regions (Plan),
                               "Scrub plan covers required regions");
                        Finalize_Verified_Hardware_Reload
                          (RT, Rel_Req, Ent_PA,
                           (if Inject_Bad_RAM then Bad_Sha else Pick_Sha), St);
                        if Inject_Bad_RAM then
                           Check (St = Status_Manifest_Invalid
                                  and then RT.H.Cells (Cell).State = Cell_Restarting,
                                  "Injected RAM corruption fails closed");
                        else
                           Check (St = Status_OK
                                  and then RT.H.Cells (Cell).State = Cell_Running,
                                  "Clean reload boots cell into Running");
                        end if;
                     end;
                  end if;
            end case;

            Check (Runtime_Well_Formed (RT), "Runtime_Well_Formed invariant preserved");
         end;
      end loop;
   end;

   Put_Line ("[PASS] All" & Natural'Image (Total_Checks)
             & " NakedHyper unit, property, fuzz & isolation assertions passed!");
end Test_NakedHyper_Suite;
