MODULE PlsLog; (* The log: one line a message, "HH:MM:SS message" *)

(* Ported from pocls/server.py at fdb3ce5 (Server.log). The file is
   opened to append; with none, nothing is logged. *)

IMPORT Ropes, Platform, UnixFiles, UnixErrors;

VAR fd: LONGINT; open: BOOLEAN;

PROCEDURE Open*(path: ARRAY OF CHAR): BOOLEAN;
VAR err: UnixErrors.Error;
BEGIN
  open := UnixFiles.OpenWrite(path, {UnixFiles.create, UnixFiles.append}, 438, fd, err);
  RETURN open
END Open;

PROCEDURE Close*;
BEGIN IF open THEN UnixFiles.Close(fd); open := FALSE END
END Close;

PROCEDURE WriteAll*(fd: LONGINT; r: Ropes.Rope);
(* r's bytes to fd, all of them unless writing fails *)
VAR c: Ropes.Chars; pos, len, n: LONGINT; err: UnixErrors.Error;
BEGIN
  len := Ropes.Length(r);
  IF len = 0 THEN RETURN END;
  c := Ropes.ToChars(r); pos := 0;
  WHILE (pos < len) & UnixFiles.Write(fd, c^, pos, len - pos, n, err) & (n > 0) DO INC(pos, n) END
END WriteAll;

PROCEDURE Two(VAR b: Ropes.Builder; n: LONGINT);
BEGIN Ropes.PutChar(b, CHR(ORD("0") + n DIV 10)); Ropes.PutChar(b, CHR(ORD("0") + n MOD 10))
END Two;

PROCEDURE Log*(message: Ropes.Rope);
VAR b: Ropes.Builder; t, d: LONGINT;
BEGIN
  IF ~open THEN RETURN END;
  Platform.GetClock(t, d);
  Ropes.StartBuilder(b);
  Two(b, t DIV 4096 MOD 32); Ropes.PutChar(b, ":");
  Two(b, t DIV 64 MOD 64); Ropes.PutChar(b, ":");
  Two(b, t MOD 64); Ropes.PutChar(b, " ");
  Ropes.PutRope(b, message); Ropes.PutChar(b, 0AX);
  WriteAll(fd, Ropes.Built(b))
END Log;

PROCEDURE LogString*(message: ARRAY OF CHAR);
BEGIN Log(Ropes.FromString(message))
END LogString;

PROCEDURE Seconds*(ns: HUGEINT): Ropes.Rope;
(* "%.2f" of ns in seconds *)
VAR cs: HUGEINT; r: Ropes.Rope;
BEGIN
  cs := (ns + 5000000) DIV 10000000;
  r := Ropes.AppendChar(Ropes.FromInt(cs DIV 100), ".");
  r := Ropes.AppendChar(r, CHR(ORD("0") + SHORT(cs MOD 100 DIV 10)));
  RETURN Ropes.AppendChar(r, CHR(ORD("0") + SHORT(cs MOD 10)))
END Seconds;

BEGIN open := FALSE
END PlsLog.
