MODULE Poclso; (* poclso: a language server for Oberon-2 that uses poc *)

(* Ported from pocls/server.py at fdb3ce5 (main). The command line is
   pocls's: --stdio (the default), --log FILE, --version. SIGINT and
   SIGTERM end it as exit does, so the scratch directory is removed;
   SIGHUP, which pocls also catches, is not caught (StopRequests has
   none): a server killed by it leaves its scratch directory for the
   next one to remove. Unlike pocls, it logs its heap at the end:
   "heap N MB, live M MB, K collections", the heap being every chunk the
   garbage collector took (it never gives one back), so the most it
   used, and live what the last collection found reachable. *)

IMPORT ArgParser, GarbageCollectedHeap, Out, Platform, Ropes, StopRequests, PlsLog, PlsServer;

VAR
  parser: ArgParser.Parser;
  status: INTEGER;

PROCEDURE LogHeap;
VAR b: Ropes.Builder;
BEGIN
  Ropes.StartBuilder(b);
  Ropes.PutString(b, "heap "); Ropes.PutInt(b, GarbageCollectedHeap.HeapBytes() DIV 1000000);
  Ropes.PutString(b, " MB, live "); Ropes.PutInt(b, GarbageCollectedHeap.LiveBytes() DIV 1000000);
  Ropes.PutString(b, " MB, "); Ropes.PutInt(b, GarbageCollectedHeap.CollectionCount());
  Ropes.PutString(b, " collections");
  PlsLog.Log(Ropes.Built(b))
END LogHeap;

PROCEDURE DoStdio(): BOOLEAN;
BEGIN RETURN TRUE
END DoStdio;

PROCEDURE DoLog(VAR file: ARRAY OF CHAR): BOOLEAN;
BEGIN
  IF ~PlsLog.Open(file) THEN
    Out.String("poclso: cannot open "); Out.String(file); Out.Ln;
    Platform.Exit(ArgParser.UsageErrorStatus)
  END;
  RETURN TRUE
END DoLog;

PROCEDURE DoVersion(): BOOLEAN;
BEGIN
  Out.String("poclso "); Out.String(PlsServer.Version); Out.Ln;
  Platform.Exit(0);
  RETURN FALSE
END DoVersion;

PROCEDURE DoHelp(): BOOLEAN;
BEGIN parser.Usage; Platform.Exit(0); RETURN FALSE
END DoHelp;

PROCEDURE DoArgument(i: INTEGER; VAR arg: ARRAY OF CHAR): BOOLEAN;
BEGIN
  Out.String("poclso: unexpected argument: "); Out.String(arg); Out.Ln;
  Platform.Exit(ArgParser.UsageErrorStatus);
  RETURN FALSE
END DoArgument;

BEGIN
  parser := ArgParser.NewParser("poclso [--stdio] [--log FILE]: a language server for Oberon-2 that uses poc",
                                DoArgument);
  parser.AddOption(ArgParser.MakeOption(0X, "stdio", "talk on standard input and output (the default)", DoStdio));
  parser.AddOption(ArgParser.MakeStringOption(0X, "log", "write a log to FILE", DoLog));
  parser.AddOption(ArgParser.MakeOption(0X, "version", "print the version and exit", DoVersion));
  parser.AddOption(ArgParser.MakeOption("h", "help", "print this and exit", DoHelp));
  parser.ParseArguments(1);
  StopRequests.Catch;
  status := PlsServer.Run();
  PlsServer.Close;
  LogHeap;
  PlsLog.Close;
  Platform.Exit(status)
END Poclso.
