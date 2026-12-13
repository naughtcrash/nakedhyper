pragma SPARK_Mode (On);

with Interfaces;              use Interfaces;
with NakedHyper_Build_Config;
with NakedHyper_S2MMU;        use NakedHyper_S2MMU;
with NakedHyper_Crypto;       use NakedHyper_Crypto;
with NakedHyper_Lifecycle;    use NakedHyper_Lifecycle;
with NakedHyper_Control;      use NakedHyper_Control;
with NakedHyper_Arch_Spec;    use NakedHyper_Arch_Spec;
with NakedHyper_Runtime_Core; use NakedHyper_Runtime_Core;
with NakedHyper_HW;           use NakedHyper_HW;

package body NakedHyper_Runtime is

   RT : Runtime_Context;

   Max_Quiesce_Polls : constant := 200_000;

   function Ghost_Runtime_Ready return Boolean is
     (Runtime_Well_Formed (RT));

   procedure Put_U64 (V : Unsigned_64)
     with Global => (In_Out => HW_Serial_State)
   is
      Buf   : U64_Dec_Buffer;
      First : Positive;
   begin
      Format_U64 (V, Buf, First);
      Serial_Put (Buf (First .. Buf'Last));
   end Put_U64;

   procedure Put_Hex64 (V : Unsigned_64)
     with Global => (In_Out => HW_Serial_State)
   is
   begin
      Serial_Put (Format_Hex64 (V));
   end Put_Hex64;

   procedure Put_Hex_Bytes (B : Byte_Array)
     with Global => (In_Out => HW_Serial_State)
   is
   begin
      for I in B'Range loop
         Serial_Put (Encode_Hex_Byte (B (I)));
      end loop;
   end Put_Hex_Bytes;

   --  ======================================================================
   --  Dedicated Physical Core Worker (Core 1 -> Cell 1, Core 2 -> Cell 2)
   --  ======================================================================
   procedure AP_Cell_Worker (Core : Guest_Core_ID) is
      Boot_OK       : Boolean;
      Can_Run       : Boolean;
      My_Cell       : Cell_ID;
      Lease_Ep      : Unsigned_64;
      R0, R1        : Unsigned_64;
      Ex            : Guest_Exit_Info;
      Stale_Dropped : Boolean;
      Fault_Trapped : Boolean;
   begin
      loop
         Boot_OK := HW_Is_Boot_Ready;
         exit when Boot_OK;
         HW_Pause;
         pragma Loop_Invariant (not Ghost_Lock_Held);
         pragma Loop_Invariant (Runtime_Well_Formed (RT));
      end loop;

      loop
         pragma Loop_Invariant (not Ghost_Lock_Held);
         pragma Loop_Invariant (Runtime_Well_Formed (RT));
         pragma Loop_Invariant (Ghost_Boot_Published);
         pragma Loop_Invariant (Ghost_S2_Installed (1) and then Ghost_S2_Installed (2));
         pragma Loop_Invariant (Ghost_Payload_Loaded (1) and then Ghost_Payload_Loaded (2));

         HW_Spin_Lock;
         Acquire_Guest_Step_Lease
           (RT              => RT,
            Core            => Core,
            Can_Run_Out     => Can_Run,
            Cell_Out        => My_Cell,
            Lease_Epoch_Out => Lease_Ep,
            Ret0_Out        => R0,
            Ret1_Out        => R1);
         if Can_Run and then My_Cell not in 1 .. 2 then
            --  Defensive guard: only cells 1..2 have Stage-2 tables installed
            RT.Leases (My_Cell).Active := False;
            Can_Run := False;
         end if;
         HW_Spin_Unlock;

         if not Can_Run then
            HW_Pause;
         else
            --  Execute real hardware-virtualized guest cell (EL1h+VTTBR_EL2 or SVM VMRUN+NPT)
            HW_Run_Guest_Step (My_Cell, R0, R1, Ex);

            HW_Spin_Lock;
            if RT.Leases (My_Cell).Active
              and then RT.Leases (My_Cell).Owner_Core = Core
              and then RT.H.Cells (My_Cell).Fault_Count < Unsigned_64'Last
            then
               Commit_Guest_Step_Exit
                 (RT                 => RT,
                  Core               => Core,
                  Cell               => My_Cell,
                  Lease_Epoch        => Lease_Ep,
                  Ex                 => Ex,
                  Allow_Fault_Inject => NakedHyper_Build_Config.Allow_Fault_Injection,
                  Stale_Dropped_Out  => Stale_Dropped,
                  Fault_Trapped_Out  => Fault_Trapped);
            else
               RT.Leases (My_Cell).Active := False;
               Stale_Dropped := True;
               Fault_Trapped := False;
            end if;
            HW_Spin_Unlock;

            if Fault_Trapped and then not Stale_Dropped then
               Serial_Put ("[TRAP] Hardware Second-Level MMU Fault Quarantined! cell=");
               Put_U64 (Unsigned_64 (My_Cell));
               Serial_Put (" core=");
               Put_U64 (Unsigned_64 (Core));
               Serial_Put (" fault_gpa=");
               Put_Hex64 (Ex.Fault_GPA);
               Serial_Put (" syndrome=");
               Put_Hex64 (Ex.Syndrome);
               Serial_Put_Line ("");
            end if;
         end if;
      end loop;
   end AP_Cell_Worker;

   procedure Print_Status
   with
     Global => (In_Out => (HW_Lock_State, HW_Serial_State),
                Input  => RT),
     Pre    => not Ghost_Lock_Held and then Runtime_Well_Formed (RT),
     Post   => not Ghost_Lock_Held and then Runtime_Well_Formed (RT)
   is
      C1_Rec : Cell_Record;
      C2_Rec : Cell_Record;
      T1_Rec : Cell_Telemetry;
      T2_Rec : Cell_Telemetry;
   begin
      --  Snapshot state under spinlock, then release lock BEFORE slow UART I/O!
      HW_Spin_Lock;
      C1_Rec := RT.H.Cells (1);
      C2_Rec := RT.H.Cells (2);
      T1_Rec := RT.Telemetry (1);
      T2_Rec := RT.Telemetry (2);
      HW_Spin_Unlock;

      Serial_Put ("+STATUS c1(state=");
      Serial_Put (State_Name (C1_Rec.State));
      Serial_Put (",ep=");
      Put_U64 (C1_Rec.Epoch);
      Serial_Put (",seq=");
      Put_U64 (C1_Rec.Installed_Seq);
      Serial_Put (",ver=");
      Put_U64 (T1_Rec.Running_Ver);
      Serial_Put (",ticks=");
      Put_U64 (T1_Rec.Ticks);
      Serial_Put (",arena=");
      Put_U64 (T1_Rec.Arena_Value);
      Serial_Put (",faults=");
      Put_U64 (C1_Rec.Fault_Count);
      Serial_Put (") c2(state=");
      Serial_Put (State_Name (C2_Rec.State));
      Serial_Put (",ep=");
      Put_U64 (C2_Rec.Epoch);
      Serial_Put (",seq=");
      Put_U64 (C2_Rec.Installed_Seq);
      Serial_Put (",ver=");
      Put_U64 (T2_Rec.Running_Ver);
      Serial_Put (",ticks=");
      Put_U64 (T2_Rec.Ticks);
      Serial_Put (",arena=");
      Put_U64 (T2_Rec.Arena_Value);
      Serial_Put (",bus_rx=");
      Put_U64 (T2_Rec.Bus_Rx_Cnt);
      Serial_Put (",bus_resets=");
      Put_U64 (T2_Rec.Bus_Resets);
      Serial_Put_Line (")");
   end Print_Status;

   --  Bounded multi-core quiescence barrier:
   --  Releases spinlock while polling so the target AP core can finish its current
   --  step and release RT.Leases(Target_Cell).Active inside Commit_Guest_Step_Exit.
   procedure Wait_For_Cell_Core_Quiesced
     (Target_Cell  : Cell_ID;
      Quiesced_Out : out Boolean)
   with
     Global => (In_Out => (HW_Lock_State, HW_Platform_State),
                Input  => RT),
     Pre    => Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Runtime_Well_Formed (RT),
     Post   => Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Runtime_Well_Formed (RT)
               and then (if Quiesced_Out then not RT.Leases (Target_Cell).Active)
   is
      Rem_Polls : Natural := Max_Quiesce_Polls;
   begin
      while RT.Leases (Target_Cell).Active and then Rem_Polls > 0 loop
         pragma Loop_Invariant (Ghost_Lock_Held);
         pragma Loop_Invariant (Ghost_Boot_Published);
         pragma Loop_Invariant (Runtime_Well_Formed (RT));
         pragma Loop_Variant (Decreases => Rem_Polls);
         HW_Spin_Unlock;
         HW_Pause;
         HW_Spin_Lock;
         Rem_Polls := Rem_Polls - 1;
      end loop;
      Quiesced_Out := not RT.Leases (Target_Cell).Active;
   end Wait_For_Cell_Core_Quiesced;

   procedure Handle_Signed_Hex
     (Hex_Str            : String;
      Shutdown_Authorized : out Boolean)
   with
     Global => (In_Out   => (RT, HW_Lock_State, HW_Serial_State, HW_Platform_State,
                             HW_Guest_Mem_State, HW_Guest_Ctx_State),
                Proof_In => HW_MMU_State),
     Pre    => not Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Ghost_S2_Installed (1)
               and then Ghost_S2_Installed (2)
               and then Ghost_Payload_Loaded (1)
               and then Ghost_Payload_Loaded (2)
               and then Runtime_Well_Formed (RT)
               and then Hex_Str'Last < Integer'Last - 2,
     Post   => not Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Ghost_S2_Installed (1)
               and then Ghost_S2_Installed (2)
               and then Ghost_Payload_Loaded (1)
               and then Ghost_Payload_Loaded (2)
               and then Runtime_Well_Formed (RT)
   is
      Frame        : Byte_Array (1 .. Max_Signed_Ctrl_Len);
      Raw_Len      : Natural;
      Dec_St       : Hex_Decode_Status;
      Outcome      : Control_Outcome_Kind;
      Target_C     : Cell_ID;
      Reload_Req   : Verified_Reload_Request;
      St           : Status_Code;
      Ack_Nonce    : Unsigned_64;
      Unknown_Hash : Boolean := False;
      Quiesced     : Boolean;
   begin
      Shutdown_Authorized := False;
      Decode_Signed_Hex_Frame (Hex_Str, Frame, Raw_Len, Dec_St);

      if Dec_St = Hex_Decode_Bad_Len then
         Serial_Put_Line ("-SIGNED_ERR BAD_HEX_LEN");
         return;
      elsif Dec_St = Hex_Decode_Bad_Char then
         Serial_Put_Line ("-SIGNED_ERR BAD_HEX_CHAR");
         return;
      end if;

      HW_Spin_Lock;

      if (for some C in Cell_ID => RT.H.Cells (C).Epoch >= Unsigned_64'Last - 1)
        or else (for some Ch in Channel_ID =>
                   RT.H.Bus.Channels (Ch).Epoch >= Unsigned_64'Last - 1)
      then
         HW_Spin_Unlock;
         Serial_Put_Line ("-SIGNED_ERR OUT_OF_CAPACITY");
         return;
      end if;

      Authorize_Signed_Control_Frame
        (H                  => RT.H,
         Signed_Frame       => Frame (1 .. Raw_Len),
         Allow_Fault_Inject => NakedHyper_Build_Config.Allow_Fault_Injection,
         Outcome            => Outcome,
         Target_Cell_Out    => Target_C,
         Reload_Req_Out     => Reload_Req,
         Status             => St);

      pragma Assert (Runtime_Well_Formed (RT));

      if Outcome = Outcome_Pending_Quiesce_Ack then
         --  Ensure guest core has exited EL1h/VMRUN before acknowledging restart!
         Wait_For_Cell_Core_Quiesced (Target_C, Quiesced);
         if not Quiesced then
            St := Status_Resource_Busy;
         end if;

      elsif Outcome = Outcome_Pending_HW_Reload then
         --  Ensure guest core is stopped BEFORE scrubbing or modifying guest RAM/VMCB!
         Wait_For_Cell_Core_Quiesced (Reload_Req.Target_Cell, Quiesced);

         if not Quiesced then
            St := Status_Resource_Busy;
         elsif RT.H.Cells (Reload_Req.Target_Cell).State /= Cell_Restarting
           or else RT.H.Cells (Reload_Req.Target_Cell).Code_Scrubbed
           or else not Cell_Execution_Quiesced (RT, Reload_Req.Target_Cell)
           or else Reload_Req.Verified_Seq <=
                     RT.H.Cells (Reload_Req.Target_Cell).Installed_Seq
           or else RT.H.Cells (Reload_Req.Target_Cell).Epoch = Unsigned_64'Last
         then
            St := Status_Invalid_State;
         else
            declare
               Use_V2       : Boolean;
               Plan         : Cell_Scrub_Plan;
               Actual_Entry : Unsigned_64;
               Loaded_Sha   : Bytes_32;
            begin
               Prepare_Verified_Hardware_Reload
                 (RT               => RT,
                  Req              => Reload_Req,
                  Use_V2_Out       => Use_V2,
                  Unknown_Hash_Out => Unknown_Hash,
                  Plan_Out         => Plan,
                  Status           => St);

               if St = Status_OK then
                  --  1. Scrub full 2 MiB Code_Frame & Data_Frame, load payload,
                  --     and compute post-load SHA-256 over guest RAM!
                  HW_Scrub_And_Load_Cell_Payload
                    (Cell            => Reload_Req.Target_Cell,
                     Plan            => Plan,
                     Use_V2_Payload  => Use_V2,
                     Entry_PA_Out    => Actual_Entry,
                     Payload_SHA_Out => Loaded_Sha);

                  --  2. Verify post-load SHA-256 & Entry_PA, then transition to Running!
                  Finalize_Verified_Hardware_Reload
                    (RT                => RT,
                     Req               => Reload_Req,
                     Actual_Entry_PA   => Actual_Entry,
                     Actual_Loaded_SHA => Loaded_Sha,
                     Status            => St);
               end if;
            end;
         end if;

      elsif Outcome = Outcome_Authorized_Fault_Test then
         Arm_Diagnostic_Fault
           (RT                 => RT,
            Cell               => Target_C,
            Allow_Fault_Inject => NakedHyper_Build_Config.Allow_Fault_Injection,
            Status             => St);

      elsif Outcome = Outcome_Authorized_Poweroff then
         Shutdown_Authorized := True;
      end if;

      Ack_Nonce := RT.H.Last_Nonce;
      HW_Spin_Unlock;

      if Unknown_Hash then
         Serial_Put_Line ("-SIGNED_ERR UNKNOWN_PAYLOAD_HASH");
      elsif St = Status_OK then
         Serial_Put ("+SIGNED_OK nonce=");
         Put_U64 (Ack_Nonce);
         Serial_Put_Line ("");
      else
         Serial_Put ("-SIGNED_ERR ");
         Serial_Put_Line (Status_Name (St));
      end if;
   end Handle_Signed_Hex;

   procedure Process_Serial_Line (Line : String)
   with
     Global => (In_Out   => (RT, HW_Lock_State, HW_Serial_State, HW_Platform_State,
                             HW_Guest_Mem_State, HW_Guest_Ctx_State),
                Proof_In => HW_MMU_State),
     Pre    => not Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Ghost_S2_Installed (1)
               and then Ghost_S2_Installed (2)
               and then Ghost_Payload_Loaded (1)
               and then Ghost_Payload_Loaded (2)
               and then Runtime_Well_Formed (RT)
               and then Line'Last <= Max_Serial_Line_Len,
     Post   => not Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Ghost_S2_Installed (1)
               and then Ghost_S2_Installed (2)
               and then Ghost_Payload_Loaded (1)
               and then Ghost_Payload_Loaded (2)
               and then Runtime_Well_Formed (RT)
   is
      Kind        : Parsed_Serial_Kind;
      Hex_First   : Positive;
      Hex_Last    : Natural;
      Fault_C     : Cell_ID;
      St          : Status_Code;
      Do_Shutdown : Boolean;
   begin
      Parse_Serial_Line
        (Line                => Line,
         Allow_Unsigned_Diag => NakedHyper_Build_Config.Allow_Unsigned_Diagnostic_Commands,
         Allow_Fault_Inject  => NakedHyper_Build_Config.Allow_Fault_Injection,
         Kind_Out            => Kind,
         Hex_First_Out       => Hex_First,
         Hex_Last_Out        => Hex_Last,
         Fault_Cell_Out      => Fault_C);

      case Kind is
         when Serial_Cmd_Empty =>
            null;

         when Serial_Cmd_Ping =>
            Serial_Put_Line ("+PONG NAKEDHYPER");

         when Serial_Cmd_Status =>
            Print_Status;

         when Serial_Cmd_Signed_Hex =>
            Handle_Signed_Hex (Line (Hex_First .. Hex_Last), Do_Shutdown);
            if Do_Shutdown then
               Serial_Put_Line ("+BYE NAKEDHYPER_SHUTDOWN");
               HW_Poweroff;
            end if;

         when Serial_Cmd_Diag_Inject_Fault =>
            HW_Spin_Lock;
            Arm_Diagnostic_Fault
              (RT                 => RT,
               Cell               => Fault_C,
               Allow_Fault_Inject => NakedHyper_Build_Config.Allow_Fault_Injection,
               Status             => St);
            HW_Spin_Unlock;
            if St = Status_OK then
               Serial_Put ("+FAULT_ARMED cell=");
               Put_U64 (Unsigned_64 (Fault_C));
               Serial_Put_Line (" target_cross_cell_read");
            else
               Serial_Put_Line ("-ERR UNSIGNED_CMD_DISABLED_IN_PROD");
            end if;

         when Serial_Cmd_Diag_Poweroff =>
            Serial_Put_Line ("+BYE NAKEDHYPER_SHUTDOWN");
            HW_Poweroff;

         when Serial_Cmd_Rejected_Prod_Policy =>
            Serial_Put_Line ("-ERR UNSIGNED_CMD_DISABLED_IN_PROD");

         when Serial_Cmd_Unknown =>
            Serial_Put_Line ("-ERR UNKNOWN_CMD");
      end case;
   end Process_Serial_Line;

   procedure Run_Hypervisor is
      Online_Cores : Positive;
      Virt_OK      : Boolean;
      Sha_V1       : Bytes_32;
      Sha_V2       : Bytes_32;
      Boot_Plan_1  : constant Cell_Scrub_Plan :=
        (Code_Frame         => 8,
         Code_Start_Page_4K => 0,
         Code_Page_Count_4K => Pages_4K_Per_Frame,
         Data_Frame         => 9,
         Data_Start_Page_4K => 0,
         Data_Page_Count_4K => Pages_4K_Per_Frame,
         Preserving_Arena   => False);
      Boot_Plan_2  : constant Cell_Scrub_Plan :=
        (Code_Frame         => 10,
         Code_Start_Page_4K => 0,
         Code_Page_Count_4K => Pages_4K_Per_Frame,
         Data_Frame         => 11,
         Data_Start_Page_4K => 0,
         Data_Page_Count_4K => Pages_4K_Per_Frame,
         Preserving_Arena   => False);
      Entry_1      : Unsigned_64;
      Entry_2      : Unsigned_64;
      Loaded_1     : Bytes_32;
      Loaded_2     : Bytes_32;
      S2_Cell1     : S2_L2_Table;
      S2_Cell2     : S2_L2_Table;
      St           : Status_Code;
      Line_Acc     : Serial_Line_Accumulator;
      Line_Out     : String (1 .. Max_Serial_Line_Len);
      Line_Len     : Serial_Line_Range;
      Line_Ready   : Boolean;
      Ch           : Character;
      Got          : Boolean;
   begin
      HW_Init_Platform (Online_Cores, Virt_OK);

      Serial_Put_Line ("================================================================");
      Serial_Put_Line (" NakedHyper -- Formally Verified Type-1 Separation Hypervisor");
      Serial_Put_Line (" Tagline : No OS. No Dom0. Just Silicon Isolation.");
      Serial_Put_Line (" Version : 0.2.0 (SPARK Core + Runtime + Arch Spec Verified)");
      Serial_Put_Line ("================================================================");

      if Current_Target_Arch = Arch_ARM64_EL2 then
         Serial_Put_Line ("[ARCH] Hardware Mode          : ARMv8-A EL2 + VTTBR_EL2 Stage-2 MMU (W^X)");
      else
         Serial_Put_Line ("[ARCH] Hardware Mode          : x86-64 AMD-V SVM (VMRUN) + Hardware NPT (W^X)");
      end if;
      Serial_Put ("[SMP ] Online Physical Cores  : ");
      Put_U64 (Unsigned_64 (Online_Cores));
      Serial_Put_Line (" (Core 0 = Hypervisor Control, Core 1 = Cell 1, Core 2 = Cell 2)");

      if not Validate_Boot_Config (Online_Cores, Virt_OK) then
         Serial_Put_Line ("[FATAL] Hardware virtualization (EL2/SVM) or >=3 SMP cores unavailable!");
         HW_Poweroff;
      end if;

      Serial_Put ("[SEC ] Pinned Provider Ed25519: ");
      Put_Hex_Bytes (Pinned_Provider_PK (1 .. 16));
      Serial_Put_Line ("...");

      HW_Get_Default_Payload_Hash (False, Sha_V1);
      HW_Get_Default_Payload_Hash (True,  Sha_V2);
      Serial_Put ("[IMG ] Guest Payload V1 SHA256: ");
      Put_Hex_Bytes (Sha_V1);
      Serial_Put_Line ("");
      Serial_Put ("[IMG ] Guest Payload V2 SHA256: ");
      Put_Hex_Bytes (Sha_V2);
      Serial_Put_Line ("");

      --  1. Full 2 MiB scrub & payload load for Cell 1 & Cell 2
      HW_Scrub_And_Load_Cell_Payload (1, Boot_Plan_1, False, Entry_1, Loaded_1);
      HW_Scrub_And_Load_Cell_Payload (2, Boot_Plan_2, False, Entry_2, Loaded_2);

      if not Constant_Time_Eq_32 (Loaded_1, Sha_V1)
        or else not Constant_Time_Eq_32 (Loaded_2, Sha_V1)
      then
         Serial_Put_Line ("[FATAL] Post-load guest image SHA-256 verification failed!");
         HW_Poweroff;
      end if;

      --  2. Initialize SPARK-verified partitions, IOMMU, NakedBus & Stage-2 tables
      Init_Runtime_State
        (RT       => RT,
         Arch     => Current_Target_Arch,
         Sha_V1   => Sha_V1,
         Sha_V2   => Sha_V2,
         Entry_1  => Entry_1,
         Entry_2  => Entry_2,
         S2_Cell1 => S2_Cell1,
         S2_Cell2 => S2_Cell2,
         Status   => St);

      if St /= Status_OK then
         Serial_Put_Line ("[FATAL] Static partition initialization failed!");
         HW_Poweroff;
      end if;

      --  3. Install verified Hardware Stage-2 / NPT tables before releasing AP cores
      HW_Install_Cell_S2_Table (1, S2_Cell1);
      HW_Install_Cell_S2_Table (2, S2_Cell2);

      Serial_Put_Line ("[MMU ] SPARK Stage-2/NPT W^X  : Installed (Hyp Frames 0..7 Unmapped, Cell 1 & 2 Disjoint)");
      Serial_Put_Line ("[BUS ] NakedBus Channel 1     : Cell 1 -> Cell 2 (16-slot zeroized SPSC ring, Epoch=1)");
      Serial_Put_Line ("[CELL] Cell 1 Online (Core 1) : Seq=1 Epoch=1 Isolation=Hardware-Enforced");
      Serial_Put_Line ("[CELL] Cell 2 Online (Core 2) : Seq=1 Epoch=1 Isolation=Hardware-Enforced");
      Serial_Put_Line ("[READY] NakedHyper Control Plane Ready");

      --  4. Release-publish boot readiness to AP cores 1..N
      HW_Publish_Boot_Ready;

      loop
         pragma Loop_Invariant (not Ghost_Lock_Held);
         pragma Loop_Invariant (Ghost_Boot_Published);
         pragma Loop_Invariant (Ghost_S2_Installed (1) and then Ghost_S2_Installed (2));
         pragma Loop_Invariant (Ghost_Payload_Loaded (1) and then Ghost_Payload_Loaded (2));
         pragma Loop_Invariant (Runtime_Well_Formed (RT));

         Serial_Try_Get_Char (Ch, Got);
         if Got then
            Feed_Serial_Char (Line_Acc, Ch, Line_Out, Line_Len, Line_Ready);
            if Line_Ready then
               Process_Serial_Line (Line_Out (1 .. Line_Len));
            end if;
         else
            HW_Pause;
         end if;
      end loop;
   end Run_Hypervisor;

end NakedHyper_Runtime;
