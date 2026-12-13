pragma SPARK_Mode (On);

with Interfaces; use Interfaces;

package NakedHyper_Types is

   --  System-wide bounded static capacities (Zero dynamic heap)
   Max_Cells                  : constant := 8;
   Max_Cores                  : constant := 16;
   Max_Frames                 : constant := 256; --  256 x 2 MiB = 512 MiB window
   Hypervisor_Reserved_Frames : constant := 8;   --  0 .. 16 MiB owned strictly by EL2/SVM
   Frame_Size_Bytes           : constant Unsigned_64 := 16#0020_0000#; --  2 MiB block
   Max_Devices                : constant := 16;
   Max_Bus_Channels           : constant := 8;
   Bus_Ring_Capacity          : constant := 16;
   Bus_Msg_Max_Bytes          : constant := 128;

   subtype Cell_ID is Positive range 1 .. Max_Cells;
   subtype Opt_Cell_ID is Natural range 0 .. Max_Cells;
   No_Cell : constant Opt_Cell_ID := 0;

   subtype Core_ID is Natural range 0 .. Max_Cores - 1;
   Hypervisor_BSP_Core : constant Core_ID := 0;
   subtype Guest_Core_ID is Core_ID range 1 .. Max_Cores - 1;

   subtype Frame_Index is Natural range 0 .. Max_Frames - 1;
   subtype Hypervisor_Frame_Index is Frame_Index range 0 .. Hypervisor_Reserved_Frames - 1;
   subtype Allocatable_Frame_Index is Frame_Index range Hypervisor_Reserved_Frames .. Max_Frames - 1;

   subtype Device_ID is Positive range 1 .. Max_Devices;
   subtype Channel_ID is Positive range 1 .. Max_Bus_Channels;

   type Status_Code is
     (Status_OK,
      Status_Invalid_State,
      Status_Resource_Busy,
      Status_Out_Of_Capacity,
      Status_Permission_Denied,
      Status_DMA_Not_Quiesced,
      Status_Not_Scrubbed,
      Status_Auth_Failed,
      Status_Manifest_Invalid,
      Status_Replay_Detected,
      Status_Rollback_Blocked,
      Status_Would_Block,
      Status_Channel_Reset);

   --  Hardware W^X-by-construction permission model: RWX cannot be represented.
   type Mem_Perm is (Perm_None, Perm_RO, Perm_RW, Perm_RX);

   function Is_Writable (P : Mem_Perm) return Boolean is (P = Perm_RW);
   function Is_Executable (P : Mem_Perm) return Boolean is (P = Perm_RX);
   function Is_WX_Compliant (P : Mem_Perm) return Boolean is
     (not (Is_Writable (P) and then Is_Executable (P)))
   with
     Post => Is_WX_Compliant'Result = True;

   type Mem_Attr is (Mem_Normal_WB, Mem_Device_MMIO);

   type Frame_Owner_Kind is (Frame_Free, Frame_Hypervisor, Frame_Cell);

   type Cell_State is
     (Cell_Unconfigured,
      Cell_Stopped,
      Cell_Running,
      Cell_Faulted,
      Cell_Restarting);

   type Target_Arch is (Arch_ARM64_EL2, Arch_X86_64_SVM);

   subtype Byte is Unsigned_8;
   type Byte_Array is array (Positive range <>) of Byte;
   subtype Bytes_32 is Byte_Array (1 .. 32);
   subtype Bytes_64 is Byte_Array (1 .. 64);
   subtype Bus_Payload is Byte_Array (1 .. Bus_Msg_Max_Bytes);
   subtype Bus_Payload_Len is Natural range 0 .. Bus_Msg_Max_Bytes;

   procedure Zeroize_Bytes (Buf : out Byte_Array)
   with
     Global => null,
     Post   => (for all I in Buf'Range => Buf (I) = 0);

   function Constant_Time_Eq_32 (A, B : Bytes_32) return Boolean
   with
     Global => null,
     Post   => Constant_Time_Eq_32'Result = (A = B);

   function Frame_To_Phys_Addr (F : Frame_Index) return Unsigned_64 is
     (Unsigned_64 (F) * Frame_Size_Bytes)
   with
     Post => (Frame_To_Phys_Addr'Result mod Frame_Size_Bytes) = 0
             and then Frame_To_Phys_Addr'Result <= Unsigned_64 (Max_Frames - 1) * Frame_Size_Bytes;

end NakedHyper_Types;
