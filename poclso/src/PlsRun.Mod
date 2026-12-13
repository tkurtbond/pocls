MODULE PlsRun; (* Running a program and taking what it writes *)

(* Ported from pocls/poc.py at fdb3ce5: subprocess.run(command, cwd=...,
   capture_output=True, timeout=...), as Project._run uses it. Standard
   input is /dev/null; standard output and error are read together, with
   UnixFiles.WaitAny, into ropes. A program still running at the time
   limit is killed. A stop request (SIGINT, SIGTERM) seen while waiting
   kills it too, so that the server can exit. *)

IMPORT Ropes, UnixFiles, UnixErrors, UnixProcesses, StopRequests, Clocks;

CONST
  (* Result.outcome *)
  ended* = 0;      (* the program ran and exited, or was ended by a signal *)
  notFound* = 1;   (* it could not be started *)
  timedOut* = 2;   (* it ran past the time limit and was killed *)
  stopped* = 3;    (* the server was asked to stop while it ran *)
  failed* = 4;     (* something else went wrong; error says what *)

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

VAR buf: ARRAY BufLen OF CHAR;

PROCEDURE Drain(fd: LONGINT; VAR into: Rope; VAR open: BOOLEAN);
(* Reads what fd has now; open FALSE at its end *)
VAR n: LONGINT; err: UnixErrors.Error;
BEGIN
  IF UnixFiles.Read(fd, buf, 0, BufLen, n, err) & (n > 0) THEN
    into := Ropes.Cat(into, Ropes.FromSubchars(buf, 0, n))
  ELSE open := FALSE
  END
END Drain;

PROCEDURE Run*(args: Ropes.Pieces; nargs: LONGINT; dir: Rope; timeoutMs: LONGINT; VAR r: Result);
(* Runs args[0] (looked for on PATH if it has no "/") with args[1..nargs-1]
   in the directory dir (NIL: this one), for at most timeoutMs ms. *)
VAR cmd: UnixProcesses.Command; p: UnixProcesses.Process; err: UnixErrors.Error;
    c: Ropes.Chars; i, n, count, left: LONGINT; fds: ARRAY 2 OF LONGINT;
    ready: ARRAY 2 OF BOOLEAN; outOpen, errOpen, ok, done: BOOLEAN;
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
  outOpen := TRUE; errOpen := TRUE;
  WHILE (outOpen OR errOpen) & (r.outcome = ended) DO
    n := 0;
    IF outOpen THEN fds[n] := p.out; INC(n) END;
    IF errOpen THEN fds[n] := p.err; INC(n) END;
    left := timeoutMs - SHORT((Clocks.Monotonic() - start) DIV 1000000);
    IF left <= 0 THEN r.outcome := timedOut
    ELSIF StopRequests.Latest() # StopRequests.none THEN r.outcome := stopped
    ELSE
      IF left > Slice THEN left := Slice END;
      ok := UnixFiles.WaitAny(fds, n, left, ready, count, err);
      IF ~ok THEN r.outcome := failed; r.error := Ropes.FromString(err.text)
      ELSIF count > 0 THEN
        i := 0;
        IF outOpen THEN
          IF ready[i] THEN Drain(p.out, r.out, outOpen) END; INC(i)
        END;
        IF errOpen & ready[i] THEN Drain(p.err, r.err, errOpen) END
      END
    END
  END;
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
    ELSIF StopRequests.Latest() # StopRequests.none THEN r.outcome := stopped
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

END PlsRun.
