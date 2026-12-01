--  Independent Reliable LCD demo. Uses only existing Beacon public APIs.
--  UDP frames -> Wire.Decode -> local Try_Publish -> three Reliable LCDs.
with Ada.Text_IO; use Ada.Text_IO;
with Beacon; use Beacon;
with Beacon.Bridge;
with Beacon.Transport.UDP;
with Beacon.Wire;
with Demo_Config; use Demo_Config;
with Telemetry; use Telemetry;
with Telemetry.Codecs; use Telemetry.Codecs;

procedure LCD_Reliable is
   package Wire renames Beacon.Wire;
   use type Wire.Decode_Status;
   use type Wire.Topic_Id_Type;

   Temp_Net, Hum_Net, Cmd_Net : aliased Beacon.Transport.UDP.UDP_Transport;

   package Cmd_In is new Beacon.Bridge
     (Command_Topic, Command_Topic_Id, Serialize_Command, Deserialize_Command);

   Temp_Pub : Temperature_Topic.Publisher;
   Hum_Pub  : Humidity_Topic.Publisher;
   Temp_Sub_1 : aliased Temperature_Topic.Subscriber (Reliable);
   Temp_Sub_2 : aliased Temperature_Topic.Subscriber (Reliable);
   Temp_Sub_3 : aliased Temperature_Topic.Subscriber (Reliable);
   Hum_Sub_1 : aliased Humidity_Topic.Subscriber (Reliable);
   Hum_Sub_2 : aliased Humidity_Topic.Subscriber (Reliable);
   Hum_Sub_3 : aliased Humidity_Topic.Subscriber (Reliable);
   Cmd_Sub  : aliased Command_Topic.Subscriber (Reliable);

   Stopping : Boolean := False with Atomic;

   type Pause_Array is array (1 .. 3) of Boolean;
   type Natural_Array is array (1 .. 3) of Natural;

   protected Controls is
      procedure Toggle (Index : Positive);
      procedure Toggle_Hum;
      procedure Resume_All;
      procedure Quit;
      function Paused (Index : Positive) return Boolean;
      function Hum_Paused return Boolean;
      function Exit_Requested return Boolean;
   private
      T_Paused : Pause_Array := [others => False];
      H_Paused : Boolean := False;
      Exit_Now : Boolean := False;
   end Controls;

   protected body Controls is
      procedure Toggle (Index : Positive) is
      begin
         T_Paused (Index) := not T_Paused (Index);
      end Toggle;
      procedure Toggle_Hum is
      begin
         H_Paused := not H_Paused;
      end Toggle_Hum;
      procedure Resume_All is
      begin
         T_Paused := [others => False];
         H_Paused := False;
      end Resume_All;
      procedure Quit is
      begin
         Exit_Now := True;
      end Quit;
      function Paused (Index : Positive) return Boolean is (T_Paused (Index));
      function Hum_Paused return Boolean is (H_Paused);
      function Exit_Requested return Boolean is (Exit_Now);
   end Controls;

   protected Stats is
      procedure Note_Temp
        (F : Temperature_Topic.Delivery_Failures; Delivered : Boolean);
      procedure Note_Hum
        (F : Humidity_Topic.Delivery_Failures; Delivered : Boolean);
      function Temp_Mask return String;
      function Hum_Mask return String;
      function Temp_Failed return Natural;
      function Hum_Failed return Natural;
      function Temp_Arrivals return Natural;
      function Hum_Arrivals return Natural;
      function Temp_Rejected (Index : Positive) return Natural;
      function Hum_Rejected (Index : Positive) return Natural;
   private
      T_Mask : String (Temperature_Topic.Delivery_Failures'Range) := [others => '0'];
      H_Mask : String (Humidity_Topic.Delivery_Failures'Range) := [others => '0'];
      T_Fail : Natural := 0;
      H_Fail : Natural := 0;
      T_Total : Natural := 0;
      H_Total : Natural := 0;
      T_Rejected : Natural_Array := [others => 0];
      H_Rejected : Natural_Array := [others => 0];
   end Stats;

   protected body Stats is
      procedure Note_Temp
        (F : Temperature_Topic.Delivery_Failures; Delivered : Boolean) is
      begin
         T_Total := T_Total + 1;
         if not Delivered then
            T_Fail := T_Fail + 1;
         end if;
         for I in F'Range loop
            T_Mask (I) := (if F (I) then '1' else '0');
            if I <= 3 and then F (I) then
               T_Rejected (I) := T_Rejected (I) + 1;
            end if;
         end loop;
      end Note_Temp;
      procedure Note_Hum
        (F : Humidity_Topic.Delivery_Failures; Delivered : Boolean) is
      begin
         H_Total := H_Total + 1;
         if not Delivered then
            H_Fail := H_Fail + 1;
         end if;
         for I in F'Range loop
            H_Mask (I) := (if F (I) then '1' else '0');
            if I <= 3 and then F (I) then
               H_Rejected (I) := H_Rejected (I) + 1;
            end if;
         end loop;
      end Note_Hum;
      function Temp_Mask return String is (T_Mask);
      function Hum_Mask return String is (H_Mask);
      function Temp_Failed return Natural is (T_Fail);
      function Hum_Failed return Natural is (H_Fail);
      function Temp_Arrivals return Natural is (T_Total);
      function Hum_Arrivals return Natural is (H_Total);
      function Temp_Rejected (Index : Positive) return Natural is
        (T_Rejected (Index));
      function Hum_Rejected (Index : Positive) return Natural is
        (H_Rejected (Index));
   end Stats;

   task Keyboard;
   task body Keyboard is
      Line : String (1 .. 40);
      Last : Natural;
   begin
      loop
         Get_Line (Line, Last);
         if Last > 0 then
            case Line (1) is
               when '1' => Controls.Toggle (1);
               when '2' => Controls.Toggle (2);
               when '3' => Controls.Toggle (3);
               when 'R' | 'r' => Controls.Resume_All;
               when 'H' | 'h' => Controls.Toggle_Hum;
               when 'Q' | 'q' => Controls.Quit; exit;
               when others => null;
            end case;
         end if;
      end loop;
   exception
      when End_Error => Controls.Quit;
   end Keyboard;

   task Temp_Ingress is
      entry Go;
   end Temp_Ingress;
   task body Temp_Ingress is
      Frame : Wire.Byte_Array (1 .. Wire.Max_Frame);
      Payload : Wire.Byte_Array (1 .. Wire.Max_Payload);
      Count, PL : Natural;
      Id : Wire.Topic_Id_Type;
      Seq : Wire.Sequence_Type;
      Status : Wire.Decode_Status;
      Msg : Reading;
      Valid, Delivered : Boolean;
      Failures : Temperature_Topic.Delivery_Failures;
   begin
      accept Go;
      while not Stopping loop
         Beacon.Transport.UDP.Receive (Temp_Net, Frame, Count, 0.1);
         if Count > 0 then
            Wire.Decode (Frame (1 .. Count), Id, Seq, Payload, PL, Status);
            if Status = Wire.Ok and then Id = Temperature_Topic_Id then
               Deserialize_Reading (Payload (1 .. PL), Msg, Valid);
               if Valid then
                  Temperature_Topic.Try_Publish
                    (Temp_Pub, Msg, Delivered, Failures);
                  Stats.Note_Temp (Failures, Delivered);
               end if;
            end if;
         end if;
      end loop;
   end Temp_Ingress;

   task Hum_Ingress is
      entry Go;
   end Hum_Ingress;
   task body Hum_Ingress is
      Frame : Wire.Byte_Array (1 .. Wire.Max_Frame);
      Payload : Wire.Byte_Array (1 .. Wire.Max_Payload);
      Count, PL : Natural;
      Id : Wire.Topic_Id_Type;
      Seq : Wire.Sequence_Type;
      Status : Wire.Decode_Status;
      Msg : Humidity_Reading;
      Valid, Delivered : Boolean;
      Failures : Humidity_Topic.Delivery_Failures;
   begin
      accept Go;
      while not Stopping loop
         Beacon.Transport.UDP.Receive (Hum_Net, Frame, Count, 0.1);
         if Count > 0 then
            Wire.Decode (Frame (1 .. Count), Id, Seq, Payload, PL, Status);
            if Status = Wire.Ok and then Id = Humidity_Topic_Id then
               Deserialize_Humidity (Payload (1 .. PL), Msg, Valid);
               if Valid then
                  Humidity_Topic.Try_Publish
                    (Hum_Pub, Msg, Delivered, Failures);
                  Stats.Note_Hum (Failures, Delivered);
               end if;
            end if;
         end if;
      end loop;
   end Hum_Ingress;

   type Reading_Array is array (1 .. 3) of Reading;
   type Humidity_Array is array (1 .. 3) of Humidity_Reading;
   type Boolean_Array is array (1 .. 3) of Boolean;
   type Float_Array is array (1 .. 3) of Float;

   T : Reading_Array;
   H : Humidity_Array;
   C : Command;
   Got : Boolean;
   Have_T : Boolean_Array := [others => False];
   Last_T : Float_Array := [others => 0.0];
   Temp_Seq : Natural_Array := [others => 0];
   Have_H : Boolean_Array := [others => False];
   Last_H : Float_Array := [others => 0.0];
   Hum_Seq : Natural_Array := [others => 0];
   Shutdown : Boolean := False;

   procedure Queue_Line (Name : String; Count : Natural; Paused : Boolean);
   procedure Queue_Line (Name : String; Count : Natural; Paused : Boolean) is
      Bar : String (1 .. 32) := [others => ' '];
   begin
      for I in 1 .. Count loop
         Bar (I) := '=';
      end loop;
      Put_Line (Name & " [" & Bar & "]" & Count'Image & "/32"
                & (if Count = 32 then " FULL" else "")
                & (if Paused then " PAUSED" else ""));
   end Queue_Line;

   procedure Draw;
   procedure Draw is
      Temp_Counts : constant Natural_Array :=
        [Temperature_Topic.Pending (Temp_Sub_1),
         Temperature_Topic.Pending (Temp_Sub_2),
         Temperature_Topic.Pending (Temp_Sub_3)];
      Hum_Counts : constant Natural_Array :=
        [Humidity_Topic.Pending (Hum_Sub_1),
         Humidity_Topic.Pending (Hum_Sub_2),
         Humidity_Topic.Pending (Hum_Sub_3)];
   begin
      Put (ASCII.ESC & "[2J" & ASCII.ESC & "[H");
      Put_Line ("=============== BEACON: THREE RELIABLE LCDS ===============");
      Put_Line ("STATUS: " & (if Shutdown then "EMERGENCY STOP" else "RUNNING"));

      for I in 1 .. 3 loop
         New_Line;
         Put_Line ("+---------------------- LCD" & I'Image & " ----------------------+");
         if Have_T (I) then
            Put_Line (" Temperature:" & Last_T (I)'Image & " C   seq"
                      & Temp_Seq (I)'Image);
         else
            Put_Line (" Temperature: waiting for data");
         end if;
         Queue_Line (" Temp    ", Temp_Counts (I), Controls.Paused (I));
         Put_Line (" Temp drops:" & (case I is
           when 1 => Natural'Image (Temperature_Topic.Dropped (Temp_Sub_1)),
           when 2 => Natural'Image (Temperature_Topic.Dropped (Temp_Sub_2)),
           when 3 => Natural'Image (Temperature_Topic.Dropped (Temp_Sub_3))));
         if Have_H (I) then
            Put_Line (" Humidity:" & Last_H (I)'Image & " %   seq"
                      & Hum_Seq (I)'Image);
         else
            Put_Line (" Humidity: waiting for data");
         end if;
         Queue_Line (" Hum     ", Hum_Counts (I),
                     Controls.Paused (I) or else Controls.Hum_Paused);
         Put_Line (" Hum drops:" & (case I is
           when 1 => Natural'Image (Humidity_Topic.Dropped (Hum_Sub_1)),
           when 2 => Natural'Image (Humidity_Topic.Dropped (Hum_Sub_2)),
           when 3 => Natural'Image (Humidity_Topic.Dropped (Hum_Sub_3))));
         Put_Line (" Temperature rejected:" & Stats.Temp_Rejected (I)'Image
                   & "  Humidity rejected:" & Stats.Hum_Rejected (I)'Image);
         Put_Line ("+---------------------------------------------------+");
      end loop;

      New_Line;
      Put_Line ("UC-17: Try_Publish failure bitmaps");
      Put_Line ("  Slots:       1 2 3 4 5 6 7 8");
      Put_Line ("  Temperature [" & Stats.Temp_Mask & "]");
      Put_Line ("  Humidity    [" & Stats.Hum_Mask & "]");
      Put_Line ("  Rejected publications (T/H):"
                & Stats.Temp_Failed'Image & "/" & Stats.Hum_Failed'Image);
      Put_Line ("  Incoming frames (T/H):"
                & Stats.Temp_Arrivals'Image & "/" & Stats.Hum_Arrivals'Image);
      Put_Line ("  1 = queue full / rejected; 0 = accepted or unused");
      Put_Line ("  Slots 1-3 correspond to LCDs 1-3; 4-8 unused.");
      New_Line;
      Put_Line ("1/2/3 + Enter = pause/resume both queues of that LCD");
      Put_Line ("H + Enter = pause/resume humidity for all LCDs");
      Put_Line ("R + Enter = resume all");
      Put_Line ("Q + Enter = exit");
      Put_Line ("===========================================================");
      Flush;
   end Draw;

begin
   Beacon.Transport.UDP.Open (Temp_Net, Group, Temperature_Down);
   Beacon.Transport.UDP.Open (Hum_Net, Group, Humidity_Down);
   Beacon.Transport.UDP.Open (Cmd_Net, Group, Command_Down);

   Temperature_Topic.Create_Publisher (Temp_Pub);
   Humidity_Topic.Create_Publisher (Hum_Pub);
   Temperature_Topic.Create_Subscriber (Temp_Sub_1);
   Temperature_Topic.Create_Subscriber (Temp_Sub_2);
   Temperature_Topic.Create_Subscriber (Temp_Sub_3);
   Humidity_Topic.Create_Subscriber (Hum_Sub_1);
   Humidity_Topic.Create_Subscriber (Hum_Sub_2);
   Humidity_Topic.Create_Subscriber (Hum_Sub_3);
   Command_Topic.Create_Subscriber (Cmd_Sub);

   Cmd_In.Start_Ingress (Cmd_Net'Access);
   Temp_Ingress.Go;
   Hum_Ingress.Go;

   while not Controls.Exit_Requested and then not Shutdown loop
      --  Each LCD consumes at most one message per display cycle.
      for I in 1 .. 3 loop
         if not Controls.Paused (I) then
            case I is
               when 1 =>
                  Temperature_Topic.Try_Receive (Temp_Sub_1, T (I), Got);
               when 2 =>
                  Temperature_Topic.Try_Receive (Temp_Sub_2, T (I), Got);
               when 3 =>
                  Temperature_Topic.Try_Receive (Temp_Sub_3, T (I), Got);
            end case;
            if Got then
               Have_T (I) := True;
               Last_T (I) := T (I).Temperature;
               Temp_Seq (I) := T (I).Sequence;
            end if;
         end if;
      end loop;
      for I in 1 .. 3 loop
         if not Controls.Paused (I) and then not Controls.Hum_Paused then
            case I is
               when 1 =>
                  Humidity_Topic.Try_Receive (Hum_Sub_1, H (I), Got);
               when 2 =>
                  Humidity_Topic.Try_Receive (Hum_Sub_2, H (I), Got);
               when 3 =>
                  Humidity_Topic.Try_Receive (Hum_Sub_3, H (I), Got);
            end case;
            if Got then
               Have_H (I) := True;
               Last_H (I) := H (I).Humidity;
               Hum_Seq (I) := H (I).Sequence;
            end if;
         end if;
      end loop;
      loop
         Command_Topic.Try_Receive (Cmd_Sub, C, Got);
         exit when not Got;
         if C.Kind = Stop and then C.Target = 0 then
            Shutdown := True;
         end if;
      end loop;
      Draw;
      delay 0.1;
   end loop;

   Stopping := True;
   abort Keyboard;
   Cmd_In.Stop;
   delay 0.2;
   Beacon.Transport.UDP.Close (Temp_Net);
   Beacon.Transport.UDP.Close (Hum_Net);
   Beacon.Transport.UDP.Close (Cmd_Net);
   Put_Line ("RELIABLE LCD: stopped");
end LCD_Reliable;
