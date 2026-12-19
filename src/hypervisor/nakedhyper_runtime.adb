pragma SPARK_Mode (On);

with Interfaces;              use Interfaces;
with NakedHyper_Build_Config;
with NakedHyper_Partitions;   use NakedHyper_Partitions;
with NakedHyper_S2MMU;        use NakedHyper_S2MMU;
with NakedHyper_Crypto;       use NakedHyper_Crypto;
with NakedHyper_Lifecycle;    use NakedHyper_Lifecycle;
with NakedHyper_Control;      use NakedHyper_Control;
with NakedHyper_Arch_Spec;    use NakedHyper_Arch_Spec;
with NakedHyper_Sched;        use NakedHyper_Sched;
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

   procedure Put_Ticks (V : Monotonic_Ticks)
     with Global => (In_Out => HW_Serial_State)
   is
   begin
      Put_U64 (Unsigned_64 (V));
   end Put_Ticks;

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

   function Bounded_Delta (T_Start, T_End : Monotonic_Ticks) return Monotonic_Ticks
     with Global => null,
          Post   => Bounded_Delta'Result <= Max_Period_Ticks
   is
      Diff : Monotonic_Ticks;
   begin
      if T_End <= T_Start then
         return 0;
      end if;
      Diff := T_End - T_Start;
      return (if Diff <= Max_Period_Ticks then Diff else Max_Period_Ticks);
   end Bounded_Delta;

   --  ======================================================================
   --  Dedicated & Fractional Physical Core Worker (Cores 1 .. N)
   --  ======================================================================
   procedure AP_Cell_Worker (Core : Guest_Core_ID) is
      Boot_OK       : Boolean;
      Can_Run       : Boolean;
      Cell_Ready    : Boolean;
      My_Cell       : Cell_ID;
      Lease_Ep      : Unsigned_64;
      Quantum       : Budget_Ticks;
      Do_Inject     : Boolean;
      R0, R1        : Unsigned_64;
      Ex            : Guest_Exit_Info;
      Stale_Dropped : Boolean;
      Fault_Trapped : Boolean;
      T_Acquire_0   : Monotonic_Ticks;
      T_Acquire_1   : Monotonic_Ticks;
      T_Commit_0    : Monotonic_Ticks;
      T_Commit_1    : Monotonic_Ticks;
      Idle_T0       : Monotonic_Ticks;
      Idle_T1       : Monotonic_Ticks;
      Guest_Elapsed : Monotonic_Ticks;
      Ctx_Overhead  : Monotonic_Ticks;
      Sched_Cost    : Monotonic_Ticks;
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

         T_Acquire_0 := HW_Read_Timer_Ticks;
         HW_Spin_Lock;
         Acquire_Scheduled_Step_Lease
           (RT              => RT,
            Core            => Core,
            Now_Tick        => T_Acquire_0,
            Can_Run_Out     => Can_Run,
            Cell_Out        => My_Cell,
            Lease_Epoch_Out => Lease_Ep,
            Quantum_Out     => Quantum,
            Inject_Ret_Out  => Do_Inject,
            Ret0_Out        => R0,
            Ret1_Out        => R1);
         Cell_Ready := (if Can_Run then HW_Is_Cell_Ready (My_Cell) else False);
         if Can_Run and then not Cell_Ready then
            Abort_Active_Lease (RT, Core, My_Cell);
            Can_Run := False;
         end if;
         HW_Spin_Unlock;
         T_Acquire_1 := HW_Read_Timer_Ticks;

         if not Can_Run then
            Idle_T0 := T_Acquire_1;
            HW_Pause;
            Idle_T1 := HW_Read_Timer_Ticks;
            if Idle_T1 > Idle_T0 then
               HW_Spin_Lock;
               Record_Core_Idle_Ticks (RT, Core, Bounded_Delta (Idle_T0, Idle_T1));
               HW_Spin_Unlock;
            end if;
         else
            pragma Assert (Ghost_S2_Installed (My_Cell));
            pragma Assert (Ghost_Payload_Loaded (My_Cell));

            HW_Run_Guest_Quantum
              (Core              => Core,
               Cell              => My_Cell,
               Inject_Ret        => Do_Inject,
               Ret_Val0          => R0,
               Ret_Val1          => R1,
               Quantum_Ticks     => Quantum,
               Guest_Elapsed_Out => Guest_Elapsed,
               Ctx_Overhead_Out  => Ctx_Overhead,
               Exit_Info         => Ex);

            T_Commit_0 := HW_Read_Timer_Ticks;
            HW_Spin_Lock;
            T_Commit_1 := HW_Read_Timer_Ticks;
            Sched_Cost :=
              Bounded_Delta (T_Acquire_0, T_Acquire_1) +
              Bounded_Delta (T_Commit_0, T_Commit_1);

            if RT.Leases (My_Cell).Active
              and then RT.Leases (My_Cell).Owner_Core = Core
              and then RT.H.Cells (My_Cell).Fault_Count < Unsigned_64'Last
            then
               Commit_Scheduled_Step_Exit
                 (RT                   => RT,
                  Core                 => Core,
                  Cell                 => My_Cell,
                  Lease_Epoch          => Lease_Ep,
                  Elapsed_Guest_Ticks  => Guest_Elapsed,
                  Ctx_Overhead_Ticks   => Ctx_Overhead,
                  Sched_Overhead_Ticks => Sched_Cost,
                  Ex                   => Ex,
                  Allow_Fault_Inject   => NakedHyper_Build_Config.Allow_Fault_Injection,
                  Stale_Dropped_Out    => Stale_Dropped,
                  Fault_Trapped_Out    => Fault_Trapped);
            else
               Abort_Active_Lease (RT, Core, My_Cell);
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
                Input  => (RT, HW_Guest_Mem_State)),
     Pre    => not Ghost_Lock_Held and then Runtime_Well_Formed (RT),
     Post   => not Ghost_Lock_Held and then Runtime_Well_Formed (RT)
   is
      C1_Rec   : Cell_Record;
      C2_Rec   : Cell_Record;
      T1_Rec   : Cell_Telemetry;
      T2_Rec   : Cell_Telemetry;
      C1_Arena : Unsigned_64;
      C2_Arena : Unsigned_64;
   begin
      HW_Spin_Lock;
      C1_Rec := RT.H.Cells (1);
      C2_Rec := RT.H.Cells (2);
      T1_Rec := RT.Telemetry (1);
      T2_Rec := RT.Telemetry (2);
      HW_Spin_Unlock;

      if C1_Rec.State /= Cell_Unconfigured then
         C1_Arena := HW_Read_Cell_Arena_Counter (Cell_Data_Frame (1));
      else
         C1_Arena := T1_Rec.Arena_Value;
      end if;
      if T1_Rec.Arena_Value > C1_Arena then
         C1_Arena := T1_Rec.Arena_Value;
      end if;

      if C2_Rec.State /= Cell_Unconfigured then
         C2_Arena := HW_Read_Cell_Arena_Counter (Cell_Data_Frame (2));
      else
         C2_Arena := T2_Rec.Arena_Value;
      end if;
      if T2_Rec.Arena_Value > C2_Arena then
         C2_Arena := T2_Rec.Arena_Value;
      end if;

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
      Put_U64 (C1_Arena);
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
      Put_U64 (C2_Arena);
      Serial_Put (",bus_rx=");
      Put_U64 (T2_Rec.Bus_Rx_Cnt);
      Serial_Put (",bus_resets=");
      Put_U64 (T2_Rec.Bus_Resets);
      Serial_Put_Line (")");
   end Print_Status;

   procedure Print_Sched_Status (Core : Guest_Core_ID)
   with
     Global => (In_Out => (HW_Lock_State, HW_Serial_State),
                Input  => (RT, HW_Platform_State)),
     Pre    => not Ghost_Lock_Held and then Runtime_Well_Formed (RT),
     Post   => not Ghost_Lock_Held and then Runtime_Well_Formed (RT)
   is
      P_Mode         : Core_Exec_Mode;
      Conf           : Boolean;
      WC             : Boolean;
      Per_Us         : Sched_Period_Us;
      Hz             : Valid_HW_Timer_Hz;
      Per_Ticks      : Positive_Budget_Ticks;
      Res_Share      : Reserve_CPU_Share;
      Res_Ticks      : Budget_Ticks;
      Alloc_Share    : CPU_Share_Units;
      Admitted       : Admitted_Cell_Count;
      Periods        : Monotonic_Ticks;
      Ctx_Ticks      : Monotonic_Ticks;
      Sched_Ticks    : Monotonic_Ticks;
      Idle_Ticks     : Monotonic_Ticks;
      Now_Hw         : Monotonic_Ticks;
      Default_Hz     : Valid_HW_Timer_Hz;
   begin
      Now_Hw     := HW_Read_Timer_Ticks;
      Default_Hz := HW_Get_Timer_Hz;
      HW_Spin_Lock;
      P_Mode      := RT.H.Partitions.Core_Modes (Core);
      Conf        := RT.Schedulers (Core).Configured;
      WC          := RT.Schedulers (Core).Work_Conserving;
      Per_Us      := RT.Schedulers (Core).Period_Us;
      Hz          :=
        (if Conf then RT.Schedulers (Core).Timer_Hz else Default_Hz);
      Per_Ticks   := RT.Schedulers (Core).Period_Ticks;
      Res_Share   := RT.Schedulers (Core).Reserve_Share;
      Res_Ticks   := RT.Schedulers (Core).Reserve_Ticks;
      Alloc_Share :=
        (if P_Mode = Core_Dedicated then 100
         else RT.Schedulers (Core).Allocated_Share);
      Admitted    :=
        (if P_Mode = Core_Dedicated then 1
         else RT.Schedulers (Core).Admitted_Count);
      Periods     := RT.Schedulers (Core).Period_Count;
      Ctx_Ticks   := RT.Schedulers (Core).Total_Ctx_Switch_Ticks;
      Sched_Ticks := RT.Schedulers (Core).Total_Sched_Ticks;
      Idle_Ticks  := RT.Schedulers (Core).Total_Idle_Ticks;
      HW_Spin_Unlock;

      Serial_Put ("+SCHED core=");
      Put_U64 (Unsigned_64 (Core));
      Serial_Put (" mode=");
      Serial_Put (Core_Mode_Name (P_Mode));
      Serial_Put (" wc=");
      Put_U64 ((if WC then 1 else 0));
      Serial_Put (" period_us=");
      Put_Ticks (Per_Us);
      Serial_Put (" timer_hz=");
      Put_Ticks (Hz);
      Serial_Put (" period_ticks=");
      Put_Ticks (Per_Ticks);
      Serial_Put (" reserve_share=");
      Put_U64 (Unsigned_64 (Res_Share));
      Serial_Put (" reserve_ticks=");
      Put_Ticks (Res_Ticks);
      Serial_Put (" alloc_share=");
      Put_U64 (Unsigned_64 (Alloc_Share));
      Serial_Put (" admitted=");
      Put_U64 (Unsigned_64 (Admitted));
      Serial_Put (" periods=");
      Put_Ticks (Periods);
      Serial_Put (" ctx_ticks=");
      Put_Ticks (Ctx_Ticks);
      Serial_Put (" sched_ticks=");
      Put_Ticks (Sched_Ticks);
      Serial_Put (" idle_ticks=");
      Put_Ticks (Idle_Ticks);
      Serial_Put (" now_ticks=");
      Put_Ticks (Now_Hw);
      Serial_Put_Line ("");
   end Print_Sched_Status;

   procedure Print_Cell_Status (Cell : Cell_ID)
   with
     Global => (In_Out => (HW_Lock_State, HW_Serial_State),
                Input  => (RT, HW_Guest_Mem_State)),
     Pre    => not Ghost_Lock_Held and then Runtime_Well_Formed (RT),
     Post   => not Ghost_Lock_Held and then Runtime_Well_Formed (RT)
   is
      C_Rec      : Cell_Record;
      T_Rec      : Cell_Telemetry;
      S_Ent      : Sched_Cell_Entry;
      Core_Opt   : Opt_Core_ID;
      Live_Arena : Unsigned_64 := 0;
      SIMD_Val   : Unsigned_64 := 0;
   begin
      HW_Spin_Lock;
      C_Rec    := RT.H.Cells (Cell);
      T_Rec    := RT.Telemetry (Cell);
      Core_Opt := RT.H.Partitions.Cell_Cores (Cell);
      if Core_Opt in Guest_Core_ID then
         S_Ent := RT.Schedulers (Core_Opt).Entries (Cell);
      end if;
      HW_Spin_Unlock;

      if C_Rec.State /= Cell_Unconfigured then
         Live_Arena := HW_Read_Cell_Arena_Counter (Cell_Data_Frame (Cell));
         SIMD_Val   := HW_Read_Cell_SIMD_Status (Cell_Data_Frame (Cell));
      end if;
      if T_Rec.Arena_Value > Live_Arena then
         Live_Arena := T_Rec.Arena_Value;
      end if;

      Serial_Put ("+CELL id=");
      Put_U64 (Unsigned_64 (Cell));
      Serial_Put (" core=");
      Put_U64 ((if Core_Opt in Guest_Core_ID then Unsigned_64 (Core_Opt) else 0));
      Serial_Put (" state=");
      Serial_Put (State_Name (C_Rec.State));
      Serial_Put (" sched=");
      Serial_Put (Sched_State_Name (S_Ent.State));
      Serial_Put (" share=");
      Put_U64 (Unsigned_64 (C_Rec.CPU_Share));
      Serial_Put (" quota=");
      Put_Ticks (S_Ent.Quota_Ticks);
      Serial_Put (" rem=");
      Put_Ticks (S_Ent.Remaining_Ticks);
      Serial_Put (" guest_ticks=");
      Put_Ticks (S_Ent.Total_Guest_Ticks);
      Serial_Put (" slack_ticks=");
      Put_Ticks (S_Ent.Total_Slack_Ticks);
      Serial_Put (" max_overrun=");
      Put_Ticks (S_Ent.Max_Overrun_Ticks);
      Serial_Put (" dispatches=");
      Put_Ticks (S_Ent.Dispatch_Count);
      Serial_Put (" preempts=");
      Put_Ticks (S_Ent.Preempt_Count);
      Serial_Put (" throttles=");
      Put_Ticks (S_Ent.Throttle_Count);
      Serial_Put (" ep=");
      Put_U64 (C_Rec.Epoch);
      Serial_Put (" seq=");
      Put_U64 (C_Rec.Installed_Seq);
      Serial_Put (" ver=");
      Put_U64 (T_Rec.Running_Ver);
      Serial_Put (" hcalls=");
      Put_U64 (T_Rec.Ticks);
      Serial_Put (" arena=");
      Put_U64 (Live_Arena);
      Serial_Put (" simd=");
      Put_Hex64 (SIMD_Val);
      Serial_Put (" faults=");
      Put_U64 (C_Rec.Fault_Count);
      Serial_Put_Line ("");
   end Print_Cell_Status;

   --  Bounded multi-core quiescence barrier with hardware preemption IPI:
   --  Sends an immediate GIC SGI / LAPIC preemption IPI to force exit even if
   --  the target cell is executing a non-cooperative interrupt-masked spin loop!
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
      Rem_Polls  : Natural := Max_Quiesce_Polls;
      Owner_Core : Guest_Core_ID;
   begin
      if RT.Leases (Target_Cell).Active then
         Owner_Core := RT.Leases (Target_Cell).Owner_Core;
         HW_Send_Preempt_IPI (Owner_Core);
      end if;

      while RT.Leases (Target_Cell).Active and then Rem_Polls > 0 loop
         pragma Loop_Invariant (Ghost_Lock_Held);
         pragma Loop_Invariant (Ghost_Boot_Published);
         pragma Loop_Invariant (Runtime_Well_Formed (RT));
         pragma Loop_Variant (Decreases => Rem_Polls);
         if Rem_Polls mod 1_024 = 0 then
            Owner_Core := RT.Leases (Target_Cell).Owner_Core;
            HW_Send_Preempt_IPI (Owner_Core);
         end if;
         HW_Spin_Unlock;
         HW_Pause;
         HW_Spin_Lock;
         Rem_Polls := Rem_Polls - 1;
      end loop;
      Quiesced_Out := not RT.Leases (Target_Cell).Active;
   end Wait_For_Cell_Core_Quiesced;

   procedure Wait_For_Physical_Core_Quiesced
     (Core         : Guest_Core_ID;
      Quiesced_Out : out Boolean)
   with
     Global => (In_Out => (RT, HW_Lock_State, HW_Platform_State)),
     Pre    => Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Runtime_Well_Formed (RT),
     Post   => Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Runtime_Well_Formed (RT)
               and then RT.Core_Paused (Core)
               and then RT.H = RT'Old.H
               and then (if Quiesced_Out then Core_Execution_Quiesced (RT, Core))
   is
      Saved_H   : constant Hypervisor_State := RT.H with Ghost;
      Rem_Polls : Natural := Max_Quiesce_Polls;
   begin
      Set_Core_Admin_Pause (RT, Core, True);
      if not Core_Execution_Quiesced (RT, Core) then
         HW_Send_Preempt_IPI (Core);
      end if;

      while not Core_Execution_Quiesced (RT, Core) and then Rem_Polls > 0 loop
         pragma Loop_Invariant (Ghost_Lock_Held);
         pragma Loop_Invariant (Ghost_Boot_Published);
         pragma Loop_Invariant (Runtime_Well_Formed (RT));
         pragma Loop_Invariant (RT.Core_Paused (Core));
         pragma Loop_Invariant (RT.H = Saved_H);
         pragma Loop_Variant (Decreases => Rem_Polls);
         if Rem_Polls mod 1_024 = 0 then
            HW_Send_Preempt_IPI (Core);
         end if;
         HW_Spin_Unlock;
         HW_Pause;
         HW_Spin_Lock;
         Rem_Polls := Rem_Polls - 1;
      end loop;
      Quiesced_Out := Core_Execution_Quiesced (RT, Core);
   end Wait_For_Physical_Core_Quiesced;

   procedure Handle_Signed_Hex
     (Hex_Str             : String;
      Shutdown_Authorized : out Boolean)
   with
     Global => (In_Out => (RT, HW_Lock_State, HW_Serial_State, HW_Platform_State,
                           HW_Guest_Mem_State, HW_Guest_Ctx_State, HW_MMU_State)),
     Pre    => not Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Runtime_Well_Formed (RT)
               and then Hex_Str'Last < Integer'Last - 2,
     Post   => not Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Runtime_Well_Formed (RT)
   is
      Frame        : Byte_Array (1 .. Max_Signed_Ctrl_Len);
      Raw_Len      : Natural;
      Dec_St       : Hex_Decode_Status;
      Outcome      : Control_Outcome_Kind;
      Target_C     : Cell_ID;
      Reload_Req   : Verified_Reload_Request;
      Sched_Req    : Verified_Sched_Request;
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

      Authorize_Signed_Control_Frame_Ex
        (H                  => RT.H,
         Signed_Frame       => Frame (1 .. Raw_Len),
         Allow_Fault_Inject => NakedHyper_Build_Config.Allow_Fault_Injection,
         Outcome            => Outcome,
         Target_Cell_Out    => Target_C,
         Reload_Req_Out     => Reload_Req,
         Sched_Req_Out      => Sched_Req,
         Status             => St);

      pragma Assert (Runtime_Well_Formed (RT));

      if Outcome = Outcome_Pending_Quiesce_Ack then
         Wait_For_Cell_Core_Quiesced (Target_C, Quiesced);
         if not Quiesced then
            St := Status_Resource_Busy;
         end if;

      elsif Outcome = Outcome_Pending_HW_Reload then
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
                  HW_Scrub_And_Load_Cell_Payload
                    (Cell            => Reload_Req.Target_Cell,
                     Plan            => Plan,
                     Use_V2_Payload  => Use_V2,
                     Entry_PA_Out    => Actual_Entry,
                     Payload_SHA_Out => Loaded_Sha);

                  Finalize_Verified_Hardware_Reload
                    (RT                => RT,
                     Req               => Reload_Req,
                     Actual_Entry_PA   => Actual_Entry,
                     Actual_Loaded_SHA => Loaded_Sha,
                     Status            => St);
               end if;
            end;
         end if;

      elsif Outcome = Outcome_Authorized_Reset_Topology then
         declare
            All_Quiesced : Boolean := True;
            Core_Q       : Boolean;
         begin
            for K in Guest_Core_ID loop
               Wait_For_Physical_Core_Quiesced (K, Core_Q);
               if not Core_Q then
                  All_Quiesced := False;
               end if;
               pragma Loop_Invariant (Ghost_Lock_Held);
               pragma Loop_Invariant (Ghost_Boot_Published);
               pragma Loop_Invariant (Runtime_Well_Formed (RT));
            end loop;

            if All_Quiesced
              and then (for all C in Cell_ID => not RT.Leases (C).Active)
            then
               Reset_Runtime_Topology (RT);
               St := Status_OK;
            else
               for K in Guest_Core_ID loop
                  Set_Core_Admin_Pause (RT, K, False);
                  pragma Loop_Invariant (Runtime_Well_Formed (RT));
               end loop;
               St := Status_Resource_Busy;
            end if;
         end;

      elsif Outcome = Outcome_Authorized_Config_Core then
         declare
            Cfg_Hz  : Valid_HW_Timer_Hz;
            Cfg_Now : Monotonic_Ticks;
         begin
            Cfg_Hz  := HW_Get_Timer_Hz;
            Cfg_Now := HW_Read_Timer_Ticks;
            Configure_Runtime_Core_Schedule
              (RT       => RT,
               Req      => Sched_Req,
               Timer_Hz => Cfg_Hz,
               Now_Tick => Cfg_Now,
               Status   => St);
         end;

      elsif Outcome = Outcome_Authorized_Admit_Cell then
         declare
            Plan         : Cell_Scrub_Plan;
            Actual_Entry : Unsigned_64;
            Loaded_Sha   : Bytes_32;
            S2_Tbl       : S2_L2_Table;
            Core_Q       : Boolean;
         begin
            Wait_For_Physical_Core_Quiesced (Sched_Req.Target_Core, Core_Q);
            if not Core_Q then
               St := Status_Resource_Busy;
            else
               Prepare_Admitted_Cell_Load (RT, Sched_Req, Plan, St);
               if St = Status_OK then
                  HW_Scrub_And_Load_Cell_Payload
                    (Cell            => Sched_Req.Target_Cell,
                     Plan            => Plan,
                     Use_V2_Payload  => Sched_Req.Use_V2,
                     Entry_PA_Out    => Actual_Entry,
                     Payload_SHA_Out => Loaded_Sha);

                  Commit_Admitted_Cell
                    (RT                => RT,
                     Req               => Sched_Req,
                     Target_HW_Arch    => Current_Target_Arch,
                     Actual_Entry_PA   => Actual_Entry,
                     Actual_Loaded_SHA => Loaded_Sha,
                     S2_Table_Out      => S2_Tbl,
                     Status            => St);

                  if St = Status_OK then
                     HW_Install_Cell_S2_Table (Sched_Req.Target_Cell, S2_Tbl);
                  end if;
               end if;
            end if;
            Set_Core_Admin_Pause (RT, Sched_Req.Target_Core, False);
         end;

      elsif Outcome = Outcome_Authorized_Set_NonCoop then
         Set_Cell_NonCoop_Mode (RT, Sched_Req.Target_Cell, Sched_Req.NonCoop);
         St := Status_OK;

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
     Global => (In_Out => (RT, HW_Lock_State, HW_Serial_State, HW_Platform_State,
                           HW_Guest_Mem_State, HW_Guest_Ctx_State, HW_MMU_State)),
     Pre    => not Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Runtime_Well_Formed (RT)
               and then Line'Last <= Max_Serial_Line_Len,
     Post   => not Ghost_Lock_Held
               and then Ghost_Boot_Published
               and then Runtime_Well_Formed (RT)
   is
      Kind        : Parsed_Serial_Kind;
      Hex_First   : Positive;
      Hex_Last    : Natural;
      Target_ID   : Cell_ID;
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
         Fault_Cell_Out      => Target_ID);

      case Kind is
         when Serial_Cmd_Empty =>
            null;

         when Serial_Cmd_Ping =>
            Serial_Put_Line ("+PONG NAKEDHYPER");

         when Serial_Cmd_Status =>
            Print_Status;

         when Serial_Cmd_Sched_Status =>
            Print_Sched_Status (Guest_Core_ID (Target_ID));

         when Serial_Cmd_Cell_Status =>
            Print_Cell_Status (Target_ID);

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
               Cell               => Target_ID,
               Allow_Fault_Inject => NakedHyper_Build_Config.Allow_Fault_Injection,
               Status             => St);
            HW_Spin_Unlock;
            if St = Status_OK then
               Serial_Put ("+FAULT_ARMED cell=");
               Put_U64 (Unsigned_64 (Target_ID));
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
      Serial_Put_Line (" Version : 0.3.0 (Dedicated + Fractional Temporal Partitioning)");
      Serial_Put_Line ("================================================================");

      if Current_Target_Arch = Arch_ARM64_EL2 then
         Serial_Put_Line ("[ARCH] Hardware Mode          : ARMv8-A EL2 + VTTBR_EL2 Stage-2 MMU + CNTHP");
      else
         Serial_Put_Line ("[ARCH] Hardware Mode          : x86-64 AMD-V SVM (VMRUN) + Hardware NPT + LAPIC");
      end if;
      Serial_Put ("[SMP ] Online Physical Cores  : ");
      Put_U64 (Unsigned_64 (Online_Cores));
      Serial_Put_Line (" (Core 0 = Hypervisor Control, Cores 1..N = Dedicated/Fractional)");
      Serial_Put ("[TIME] Monotonic HW Timer Hz  : ");
      declare
         Boot_Hz : Valid_HW_Timer_Hz;
      begin
         Boot_Hz := HW_Get_Timer_Hz;
         Put_Ticks (Boot_Hz);
      end;
      Serial_Put_Line (" Hz");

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
      Serial_Put_Line ("[CELL] Cell 1 Online (Core 1) : Seq=1 Epoch=1 Mode=Dedicated (1.00 CPU)");
      Serial_Put_Line ("[CELL] Cell 2 Online (Core 2) : Seq=1 Epoch=1 Mode=Dedicated (1.00 CPU)");
      Serial_Put_Line ("[READY] NakedHyper Control Plane Ready");

      --  4. Release-publish boot readiness to AP cores 1..N
      HW_Publish_Boot_Ready;

      loop
         pragma Loop_Invariant (not Ghost_Lock_Held);
         pragma Loop_Invariant (Ghost_Boot_Published);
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
