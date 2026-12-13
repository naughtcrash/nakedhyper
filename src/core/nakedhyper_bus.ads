pragma SPARK_Mode (On);

with Interfaces;       use Interfaces;
with NakedHyper_Types; use NakedHyper_Types;

package NakedHyper_Bus is

   subtype Ring_Slot_Index is Natural range 0 .. Bus_Ring_Capacity - 1;
   subtype Ring_Count is Natural range 0 .. Bus_Ring_Capacity;

   type Bus_Message is record
      Len  : Bus_Payload_Len := 0;
      Data : Bus_Payload     := (others => 0);
   end record;

   type Ring_Slot_Array is array (Ring_Slot_Index) of Bus_Message;

   type Bus_Channel is record
      Configured      : Boolean         := False;
      Producer        : Opt_Cell_ID     := No_Cell;
      Consumer        : Opt_Cell_ID     := No_Cell;
      Epoch           : Unsigned_64     := 0;
      Consumer_Ack_Ep : Unsigned_64     := 0;
      Head            : Ring_Slot_Index := 0;
      Tail            : Ring_Slot_Index := 0;
      Count           : Ring_Count      := 0;
      Slots           : Ring_Slot_Array := (others => (others => <>));
   end record;

   type Channel_Array is array (Channel_ID) of Bus_Channel;

   type Bus_Table is record
      Channels : Channel_Array := (others => (others => <>));
   end record;

   function Channel_Well_Formed (C : Bus_Channel) return Boolean is
     ((if not C.Configured then
          C.Producer = No_Cell
          and then C.Consumer = No_Cell
          and then C.Count = 0
          and then C.Head = 0
          and then C.Tail = 0
       else
          C.Producer in Cell_ID
          and then C.Consumer in Cell_ID
          and then C.Producer /= C.Consumer
          and then C.Epoch >= 1
          and then C.Consumer_Ack_Ep <= C.Epoch
          and then C.Tail = (C.Head + C.Count) mod Bus_Ring_Capacity));

   function Bus_Well_Formed (B : Bus_Table) return Boolean is
     (for all Ch in Channel_ID => Channel_Well_Formed (B.Channels (Ch)));

   procedure Init_Bus (B : out Bus_Table)
   with
     Global => null,
     Post   => Bus_Well_Formed (B)
               and then (for all Ch in Channel_ID => not B.Channels (Ch).Configured);

   procedure Configure_Channel
     (B        : in out Bus_Table;
      Ch       : Channel_ID;
      Producer : Cell_ID;
      Consumer : Cell_ID;
      Status   : out Status_Code)
   with
     Global => null,
     Pre    => Bus_Well_Formed (B),
     Post   => Bus_Well_Formed (B)
               and then Status not in Status_Auth_Failed | Status_Replay_Detected
               and then (if Producer = Consumer then
                            Status = Status_Permission_Denied and then B = B'Old
                         elsif B'Old.Channels (Ch).Configured then
                            Status = Status_Resource_Busy and then B = B'Old
                         else
                            Status = Status_OK
                            and then B.Channels (Ch).Configured
                            and then B.Channels (Ch).Producer = Producer
                            and then B.Channels (Ch).Consumer = Consumer
                            and then B.Channels (Ch).Epoch = 1
                            and then B.Channels (Ch).Count = 0
                            and then (for all K in Channel_ID =>
                                        (if K /= Ch then B.Channels (K) = B'Old.Channels (K))));

   procedure Bus_Send
     (B       : in out Bus_Table;
      Ch      : Channel_ID;
      Caller  : Cell_ID;
      Payload : Bus_Payload;
      Len     : Bus_Payload_Len;
      Status  : out Status_Code)
   with
     Global => null,
     Pre    => Bus_Well_Formed (B),
     Post   => Bus_Well_Formed (B)
               and then Status not in Status_Auth_Failed | Status_Replay_Detected
               and then (for all K in Channel_ID =>
                           (if K /= Ch then B.Channels (K) = B'Old.Channels (K)))
               and then (if not B'Old.Channels (Ch).Configured
                            or else B'Old.Channels (Ch).Producer /= Caller
                         then
                            Status = Status_Permission_Denied
                            and then B.Channels (Ch) = B'Old.Channels (Ch)
                         elsif B'Old.Channels (Ch).Count = Bus_Ring_Capacity then
                            Status = Status_Would_Block
                            and then B.Channels (Ch) = B'Old.Channels (Ch)
                         else
                            Status = Status_OK
                            and then B.Channels (Ch).Count = B'Old.Channels (Ch).Count + 1
                            and then B.Channels (Ch).Producer = B'Old.Channels (Ch).Producer
                            and then B.Channels (Ch).Consumer = B'Old.Channels (Ch).Consumer);

   procedure Bus_Recv
     (B           : in out Bus_Table;
      Ch          : Channel_ID;
      Caller      : Cell_ID;
      Payload_Out : out Bus_Payload;
      Len_Out     : out Bus_Payload_Len;
      Epoch_Out   : out Unsigned_64;
      Status      : out Status_Code)
   with
     Global => null,
     Pre    => Bus_Well_Formed (B),
     Post   => Bus_Well_Formed (B)
               and then Status not in Status_Auth_Failed | Status_Replay_Detected
               and then (for all K in Channel_ID =>
                           (if K /= Ch then B.Channels (K) = B'Old.Channels (K)))
               and then (if not B'Old.Channels (Ch).Configured
                            or else B'Old.Channels (Ch).Consumer /= Caller
                         then
                            Status = Status_Permission_Denied
                            and then Len_Out = 0
                            and then (for all I in Payload_Out'Range => Payload_Out (I) = 0)
                         elsif B'Old.Channels (Ch).Consumer_Ack_Ep < B'Old.Channels (Ch).Epoch then
                            Status = Status_Channel_Reset
                            and then Len_Out = 0
                            and then B.Channels (Ch).Consumer_Ack_Ep = B.Channels (Ch).Epoch
                            and then (for all I in Payload_Out'Range => Payload_Out (I) = 0)
                         elsif B'Old.Channels (Ch).Count = 0 then
                            Status = Status_Would_Block
                            and then Len_Out = 0
                            and then (for all I in Payload_Out'Range => Payload_Out (I) = 0)
                         else
                            Status = Status_OK
                            and then B.Channels (Ch).Count = B'Old.Channels (Ch).Count - 1
                            and then (for all I in Bus_Payload'Range =>
                                        B.Channels (Ch).Slots (B'Old.Channels (Ch).Head).Data (I) = 0));

   --  Called on independent cell restart: scrubs in-flight ring slots and
   --  advances Epoch on any channel touching Cell, while proving STRICT
   --  non-interference on all channels between unrelated cells!
   procedure Bus_Notify_Cell_Restart
     (B    : in out Bus_Table;
      Cell : Cell_ID)
   with
     Global => null,
     Pre    => Bus_Well_Formed (B)
               and then (for all Ch in Channel_ID =>
                           B.Channels (Ch).Epoch < Unsigned_64'Last),
     Post   => Bus_Well_Formed (B)
               and then (for all Ch in Channel_ID =>
                           (if not B'Old.Channels (Ch).Configured
                               or else (B'Old.Channels (Ch).Producer /= Cell
                                        and then B'Old.Channels (Ch).Consumer /= Cell)
                            then
                               B.Channels (Ch) = B'Old.Channels (Ch)
                            else
                               B.Channels (Ch).Configured
                               and then B.Channels (Ch).Producer = B'Old.Channels (Ch).Producer
                               and then B.Channels (Ch).Consumer = B'Old.Channels (Ch).Consumer
                               and then B.Channels (Ch).Epoch = B'Old.Channels (Ch).Epoch + 1
                               and then B.Channels (Ch).Count = 0));

end NakedHyper_Bus;
