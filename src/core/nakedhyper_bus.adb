pragma SPARK_Mode (On);

package body NakedHyper_Bus is

   procedure Init_Bus (B : out Bus_Table) is
   begin
      B.Channels := (others => (Configured      => False,
                                Producer        => No_Cell,
                                Consumer        => No_Cell,
                                Epoch           => 0,
                                Consumer_Ack_Ep => 0,
                                Head            => 0,
                                Tail            => 0,
                                Count           => 0,
                                Slots           => (others => (Len  => 0,
                                                               Data => (others => 0)))));
   end Init_Bus;

   procedure Configure_Channel
     (B        : in out Bus_Table;
      Ch       : Channel_ID;
      Producer : Cell_ID;
      Consumer : Cell_ID;
      Status   : out Status_Code)
   is
   begin
      if Producer = Consumer then
         Status := Status_Permission_Denied;
         return;
      end if;

      if B.Channels (Ch).Configured then
         Status := Status_Resource_Busy;
         return;
      end if;

      B.Channels (Ch) :=
        (Configured      => True,
         Producer        => Producer,
         Consumer        => Consumer,
         Epoch           => 1,
         Consumer_Ack_Ep => 1,
         Head            => 0,
         Tail            => 0,
         Count           => 0,
         Slots           => (others => (Len  => 0,
                                        Data => (others => 0))));
      Status := Status_OK;
   end Configure_Channel;

   procedure Bus_Send
     (B       : in out Bus_Table;
      Ch      : Channel_ID;
      Caller  : Cell_ID;
      Payload : Bus_Payload;
      Len     : Bus_Payload_Len;
      Status  : out Status_Code)
   is
      T_Idx : Ring_Slot_Index;
   begin
      if not B.Channels (Ch).Configured or else B.Channels (Ch).Producer /= Caller then
         Status := Status_Permission_Denied;
         return;
      end if;

      if B.Channels (Ch).Count = Bus_Ring_Capacity then
         Status := Status_Would_Block;
         return;
      end if;

      T_Idx := B.Channels (Ch).Tail;
      B.Channels (Ch).Slots (T_Idx).Data := (others => 0);
      if Len > 0 then
         for I in 1 .. Len loop
            B.Channels (Ch).Slots (T_Idx).Data (I) := Payload (I);
         end loop;
      end if;
      B.Channels (Ch).Slots (T_Idx).Len := Len;
      B.Channels (Ch).Count := B.Channels (Ch).Count + 1;
      B.Channels (Ch).Tail  := (B.Channels (Ch).Head + B.Channels (Ch).Count) mod Bus_Ring_Capacity;
      Status := Status_OK;
   end Bus_Send;

   procedure Bus_Recv
     (B           : in out Bus_Table;
      Ch          : Channel_ID;
      Caller      : Cell_ID;
      Payload_Out : out Bus_Payload;
      Len_Out     : out Bus_Payload_Len;
      Epoch_Out   : out Unsigned_64;
      Status      : out Status_Code)
   is
      H_Idx : Ring_Slot_Index;
   begin
      Zeroize_Bytes (Payload_Out);
      Len_Out   := 0;
      Epoch_Out := 0;

      if not B.Channels (Ch).Configured or else B.Channels (Ch).Consumer /= Caller then
         Status := Status_Permission_Denied;
         return;
      end if;

      Epoch_Out := B.Channels (Ch).Epoch;

      if B.Channels (Ch).Consumer_Ack_Ep < B.Channels (Ch).Epoch then
         B.Channels (Ch).Consumer_Ack_Ep := B.Channels (Ch).Epoch;
         Status := Status_Channel_Reset;
         return;
      end if;

      if B.Channels (Ch).Count = 0 then
         Status := Status_Would_Block;
         return;
      end if;

      H_Idx       := B.Channels (Ch).Head;
      Payload_Out := B.Channels (Ch).Slots (H_Idx).Data;
      Len_Out     := B.Channels (Ch).Slots (H_Idx).Len;

      --  Scrub consumed slot immediately to prevent stale cross-epoch disclosure
      Zeroize_Bytes (B.Channels (Ch).Slots (H_Idx).Data);
      B.Channels (Ch).Slots (H_Idx).Len := 0;

      B.Channels (Ch).Head  := (H_Idx + 1) mod Bus_Ring_Capacity;
      B.Channels (Ch).Count := B.Channels (Ch).Count - 1;
      Status := Status_OK;
   end Bus_Recv;

   procedure Bus_Notify_Cell_Restart
     (B    : in out Bus_Table;
      Cell : Cell_ID)
   is
      Orig : constant Channel_Array := B.Channels with Ghost;
   begin
      for Ch in Channel_ID loop
         if B.Channels (Ch).Configured
           and then (B.Channels (Ch).Producer = Cell or else B.Channels (Ch).Consumer = Cell)
         then
            B.Channels (Ch).Epoch := B.Channels (Ch).Epoch + 1;
            B.Channels (Ch).Head  := 0;
            B.Channels (Ch).Tail  := 0;
            B.Channels (Ch).Count := 0;
            B.Channels (Ch).Slots := (others => (Len  => 0,
                                                 Data => (others => 0)));
         end if;

         pragma Loop_Invariant
           (for all K in 1 .. Ch =>
              Channel_Well_Formed (B.Channels (K))
              and then
              (if not Orig (K).Configured
                  or else (Orig (K).Producer /= Cell and then Orig (K).Consumer /= Cell)
               then
                  B.Channels (K) = Orig (K)
               else
                  B.Channels (K).Configured
                  and then B.Channels (K).Producer = Orig (K).Producer
                  and then B.Channels (K).Consumer = Orig (K).Consumer
                  and then B.Channels (K).Epoch = Orig (K).Epoch + 1
                  and then B.Channels (K).Count = 0));
         pragma Loop_Invariant
           (for all K in Channel_ID =>
              (if K > Ch then B.Channels (K) = Orig (K)));
      end loop;
   end Bus_Notify_Cell_Restart;

end NakedHyper_Bus;
