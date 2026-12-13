pragma SPARK_Mode (On);

package body NakedHyper_Types is

   procedure Zeroize_Bytes (Buf : out Byte_Array) is
   begin
      Buf := (others => 0);
   end Zeroize_Bytes;

   function Constant_Time_Eq_32 (A, B : Bytes_32) return Boolean is
      Diff  : Unsigned_8 := 0;
      Equal : Boolean := True with Ghost;
   begin
      for I in Bytes_32'Range loop
         Diff := Diff or (A (I) xor B (I));
         if A (I) /= B (I) then
            Equal := False;
         end if;
         pragma Loop_Invariant
           (Equal = (for all K in 1 .. I => A (K) = B (K)));
         pragma Loop_Invariant
           ((Diff = 0) = Equal);
      end loop;
      return Diff = 0;
   end Constant_Time_Eq_32;

end NakedHyper_Types;
