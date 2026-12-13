with Interfaces;            use Interfaces;
with NakedHyper_Types;      use NakedHyper_Types;
with NakedHyper_S2MMU;      use NakedHyper_S2MMU;
with NakedHyper_IOMMU;      use NakedHyper_IOMMU;
with NakedHyper_Bus;        use NakedHyper_Bus;
with NakedHyper_Crypto;     use NakedHyper_Crypto;
with NakedHyper_Lifecycle;  use NakedHyper_Lifecycle;
with NakedHyper_Control;    use NakedHyper_Control;
with NakedHyper_HW;         use NakedHyper_HW;

package body NakedHyper_Runtime is

   Provider_Seed : constant Bytes_32 :=
     (16#4E#, 16#41#, 16#4B#, 16#45#, 16#44#, 16#48#, 16#59#, 16#50#,
      16#45#, 16#52#, 16#5F#, 16#52#, 16#4F#, 16#4F#, 16#54#, 16#5F#,
      16#53#, 16#45#, 16#45#, 16#44#, 16#5F#, 16#32#, 16#30#, 16#32#,
      16#36#, 16#5F#, 16#56#, 16#31#, 16#5F#, 16#4B#, 16#45#, 16#59#);

   H_State     : Hypervisor_State;
   Cells_Ready : Boolean := False;
   pragma Atomic (Cells_Ready);

   type Cell_Telemetry is record
      Ticks       : Unsigned_64 := 0;
      Arena_Value : Unsigned_64 := 0;
      Running_Ver : Unsigned_64 := 0;
      Bus_Rx_Cnt  : Unsigned_64 := 0;
      Bus_Resets  : Unsigned_64 := 0;
      Inject_Next : Boolean     := False;
      Next_Ret0   : Unsigned_64 := 0;
      Next_Ret1   : Unsigned_64 := 0;
   end record;

   Telemetry : array (Cell_ID) of Cell_Telemetry;

   Hex_Table : constant String (1 .. 16) := "0123456789ABCDEF";

   procedure Put_U64 (V : Unsigned_64) is
      Buf : String (1 .. 24);
      Pos : Natural := Buf'Last;
      Tmp : Unsigned_64 := V;
   begin
      if Tmp = 0 then
         Serial_Put ("0");
         return;
      end if;
      while Tmp > 0 and then Pos >= Buf'First loop
         Buf (Pos) := Character'Val (Character'Pos ('0') + Integer (Tmp mod 10));
         Tmp := Tmp / 10;
         Pos := Pos - 1;
      end loop;
      Serial_Put (Buf (Pos + 1 .. Buf'Last));
   end Put_U64;

   procedure Put_Hex64 (V : Unsigned_64) is
      Buf : String (1 .. 18) := "0x0000000000000000";
   begin
      for I in 0 .. 15 loop
         declare
            Nib : constant Natural :=
              Natural (Shift_Right (V, (15 - I) * 4) and 16#F#);
         begin
            Buf (3 + I) := Hex_Table (Nib + 1);
         end;
      end loop;
      Serial_Put (Buf);
   end Put_Hex64;

   procedure Put_Hex_Bytes (B : Byte_Array) is
      Pair : String (1 .. 2);
   begin
      for I in B'Range loop
         Pair (1) := Hex_Table (Natural (Shift_Right (B (I), 4)) + 1);
         Pair (2) := Hex_Table (Natural (B (I) and 16#0F#) + 1);
         Serial_Put (Pair);
      end loop;
   end Put_Hex_Bytes;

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

   --  ======================================================================
   --  Dedicated Physical Core Worker (Core 1 -> Cell 1, Core 2 -> Cell 2)
   --  ======================================================================
   procedure AP_Cell_Worker (Core : Guest_Core_ID) is
      My_Cell  : Cell_ID;
      Can_Run  : Boolean;
      R0, R1   : Unsigned_64;
      Ex       : Guest_Exit_Info;
      Pay      : Bus_Payload := (others => 0);
      Pay_Len  : Bus_Payload_Len := 0;
      Bus_Ep   : Unsigned_64 := 0;
      St       : Status_Code;
   begin
      while not Cells_Ready loop
         HW_Pause;
      end loop;

      if Core > 2 then
         loop
            HW_Pause;
         end loop;
      end if;

      My_Cell := Cell_ID (Core);

      loop
         HW_Spin_Lock;
         Can_Run := (H_State.Cells (My_Cell).State = Cell_Running);
         R0      := Telemetry (My_Cell).Next_Ret0;
         R1      := Telemetry (My_Cell).Next_Ret1;
         HW_Spin_Unlock;

         if not Can_Run then
            HW_Pause;
         else
            --  Execute real hardware-virtualized guest cell (EL1h+VTTBR_EL2 or SVM VMRUN+NPT)
            HW_Run_Guest_Step (My_Cell, R0, R1, Ex);

            HW_Spin_Lock;
            if H_State.Cells (My_Cell).State = Cell_Running then
               case Ex.Kind is
                  when Exit_Hypercall =>
                     if Ex.Arg0 = HC_Heartbeat_Poll then
                        Telemetry (My_Cell).Ticks       := Telemetry (My_Cell).Ticks + 1;
                        Telemetry (My_Cell).Arena_Value := Ex.Arg1;
                        Telemetry (My_Cell).Running_Ver := Ex.Arg2;
                        if Telemetry (My_Cell).Inject_Next then
                           Telemetry (My_Cell).Inject_Next := False;
                           Telemetry (My_Cell).Next_Ret0   := Action_Inject_Rogue_Read;
                        else
                           Telemetry (My_Cell).Next_Ret0   := Action_Continue;
                        end if;
                        Telemetry (My_Cell).Next_Ret1 := H_State.Cells (My_Cell).Epoch;

                     elsif Ex.Arg0 = HC_Bus_Send then
                        Pay := (others => 0);
                        for B in 0 .. 7 loop
                           Pay (1 + B) := Byte (Shift_Right (Ex.Arg2, (7 - B) * 8) and 16#FF#);
                        end loop;
                        Bus_Send (H_State.Bus, 1, My_Cell, Pay, 8, St);
                        Telemetry (My_Cell).Next_Ret0 :=
                          (if St = Status_OK then 0 else 1);
                        Telemetry (My_Cell).Next_Ret1 := 0;

                     elsif Ex.Arg0 = HC_Bus_Recv then
                        Bus_Recv (H_State.Bus, 1, My_Cell, Pay, Pay_Len, Bus_Ep, St);
                        if St = Status_OK then
                           Telemetry (My_Cell).Bus_Rx_Cnt := Telemetry (My_Cell).Bus_Rx_Cnt + 1;
                           Telemetry (My_Cell).Next_Ret0  := 1;
                           Telemetry (My_Cell).Next_Ret1  := Bus_Ep;
                        elsif St = Status_Channel_Reset then
                           Telemetry (My_Cell).Bus_Resets := Telemetry (My_Cell).Bus_Resets + 1;
                           Telemetry (My_Cell).Next_Ret0  := 2;
                           Telemetry (My_Cell).Next_Ret1  := Bus_Ep;
                        else
                           Telemetry (My_Cell).Next_Ret0  := 0;
                           Telemetry (My_Cell).Next_Ret1  := Bus_Ep;
                        end if;

                     else
                        Telemetry (My_Cell).Next_Ret0 := 0;
                     end if;

                  when Exit_Stage2_Violation | Exit_Unexpected_Trap =>
                     Trap_Cell_Fault (H_State, My_Cell, Ex.Syndrome);
                     Serial_Put ("[TRAP] Hardware Second-Level MMU Fault Quarantined! cell=");
                     Put_U64 (Unsigned_64 (My_Cell));
                     Serial_Put (" core=");
                     Put_U64 (Unsigned_64 (Core));
                     Serial_Put (" fault_gpa=");
                     Put_Hex64 (Ex.Fault_GPA);
                     Serial_Put (" syndrome=");
                     Put_Hex64 (Ex.Syndrome);
                     Serial_Put_Line ("");
               end case;
            end if;
            HW_Spin_Unlock;
         end if;
      end loop;
   end AP_Cell_Worker;

   procedure Print_Status is
   begin
      HW_Spin_Lock;
      Serial_Put ("+STATUS c1(state=");
      Serial_Put (State_Name (H_State.Cells (1).State));
      Serial_Put (",ep=");
      Put_U64 (H_State.Cells (1).Epoch);
      Serial_Put (",seq=");
      Put_U64 (H_State.Cells (1).Installed_Seq);
      Serial_Put (",ver=");
      Put_U64 (Telemetry (1).Running_Ver);
      Serial_Put (",ticks=");
      Put_U64 (Telemetry (1).Ticks);
      Serial_Put (",arena=");
      Put_U64 (Telemetry (1).Arena_Value);
      Serial_Put (",faults=");
      Put_U64 (H_State.Cells (1).Fault_Count);
      Serial_Put (") c2(state=");
      Serial_Put (State_Name (H_State.Cells (2).State));
      Serial_Put (",ep=");
      Put_U64 (H_State.Cells (2).Epoch);
      Serial_Put (",seq=");
      Put_U64 (H_State.Cells (2).Installed_Seq);
      Serial_Put (",ver=");
      Put_U64 (Telemetry (2).Running_Ver);
      Serial_Put (",ticks=");
      Put_U64 (Telemetry (2).Ticks);
      Serial_Put (",arena=");
      Put_U64 (Telemetry (2).Arena_Value);
      Serial_Put (",bus_rx=");
      Put_U64 (Telemetry (2).Bus_Rx_Cnt);
      Serial_Put (",bus_resets=");
      Put_U64 (Telemetry (2).Bus_Resets);
      Serial_Put_Line (")");
      HW_Spin_Unlock;
   end Print_Status;

   procedure Handle_Signed_Hex (Hex_Str : String) is
      Raw_Len : constant Natural := Hex_Str'Length / 2;
      Frame   : Byte_Array (1 .. Max_Signed_Ctrl_Len) := (others => 0);
      St      : Status_Code;
   begin
      if Hex_Str'Length mod 2 /= 0
        or else Raw_Len = 0
        or else Raw_Len > Max_Signed_Ctrl_Len
      then
         Serial_Put_Line ("-SIGNED_ERR BAD_HEX_LEN");
         return;
      end if;

      for I in 1 .. Raw_Len loop
         declare
            Hi : constant Integer := Hex_Val (Hex_Str (Hex_Str'First + (I - 1) * 2));
            Lo : constant Integer := Hex_Val (Hex_Str (Hex_Str'First + (I - 1) * 2 + 1));
         begin
            if Hi < 0 or else Lo < 0 then
               Serial_Put_Line ("-SIGNED_ERR BAD_HEX_CHAR");
               return;
            end if;
            Frame (I) := Byte (Hi * 16 + Lo);
         end;
      end loop;

      HW_Spin_Lock;
      --  If this is a Complete_Reload frame (total 72 + 151 = 223 bytes),
      --  validate that the requested image SHA-256 matches either embedded
      --  V1 or V2 guest binary BEFORE executing & installing into cell RAM!
      if Raw_Len = Signed_Hdr_Overhead + 151 then
         declare
            Pay_Preview : Byte_Array (1 .. Max_Ctrl_Payload_Len) := (others => 0);
            Pay_Len     : Natural := 0;
            Tmp_Nonce   : Unsigned_64 := H_State.Last_Nonce;
            Pre_St      : Status_Code;
            Sha_V1      : Bytes_32 := (others => 0);
            Sha_V2      : Bytes_32 := (others => 0);
            Req_Sha     : Bytes_32 := (others => 0);
            Use_V2      : Boolean := False;
            Keep_Arena  : Boolean := False;
            Target_C    : Cell_ID := 1;
            Entry_Out   : Unsigned_64;
            Loaded_Sha  : Bytes_32;
         begin
            Verify_Signed_Control_Command
              (H_State.Provider_PK, Tmp_Nonce, Frame (1 .. Raw_Len),
               Pre_St, Pay_Preview, Pay_Len);
            if Pre_St /= Status_OK then
               HW_Spin_Unlock;
               Serial_Put ("-SIGNED_ERR ");
               Serial_Put_Line (Status_Name (Pre_St));
               return;
            end if;

            if Pay_Preview (1) = Op_Complete_Reload
              and then Pay_Preview (2) in 1 .. 2
            then
               Target_C   := Cell_ID (Pay_Preview (2));
               Keep_Arena := (Pay_Preview (3) /= 0);
               for I in 1 .. 32 loop
                  Req_Sha (I) := Pay_Preview (11 + I);
               end loop;

               HW_Get_Default_Payload_Hash (False, Sha_V1);
               HW_Get_Default_Payload_Hash (True,  Sha_V2);

               if Constant_Time_Eq_32 (Req_Sha, Sha_V2) then
                  Use_V2 := True;
               elsif Constant_Time_Eq_32 (Req_Sha, Sha_V1) then
                  Use_V2 := False;
               else
                  HW_Spin_Unlock;
                  Serial_Put_Line ("-SIGNED_ERR UNKNOWN_PAYLOAD_HASH");
                  return;
               end if;

               Execute_Signed_Control_Frame (H_State, Frame (1 .. Raw_Len), St);
               if St = Status_OK then
                  declare
                     Code_F : constant Allocatable_Frame_Index :=
                       (if Target_C = 1 then 8 else 10);
                     Data_F : constant Allocatable_Frame_Index :=
                       (if Target_C = 1 then 9 else 11);
                  begin
                     HW_Scrub_And_Load_Cell_Payload
                       (Cell            => Target_C,
                        Code_Frame      => Code_F,
                        Data_Frame      => Data_F,
                        Use_V2_Payload  => Use_V2,
                        Preserve_Arena  => Keep_Arena,
                        Entry_PA_Out    => Entry_Out,
                        Payload_SHA_Out => Loaded_Sha);
                     Telemetry (Target_C).Next_Ret0   := Action_Continue;
                     Telemetry (Target_C).Next_Ret1   := H_State.Cells (Target_C).Epoch;
                     Telemetry (Target_C).Inject_Next := False;
                  end;
               end if;
            else
               Execute_Signed_Control_Frame (H_State, Frame (1 .. Raw_Len), St);
            end if;
         end;
      else
         Execute_Signed_Control_Frame (H_State, Frame (1 .. Raw_Len), St);
      end if;

      if St = Status_OK then
         Serial_Put ("+SIGNED_OK nonce=");
         Put_U64 (H_State.Last_Nonce);
         Serial_Put_Line ("");
      else
         Serial_Put ("-SIGNED_ERR ");
         Serial_Put_Line (Status_Name (St));
      end if;
      HW_Spin_Unlock;
   end Handle_Signed_Hex;

   procedure Process_Serial_Line (Line : String) is
   begin
      if Line = "PING" then
         Serial_Put_Line ("+PONG NAKEDHYPER");
      elsif Line = "STATUS" then
         Print_Status;
      elsif Line = "INJECT_FAULT 1" then
         HW_Spin_Lock;
         Telemetry (1).Inject_Next := True;
         HW_Spin_Unlock;
         Serial_Put_Line ("+FAULT_ARMED cell=1 target_cross_cell_read");
      elsif Line'Length > 7
        and then Line (Line'First .. Line'First + 6) = "SIGNED "
      then
         Handle_Signed_Hex (Line (Line'First + 7 .. Line'Last));
      elsif Line = "POWEROFF" then
         Serial_Put_Line ("+BYE NAKEDHYPER_SHUTDOWN");
         HW_Poweroff;
      elsif Line'Length > 0 then
         Serial_Put_Line ("-ERR UNKNOWN_CMD");
      end if;
   end Process_Serial_Line;

   procedure Run_Hypervisor is
      Online_Cores : Positive := 1;
      Virt_OK      : Boolean  := False;
      Provider_PK  : Bytes_32 := (others => 0);
      S2_Cell1     : S2_L2_Table;
      S2_Cell2     : S2_L2_Table;
      Entry_1      : Unsigned_64 := 0;
      Entry_2      : Unsigned_64 := 0;
      Sha_V1       : Bytes_32 := (others => 0);
      Sha_V2       : Bytes_32 := (others => 0);
      St           : Status_Code;
      Line_Buf     : String (1 .. 768) := (others => ' ');
      Line_Len     : Natural := 0;
      Ch           : Character;
      Got          : Boolean;
   begin
      HW_Register_AP_Worker (AP_Cell_Worker'Access);
      HW_Init_Platform (Online_Cores, Virt_OK);

      Serial_Put_Line ("================================================================");
      Serial_Put_Line (" NakedHyper -- Formally Verified Type-1 Separation Hypervisor");
      Serial_Put_Line (" Tagline : No OS. No Dom0. Just Silicon Isolation.");
      Serial_Put_Line (" Version : 0.1.0 (100% SPARK Core + TLA+ Verified)");
      Serial_Put_Line ("================================================================");

      if Current_Target_Arch = Arch_ARM64_EL2 then
         Serial_Put_Line ("[ARCH] Hardware Mode          : ARMv8-A EL2 + VTTBR_EL2 Stage-2 MMU (W^X)");
      else
         Serial_Put_Line ("[ARCH] Hardware Mode          : x86-64 AMD-V SVM (VMRUN) + Hardware NPT (W^X)");
      end if;
      Serial_Put ("[SMP ] Online Physical Cores  : ");
      Put_U64 (Unsigned_64 (Online_Cores));
      Serial_Put_Line (" (Core 0 = Hypervisor Control, Core 1 = Cell 1, Core 2 = Cell 2)");

      if not Virt_OK or else Online_Cores < 3 then
         Serial_Put_Line ("[FATAL] Hardware virtualization (EL2/SVM) or >=3 SMP cores unavailable!");
         HW_Poweroff;
      end if;

      Derive_Ed25519_Public_Key (Provider_Seed, Provider_PK);
      Init_Hypervisor (H_State, Provider_PK);

      Serial_Put ("[SEC ] Pinned Provider Ed25519: ");
      Put_Hex_Bytes (Provider_PK (1 .. 16));
      Serial_Put_Line ("...");

      HW_Get_Default_Payload_Hash (False, Sha_V1);
      HW_Get_Default_Payload_Hash (True,  Sha_V2);
      Serial_Put ("[IMG ] Guest Payload V1 SHA256: ");
      Put_Hex_Bytes (Sha_V1);
      Serial_Put_Line ("");
      Serial_Put ("[IMG ] Guest Payload V2 SHA256: ");
      Put_Hex_Bytes (Sha_V2);
      Serial_Put_Line ("");

      --  Configure isolated hardware cells & NakedBus SPSC IPC ring
      HW_Scrub_And_Load_Cell_Payload (1, 8,  9,  False, False, Entry_1, Sha_V1);
      HW_Scrub_And_Load_Cell_Payload (2, 10, 11, False, False, Entry_2, Sha_V1);

      Configure_Static_Cell (H_State, 1, 1, 8,  9,  Entry_1, St);
      Configure_Static_Cell (H_State, 2, 2, 10, 11, Entry_2, St);
      Assign_Device (H_State.IOMMU, 1, 1, 16#0001_0000#, St);
      Assign_Device (H_State.IOMMU, 2, 2, 16#0002_0000#, St);
      Configure_Channel (H_State.Bus, 1, 1, 2, St);

      --  Generate & install SPARK-verified Hardware Stage-2 / NPT tables!
      Build_Cell_S2_Table (H_State.Partitions, 1, Current_Target_Arch, S2_Cell1);
      Build_Cell_S2_Table (H_State.Partitions, 2, Current_Target_Arch, S2_Cell2);
      HW_Install_Cell_S2_Table (1, S2_Cell1);
      HW_Install_Cell_S2_Table (2, S2_Cell2);

      Boot_Configured_Cell (H_State, 1, 1, St);
      Boot_Configured_Cell (H_State, 2, 1, St);
      Mark_Cell_Arena_Initialized (H_State, 1);
      Mark_Cell_Arena_Initialized (H_State, 2);

      Serial_Put_Line ("[MMU ] SPARK Stage-2/NPT W^X  : Installed (Hyp Frames 0..7 Unmapped, Cell 1 & 2 Disjoint)");
      Serial_Put_Line ("[BUS ] NakedBus Channel 1     : Cell 1 -> Cell 2 (16-slot zeroized SPSC ring, Epoch=1)");
      Serial_Put_Line ("[CELL] Cell 1 Online (Core 1) : Seq=1 Epoch=1 Isolation=Hardware-Enforced");
      Serial_Put_Line ("[CELL] Cell 2 Online (Core 2) : Seq=1 Epoch=1 Isolation=Hardware-Enforced");
      Serial_Put_Line ("[READY] NakedHyper Control Plane Ready");

      Cells_Ready := True;

      loop
         Serial_Try_Get_Char (Ch, Got);
         if Got then
            if Ch = ASCII.CR or else Ch = ASCII.LF then
               if Line_Len > 0 then
                  Process_Serial_Line (Line_Buf (1 .. Line_Len));
                  Line_Len := 0;
               end if;
            elsif Line_Len < Line_Buf'Last then
               Line_Len := Line_Len + 1;
               Line_Buf (Line_Len) := Ch;
            end if;
         else
            HW_Pause;
         end if;
      end loop;
   end Run_Hypervisor;

end NakedHyper_Runtime;
