with Ada.Text_IO;           use Ada.Text_IO;
with Interfaces;            use Interfaces;
with NakedHyper_Types;      use NakedHyper_Types;
with NakedHyper_Partitions; use NakedHyper_Partitions;
with NakedHyper_S2MMU;      use NakedHyper_S2MMU;
with NakedHyper_IOMMU;      use NakedHyper_IOMMU;
with NakedHyper_Bus;        use NakedHyper_Bus;
with NakedHyper_Crypto;     use NakedHyper_Crypto;
with NakedHyper_Lifecycle;  use NakedHyper_Lifecycle;
with NakedHyper_Control;    use NakedHyper_Control;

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
      Cmd_Reload   : Byte_Array (1 .. 151) := (others => 0);
      Signed_Buf   : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
      Signed_Len   : Natural;
      Fake_Img     : constant Byte_Array (1 .. 64) := (others => 16#5A#);
      Img_Hash     : Bytes_32 := (others => 0);
      Manifest_V2  : Cell_Manifest_Bytes := (others => 0);
      Manifest_V1  : Cell_Manifest_Bytes := (others => 0);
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

      --  Tamper 1 bit of signed payload with higher nonce -> blocked!
      Sign_Control_Command (Provider_Seed, 101, Cmd_Rest, Signed_Buf, Signed_Len);
      Signed_Buf (Signed_Len) := Signed_Buf (Signed_Len) xor 16#01#;
      Execute_Signed_Control_Frame (H, Signed_Buf (1 .. Signed_Len), St);
      Check (St = Status_Auth_Failed and then H.Cells (1).State = Cell_Running,
             "Ed25519 signature verification rejects 1-bit tamper");

      --  Valid signed restart
      Sign_Control_Command (Provider_Seed, 102, Cmd_Rest, Signed_Buf, Signed_Len);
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
      Sign_Control_Command (Provider_Seed, 103, Cmd_Reload, Signed_Buf, Signed_Len);
      Execute_Signed_Control_Frame (H, Signed_Buf (1 .. Signed_Len), St);
      Check (St = Status_Rollback_Blocked and then H.Cells (1).State = Cell_Restarting,
             "Anti-rollback blocks downgraded cell manifest (seq 1 <= 2)");

      --  Valid upgrade manifest (Build_Seq = 3 > 2) -> accepted!
      Sign_Cell_Manifest (Provider_Seed, 1, 3, Img_Hash, Manifest_V2);
      for I in 1 .. Cell_Manifest_Len loop
         Cmd_Reload (43 + I) := Manifest_V2 (I);
      end loop;
      Sign_Control_Command (Provider_Seed, 104, Cmd_Reload, Signed_Buf, Signed_Len);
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

   Put_Line ("[PASS] All" & Natural'Image (Total_Checks)
             & " NakedHyper unit, property, fuzz & isolation assertions passed!");
end Test_NakedHyper_Suite;
