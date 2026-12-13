MODULE PlsRpc; (* JSON-RPC messages on fds 0 and 1, framed as LSP frames them *)

(* Ported from pocls/rpc.py at fdb3ce5: a "Content-Length: N" header, a
   blank line, N bytes of JSON. Unlike rpc.py, a header with a length
   that is not a number, or a body that is not JSON, is logged and
   skipped, not fatal.

   With rpc.py in the same commit (E6): poll, and the queue it keeps
   for read_message. *)

IMPORT Ropes, Json, UnixFiles, UnixErrors, PlsLog;

CONST
  message* = 0;   (* Read's outcomes: a message came *)
  none* = 1;      (* nothing came in the time given *)
  eof* = 2;       (* the input has ended *)
  BufLen = 65536;

TYPE Values* = POINTER TO ARRAY OF Json.Value;

VAR
  buffer: Ropes.Rope;
  blank: ARRAY 5 OF CHAR;   (* CR LF CR LF *)
  chunk: ARRAY BufLen OF CHAR;
  (* queue[0 .. queued-1]: the messages Poll has read, not yet taken by
     Read (E6) *)
  queue-: Values;
  queued-: LONGINT;

PROCEDURE Length(head: Ropes.Rope; VAR length: LONGINT): BOOLEAN;
(* the Content-Length the header gives; FALSE if none, or not a number *)
VAR lines: Ropes.Pieces; i, colon, next: LONGINT; name, value: Ropes.Rope; found: BOOLEAN;
    n: HUGEINT;
BEGIN
  found := FALSE;
  lines := Ropes.Lines(head);
  FOR i := 0 TO LEN(lines^) - 1 DO
    colon := Ropes.IndexChar(lines[i], ":", 0);
    IF colon >= 0 THEN
      name := Ropes.Trim(Ropes.Substring(lines[i], 0, colon));
      IF Ropes.EqualNoCase(name, Ropes.FromString("content-length")) THEN
        value := Ropes.Trim(Ropes.Substring(lines[i], colon + 1, Ropes.Length(lines[i]) - colon - 1));
        n := Ropes.ParseInt(value, 0, next);
        IF (Ropes.Length(value) > 0) & (next = Ropes.Length(value)) & (n >= 0) THEN
          length := SHORT(n); found := TRUE
        ELSE
          PlsLog.Log(Ropes.Cat(Ropes.FromString("bad Content-Length: "), value)); RETURN FALSE
        END
      END
    END
  END;
  RETURN found
END Length;

PROCEDURE Complete(VAR v: Json.Value): BOOLEAN;
(* the first whole message in the buffer, taken out of it *)
VAR headEnd, length, start: LONGINT; body: Ropes.Rope; err: Json.Error;
BEGIN
  LOOP
    headEnd := Ropes.Find(buffer, blank, 0);
    IF headEnd < 0 THEN RETURN FALSE END;
    start := headEnd + 4;
    IF ~Length(Ropes.Substring(buffer, 0, headEnd), length) THEN   (* not a frame: skip the header *)
      buffer := Ropes.Substring(buffer, start, Ropes.Length(buffer) - start)
    ELSIF Ropes.Length(buffer) < start + length THEN RETURN FALSE
    ELSE
      body := Ropes.Substring(buffer, start, length);
      buffer := Ropes.Substring(buffer, start + length, Ropes.Length(buffer) - start - length);
      IF Json.Parse(body, v, err) THEN RETURN TRUE END;
      PlsLog.Log(Ropes.Cat(Ropes.FromString("not JSON: "), err.msg))
    END
  END
END Complete;

PROCEDURE Poll*;
(* reads, without waiting, the messages that have come in into queue;
   at the end of input, Read says so *)
VAR v: Json.Value; ready: BOOLEAN; n, i: LONGINT; err: UnixErrors.Error;
    more: Values;
BEGIN
  LOOP
    IF Complete(v) THEN
      IF queue = NIL THEN NEW(queue, 8)
      ELSIF queued = LEN(queue^) THEN
        NEW(more, 2 * queued);
        FOR i := 0 TO queued - 1 DO more[i] := queue[i] END;
        queue := more
      END;
      queue[queued] := v; INC(queued)
    ELSIF ~UnixFiles.WaitReadable(0, 0, ready, err) OR ~ready
        OR ~UnixFiles.Read(0, chunk, 0, BufLen, n, err) OR (n = 0) THEN
      EXIT
    ELSE buffer := Ropes.Cat(buffer, Ropes.FromSubchars(chunk, 0, n))
    END
  END
END Poll;

PROCEDURE Read*(ms: LONGINT; VAR v: Json.Value): INTEGER;
(* the next message, waiting at most ms milliseconds for more input *)
VAR ready: BOOLEAN; n, i: LONGINT; err: UnixErrors.Error;
BEGIN
  IF queued > 0 THEN
    v := queue[0];
    FOR i := 1 TO queued - 1 DO queue[i - 1] := queue[i] END;
    DEC(queued); queue[queued] := NIL;
    RETURN message
  END;
  LOOP
    IF Complete(v) THEN RETURN message END;
    IF ~UnixFiles.WaitReadable(0, ms, ready, err) THEN RETURN eof END;
    IF ~ready THEN RETURN none END;
    IF ~UnixFiles.Read(0, chunk, 0, BufLen, n, err) OR (n = 0) THEN RETURN eof END;
    buffer := Ropes.Cat(buffer, Ropes.FromSubchars(chunk, 0, n))
  END
END Read;

PROCEDURE Write*(v: Json.Value);
(* the header and the body in one write *)
VAR body: Ropes.Rope; b: Ropes.Builder;
BEGIN
  body := Json.ToRope(v);
  Ropes.StartBuilder(b);
  Ropes.PutString(b, "Content-Length: "); Ropes.PutInt(b, Ropes.Length(body));
  Ropes.PutString(b, blank); Ropes.PutRope(b, body);
  PlsLog.WriteAll(1, Ropes.Built(b))
END Write;

BEGIN
  buffer := NIL; queue := NIL; queued := 0;
  blank[0] := 0DX; blank[1] := 0AX; blank[2] := 0DX; blank[3] := 0AX; blank[4] := 0X
END PlsRpc.
