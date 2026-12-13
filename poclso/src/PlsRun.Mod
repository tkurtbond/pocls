MODULE PlsRun; (* Running a program and taking what it writes *)

(* Ported from pocls/poc.py at fdb3ce5: subprocess.run(command, cwd=...,
   capture_output=True, timeout=...), as Project._run uses it. Standard
   input is /dev/null; standard output and error are read together, with
   UnixFiles.WaitAny, into ropes. A program still running at the time
   limit is killed. A stop request (SIGINT, SIGTERM, SIGHUP: PlsStop)
   seen while waiting kills it too, so that the server can exit.

   With poc.py in the same commit (E6): _run_cancellable's watch on the
   client's input, here watch and Cancel: whenever watch can be read,
   Cancel is asked whether to stop, and if it says so the program is
   killed.
   D4.9, not in pocls: Cancel is asked also while a program runs that
   may not be stopped (stoppable FALSE), so that the server can answer
   the requests it can while it waits; what it says is then ignored. *)

IMPORT Ropes, UnixFiles, UnixErrors, UnixProcesses, PlsStop, Clocks;

CONST
  (* Result.outcome *)
  ended* = 0;      (* the program ran and exited, or was ended by a signal *)
  notFound* = 1;   (* it could not be started *)
  timedOut* = 2;   (* it ran past the time limit and was killed *)
  stopped* = 3;    (* the server was asked to stop while it ran *)
  failed* = 4;     (* something else went wrong; error says what *)
  cancelled* = 5;  (* Cancel said to stop, and it was killed (E6) *)

  Slice = 200;     (* ms: how long one wait lasts, between stop checks *)
  BufLen = 65536;

TYPE
  Rope = Ropes.Rope;
  Result* = RECORD
    outcome*: INTEGER;
    status*: INTEGER;      (* the exit status, when it exited; else -1 *)
    out*, err*: Rope;      (* what it wrote on standard output and error *)
    error*: Rope           (* for notFound and failed *)
  END;

  CancelProc* = PROCEDURE (): BOOLEAN;

VAR
  outBuf, errBuf: Ropes.Chars;  (* Run's, kept from one run to the next *)
  (* while watch is not -1, Run asks Cancel whether to stop whenever
     watch can be read (E6) *)
  watch*: LONGINT;
  Cancel*: CancelProc;
  stoppable*: BOOLEAN;   (* whether Cancel may stop the program (D4.9) *)

PROCEDURE Drain(fd: LONGINT; VAR b: Ropes.Chars; VAR len: LONGINT; VAR open: BOOLEAN);
(* Reads what fd has now into b[len ..]; open FALSE at its end.  Unlike
   pocls's, into a buffer, one rope made of it at the end, not one for
   each read (E9) *)
VAR n, i: LONGINT; err: UnixErrors.Error; more: Ropes.Chars;
BEGIN
  IF b = NIL THEN NEW(b, 2 * BufLen) END;
  IF LEN(b^) - len < BufLen THEN
    NEW(more, 2 * LEN(b^));
    FOR i := 0 TO len - 1 DO more[i] := b[i] END;
    b := more
  END;
  IF UnixFiles.Read(fd, b^, len, BufLen, n, err) & (n > 0) THEN INC(len, n)
  ELSE open := FALSE
  END
END Drain;

PROCEDURE Taken(VAR b: Ropes.Chars; len: LONGINT): Rope;
(* b[0 .. len-1] as a rope, NIL if empty; b dropped if it grew large *)
VAR r: Rope;
BEGIN
  r := NIL;
  IF len > 0 THEN r := Ropes.FromSubchars(b^, 0, len) END;
  IF (b # NIL) & (LEN(b^) > 4 * BufLen * 16) THEN b := NIL END;  (* not 4 MB kept *)
  RETURN r
END Taken;

PROCEDURE Run*(args: Ropes.Pieces; nargs: LONGINT; dir: Rope; timeoutMs: LONGINT; VAR r: Result);
(* Runs args[0] (looked for on PATH if it has no "/") with args[1..nargs-1]
   in the directory dir (NIL: this one), for at most timeoutMs ms. *)
VAR cmd: UnixProcesses.Command; p: UnixProcesses.Process; err: UnixErrors.Error;
    c: Ropes.Chars; i, n, count, left, outLen, errLen: LONGINT; fds: ARRAY 3 OF LONGINT;
    ready: ARRAY 3 OF BOOLEAN; outOpen, errOpen, ok, done: BOOLEAN;
    start, pause: HUGEINT;
BEGIN
  r.outcome := ended; r.status := -1; r.out := NIL; r.err := NIL; r.error := NIL;
  c := Ropes.ToChars(args[0]);
  cmd := UnixProcesses.NewCommand(c^);
  FOR i := 1 TO nargs - 1 DO c := Ropes.ToChars(args[i]); UnixProcesses.Add(cmd, c^) END;
  UnixProcesses.SetInput(cmd, UnixProcesses.null);
  UnixProcesses.SetOutput(cmd, UnixProcesses.pipe);
  UnixProcesses.SetError(cmd, UnixProcesses.pipe);
  IF dir # NIL THEN c := Ropes.ToChars(dir); UnixProcesses.SetDirectory(cmd, c^) END;
  IF ~UnixProcesses.Start(cmd, p, err) THEN
    IF err.code = UnixErrors.ENOENT THEN r.outcome := notFound ELSE r.outcome := failed END;
    r.error := Ropes.FromString(err.text);
    RETURN
  END;
  start := Clocks.Monotonic();
  outOpen := TRUE; errOpen := TRUE; outLen := 0; errLen := 0;
  WHILE (outOpen OR errOpen) & (r.outcome = ended) DO
    n := 0;
    IF outOpen THEN fds[n] := p.out; INC(n) END;
    IF errOpen THEN fds[n] := p.err; INC(n) END;
    IF (watch # -1) & (Cancel # NIL) THEN fds[n] := watch; INC(n) END;
    left := timeoutMs - SHORT((Clocks.Monotonic() - start) DIV 1000000);
    IF left <= 0 THEN r.outcome := timedOut
    ELSIF PlsStop.Requested() THEN r.outcome := stopped
    ELSE
      IF left > Slice THEN left := Slice END;
      ok := UnixFiles.WaitAny(fds, n, left, ready, count, err);
      IF ~ok THEN r.outcome := failed; r.error := Ropes.FromString(err.text)
      ELSIF count > 0 THEN
        i := 0;
        IF outOpen THEN
          IF ready[i] THEN Drain(p.out, outBuf, outLen, outOpen) END; INC(i)
        END;
        IF errOpen THEN
          IF ready[i] THEN Drain(p.err, errBuf, errLen, errOpen) END; INC(i)
        END;
        IF (i < n) & ready[i] & Cancel() & stoppable THEN r.outcome := cancelled END
      END
    END
  END;
  r.out := Taken(outBuf, outLen); r.err := Taken(errBuf, errLen);
  (* Both pipes are at their end: the program has exited, or soon will,
     unless it closed them itself.  It is seldom reaped yet, so the
     pause between polls starts at 0.1 ms and doubles up to 5 ms: a
     fixed 5 ms cost every run of poc that much, 2 s in indexing
     pofltk's 436 modules (E8). *)
  done := FALSE; pause := 100000;
  WHILE (r.outcome = ended) & ~done DO
    IF ~UnixProcesses.Poll(p, done, err) THEN r.outcome := failed; r.error := Ropes.FromString(err.text)
    ELSIF done THEN (* waited for *)
    ELSIF Clocks.Monotonic() - start >= timeoutMs * 1000000 THEN r.outcome := timedOut
    ELSIF PlsStop.Requested() THEN r.outcome := stopped
    ELSE Clocks.Sleep(pause); IF pause < 5000000 THEN pause := pause * 2 END
    END
  END;
  UnixProcesses.Close(p);
  IF ~done THEN
    ok := UnixProcesses.Signal(p, UnixProcesses.kill, err);
    done := UnixProcesses.Wait(p, err)
  END;
  IF (r.outcome = ended) & p.exited THEN r.status := p.status END
END Run;

BEGIN
  watch := -1; Cancel := NIL; stoppable := FALSE
END PlsRun.
