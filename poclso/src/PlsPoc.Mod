MODULE PlsPoc; (* Running poc: its messages, the interfaces, the checks *)

(* Ported from pocls/poc.py at fdb3ce5: parse_output, Settings, Result,
   _remove_stale_scratch, _hash, and of Project what a check needs:
   _configure, close, the search path, text_of, locate, _run,
   _scratch_copy, _collect, _write_interfaces, _sym_of, forget_check,
   _dependency_key, _emit and check.

   Not yet (D4.5 and later): libraries (library_of: a library's module
   is looked for as any other, is not found, and its interface counts
   as missing), modules.json and the poc stamp (what was written is
   remembered only while the server runs), -index, show_module and the
   rest. Texts are bytes, never decoded. *)

IMPORT Ropes, RopeTables, Platform, UnixProcesses,
  PlsSha256, PlsPaths, PlsFiles, PlsRun, PlsScanner, PlsPositions;

TYPE
  Rope = Ropes.Rope;

  Note* = POINTER TO NoteDesc;
  NoteDesc* = RECORD
    file*: Rope;
    line*, column*: LONGINT;      (* 1-based, poc's; 0, 0 for no place *)
    message*: Rope;
    next*: Note
  END;

  Diagnostic* = POINTER TO DiagnosticDesc;
  DiagnosticDesc* = RECORD
    file*: Rope;
    line*, column*: LONGINT;
    severity*: Rope;              (* "error", "warning", "note" *)
    message*: Rope;
    notes*, lastNote: Note;
    next*: Diagnostic
  END;

  (* the diagnostics about one file *)
  FileDiagnostics* = POINTER TO FileDiagnosticsDesc;
  FileDiagnosticsDesc* = RECORD
    path*: Rope;
    first*, last: Diagnostic;
    next*: FileDiagnostics
  END;

  Result* = RECORD
    files*, lastFile: FileDiagnostics;  (* in the order first met *)
    emitted*: Ropes.PieceList;         (* whose interface was written, or tried *)
    failure*: Rope;                    (* poc could not be run; NIL if it could *)
    unchanged*: BOOLEAN                (* nothing the check reads has changed *)
  END;

  Settings* = RECORD
    poc*: Rope;
    importPath*: Ropes.PieceList;      (* absolute *)
    arguments*: Ropes.PieceList;
    timeoutMs*: LONGINT;
    strict*: BOOLEAN
  END;

  TextEntry = POINTER TO RECORD (RopeTables.EntryDesc) text: Rope END;
  ModuleState = POINTER TO RECORD (RopeTables.EntryDesc)
    dependencies: Rope; ok: BOOLEAN; sym: Rope
  END;
  KeyEntry = POINTER TO RECORD (RopeTables.EntryDesc) value: Rope END;

  Project* = POINTER TO ProjectDesc;
  ProjectDesc* = RECORD
    root*: Rope;                       (* NIL if none *)
    settings*: Settings;
    cacheRoot*, base*, symDir*, scratch*, emptyDir*: Rope;
    openTexts: RopeTables.Table;       (* absolute path -> editor text *)
    modules: RopeTables.Table;         (* path -> ModuleState *)
    checked: RopeTables.Table          (* path -> what its last check read *)
  END;

  Hasher = RECORD s: PlsSha256.State END;

CONST
  Mark* = "(* pocls: ";   (* INTERFACE_MARK: pocls never checks a text that starts with it *)

(* -- poc's messages *)

PROCEDURE IsDigit(c: CHAR): BOOLEAN;
BEGIN RETURN (c >= "0") & (c <= "9")
END IsDigit;

PROCEDURE Digits(r: Rope; i: LONGINT; VAR n: LONGINT): LONGINT;
(* the end of the digits at i (i itself if there are none), their value in n *)
VAR len: LONGINT; c: CHAR;
BEGIN
  len := Ropes.Length(r); n := 0;
  WHILE i < len DO
    c := Ropes.Fetch(r, i);
    IF ~IsDigit(c) THEN RETURN i END;
    n := n * 10 + ORD(c) - ORD("0"); INC(i)
  END;
  RETURN i
END Digits;

PROCEDURE Severity(r: Rope; i: LONGINT; VAR sev, msg: Rope): BOOLEAN;
(* at i, "error: ", "warning: " or "note: ", then the message *)
VAR len: LONGINT;
BEGIN
  IF Ropes.MatchAt(r, i, "error: ") THEN len := 5
  ELSIF Ropes.MatchAt(r, i, "warning: ") THEN len := 7
  ELSIF Ropes.MatchAt(r, i, "note: ") THEN len := 4
  ELSE RETURN FALSE
  END;
  sev := Ropes.Substring(r, i, len);
  msg := Ropes.Substring(r, i + len + 2, Ropes.Length(r) - (i + len + 2));
  RETURN TRUE
END Severity;

PROCEDURE Positioned(r: Rope; VAR file: Rope; VAR line, col: LONGINT; VAR sev, msg: Rope): BOOLEAN;
(* ^(.+?):(\d+):(\d+): (error|warning|note): (. * )$, as poc.py writes it *)
VAR i, j, k: LONGINT;
BEGIN
  i := Ropes.IndexChar(r, ":", 1);
  WHILE i >= 0 DO
    j := Digits(r, i + 1, line);
    IF (j > i + 1) & Ropes.MatchAt(r, j, ":") THEN
      k := Digits(r, j + 1, col);
      IF (k > j + 1) & Ropes.MatchAt(r, k, ": ") & Severity(r, k + 2, sev, msg) THEN
        file := Ropes.Substring(r, 0, i); RETURN TRUE
      END
    END;
    i := Ropes.IndexChar(r, ":", i + 1)
  END;
  RETURN FALSE
END Positioned;

PROCEDURE Unpositioned(r: Rope; VAR file: Rope; VAR sev, msg: Rope): BOOLEAN;
(* ^(.+?): (error|warning|note): (. * )$, as poc.py writes it *)
VAR i: LONGINT;
BEGIN
  i := Ropes.IndexChar(r, ":", 1);
  WHILE i >= 0 DO
    IF Ropes.MatchAt(r, i, ": ") & Severity(r, i + 2, sev, msg) THEN
      file := Ropes.Substring(r, 0, i); RETURN TRUE
    END;
    i := Ropes.IndexChar(r, ":", i + 1)
  END;
  RETURN FALSE
END Unpositioned;

PROCEDURE ParseOutput*(text: Rope): Diagnostic;
(* poc's messages in text (its standard error), as a list, notes
   attached to the error before them. Other lines ("2 error(s)",
   "poc: reading ...") are left out. *)
VAR lines: Ropes.Pieces; i, line, col: LONGINT; file, sev, msg: Rope;
    first, last, d: Diagnostic; n: Note;
BEGIN
  first := NIL; last := NIL;
  lines := PlsPositions.SplitLines(text);
  FOR i := 0 TO LEN(lines^) - 1 DO
    IF ~Positioned(lines[i], file, line, col, sev, msg) THEN
      line := 0; col := 0;
      IF ~Unpositioned(lines[i], file, sev, msg) OR Ropes.EqualString(file, "poc") THEN
        file := NIL
      END
    END;
    IF file # NIL THEN
      IF Ropes.EqualString(sev, "note") & (last # NIL) THEN
        NEW(n); n.file := file; n.line := line; n.column := col; n.message := msg;
        IF last.lastNote = NIL THEN last.notes := n ELSE last.lastNote.next := n END;
        last.lastNote := n
      ELSE
        NEW(d); d.file := file; d.line := line; d.column := col;
        d.severity := sev; d.message := msg;
        IF last = NIL THEN first := d ELSE last.next := d END;
        last := d
      END
    END
  END;
  RETURN first
END ParseOutput;

(* -- results *)

PROCEDURE InitResult*(VAR r: Result);
BEGIN
  r.files := NIL; r.lastFile := NIL; Ropes.ClearList(r.emitted);
  r.failure := NIL; r.unchanged := FALSE
END InitResult;

PROCEDURE FilesOf*(VAR r: Result; path: Rope): FileDiagnostics;
(* result.diagnostics.setdefault(path, []) *)
VAR f: FileDiagnostics;
BEGIN
  f := r.files;
  WHILE (f # NIL) & ~Ropes.Equal(f.path, path) DO f := f.next END;
  IF f = NIL THEN
    NEW(f); f.path := path;
    IF r.lastFile = NIL THEN r.files := f ELSE r.lastFile.next := f END;
    r.lastFile := f
  END;
  RETURN f
END FilesOf;

PROCEDURE Add(f: FileDiagnostics; d: Diagnostic);
BEGIN
  d.next := NIL;
  IF f.last = NIL THEN f.first := d ELSE f.last.next := d END;
  f.last := d
END Add;

(* -- hashing *)

PROCEDURE StartHash(VAR h: Hasher);
BEGIN PlsSha256.Init(h.s)
END StartHash;

PROCEDURE Part(VAR h: Hasher; r: Rope);
BEGIN PlsSha256.WriteRope(h.s, r); PlsSha256.WriteChar(h.s, 0X)
END Part;

PROCEDURE PartString(VAR h: Hasher; s: ARRAY OF CHAR);
BEGIN PlsSha256.WriteString(h.s, s); PlsSha256.WriteChar(h.s, 0X)
END PartString;

PROCEDURE HashOf(r: Rope): Rope;
VAR h: Hasher;
BEGIN StartHash(h); Part(h, r); RETURN PlsSha256.Hex(h.s)
END HashOf;

(* -- the project *)

PROCEDURE RemoveStaleScratch(cacheRoot: Rope);
(* Removes the scratch directories, under any of the cache's keys, of
   servers that are gone (killed before they could remove their own). *)
VAR bases, names: Ropes.PieceList; i, j, k, pid: LONGINT; dir, name: Rope;
BEGIN
  IF ~PlsFiles.List(cacheRoot, bases) THEN RETURN END;
  FOR i := 0 TO bases.n - 1 DO
    dir := PlsPaths.Join(cacheRoot, bases.items[i]);
    IF PlsFiles.List(dir, names) THEN
      FOR j := 0 TO names.n - 1 DO
        name := names.items[j];
        IF Ropes.HasPrefix(name, "scratch-") & (Ropes.Length(name) > 8) THEN
          k := Digits(name, 8, pid);
          IF (k = Ropes.Length(name)) & (pid # Platform.PID)
              & ~UnixProcesses.Alive(pid) THEN
            PlsFiles.RemoveTree(PlsPaths.Join(dir, name))
          END
        END
      END
    END
  END
END RemoveStaleScratch;

PROCEDURE Configure(p: Project);
VAR h: Hasher; i: LONGINT; tag: Rope;
BEGIN
  StartHash(h);
  IF p.root = NIL THEN PartString(h, "") ELSE Part(h, p.root) END;
  Part(h, p.settings.poc);
  FOR i := 0 TO p.settings.arguments.n - 1 DO Part(h, p.settings.arguments.items[i]) END;
  tag := Ropes.Substring(PlsSha256.Hex(h.s), 0, 16);
  p.base := PlsPaths.Join(p.cacheRoot, tag);
  p.symDir := PlsPaths.JoinString(p.base, "sym");
  p.scratch := PlsPaths.Join(p.base,
    Ropes.Cat(Ropes.FromString("scratch-"), Ropes.FromInt(Platform.PID)));
  p.emptyDir := PlsPaths.JoinString(p.scratch, "empty");
  RemoveStaleScratch(p.cacheRoot);
  IF PlsFiles.MakeDirs(p.symDir) & PlsFiles.MakeDirs(p.emptyDir) THEN END;
  p.modules := RopeTables.New(NIL);
  p.checked := RopeTables.New(NIL)
END Configure;

PROCEDURE NewProject*(root, cacheRoot: Rope; VAR settings: Settings): Project;
VAR p: Project;
BEGIN
  NEW(p); p.root := root; p.cacheRoot := cacheRoot; p.settings := settings;
  p.openTexts := RopeTables.New(NIL);
  Configure(p);
  RETURN p
END NewProject;

PROCEDURE Close*(p: Project);
BEGIN PlsFiles.RemoveTree(p.scratch)
END Close;

PROCEDURE Reconfigure*(p: Project; VAR settings: Settings);
BEGIN Close(p); p.settings := settings; Configure(p)
END Reconfigure;

PROCEDURE SetOpenText*(p: Project; path, text: Rope);
VAR e: TextEntry;
BEGIN NEW(e); e.text := text; RopeTables.Put(p.openTexts, path, e)
END SetOpenText;

PROCEDURE ForgetOpenText*(p: Project; path: Rope);
BEGIN IF RopeTables.Delete(p.openTexts, path) THEN END
END ForgetOpenText;

PROCEDURE ClearOpenTexts*(p: Project);
BEGIN RopeTables.Clear(p.openTexts)
END ClearOpenTexts;

PROCEDURE EnvImportPath(VAR l: Ropes.PieceList);
VAR env: Rope; parts: Ropes.Pieces; i: LONGINT;
BEGIN
  Ropes.ClearList(l);
  env := PlsPaths.Getenv("POC_IMPORT_PATH");
  IF env # NIL THEN
    parts := Ropes.SplitArray(env, ":");
    FOR i := 0 TO LEN(parts^) - 1 DO
      IF Ropes.Length(parts[i]) > 0 THEN Ropes.AppendPiece(l, parts[i]) END
    END
  END
END EnvImportPath;

PROCEDURE SearchDirs(p: Project; fromDir: Rope; VAR l: Ropes.PieceList);
(* the importing module's directory, then the import path *)
VAR env: Ropes.PieceList; i: LONGINT;
BEGIN
  Ropes.ClearList(l);
  IF fromDir # NIL THEN Ropes.AppendPiece(l, fromDir) END;
  EnvImportPath(env);
  FOR i := 0 TO env.n - 1 DO Ropes.AppendPiece(l, env.items[i]) END;
  FOR i := 0 TO p.settings.importPath.n - 1 DO Ropes.AppendPiece(l, p.settings.importPath.items[i]) END
END SearchDirs;

PROCEDURE TextOf*(p: Project; path: Rope): Rope;
(* the editor's text if it is open, else the file's; NIL if neither *)
VAR e: RopeTables.Entry; text: Rope;
BEGIN
  e := RopeTables.Find(p.openTexts, path);
  IF e # NIL THEN
    text := e(TextEntry).text;
    IF text = NIL THEN text := Ropes.FromString("") END;
    RETURN text
  END;
  IF PlsFiles.Read(path, text) THEN
    IF text = NIL THEN text := Ropes.FromString("") END;
    RETURN text
  END;
  RETURN NIL
END TextOf;

PROCEDURE Locate*(p: Project; module, fromDir: Rope): Rope;
(* the source of module, an open one first; NIL if none *)
VAR dirs, candidates: Ropes.PieceList; i: LONGINT;
BEGIN
  SearchDirs(p, fromDir, dirs);
  Ropes.ClearList(candidates);
  FOR i := 0 TO dirs.n - 1 DO
    Ropes.AppendPiece(candidates, PlsPaths.Abspath(PlsPaths.Join(dirs.items[i], Ropes.AppendString(module, ".Mod"))));
    Ropes.AppendPiece(candidates, PlsPaths.Abspath(PlsPaths.Join(dirs.items[i], Ropes.AppendString(module, ".mod"))))
  END;
  FOR i := 0 TO candidates.n - 1 DO
    IF RopeTables.Find(p.openTexts, candidates.items[i]) # NIL THEN RETURN candidates.items[i] END
  END;
  FOR i := 0 TO candidates.n - 1 DO
    IF PlsFiles.IsFile(candidates.items[i]) THEN RETURN candidates.items[i] END
  END;
  RETURN NIL
END Locate;

PROCEDURE Seconds(ms: LONGINT): Rope;
(* %g of ms / 1000 for the time limits one gives *)
VAR r: Rope; frac: LONGINT;
BEGIN
  r := Ropes.FromInt(ms DIV 1000); frac := ms MOD 1000;
  IF frac # 0 THEN
    r := Ropes.AppendChar(r, ".");
    r := Ropes.AppendChar(r, CHR(ORD("0") + frac DIV 100)); frac := frac MOD 100;
    IF frac # 0 THEN
      r := Ropes.AppendChar(r, CHR(ORD("0") + frac DIV 10)); frac := frac MOD 10;
      IF frac # 0 THEN r := Ropes.AppendChar(r, CHR(ORD("0") + frac)) END
    END
  END;
  RETURN r
END Seconds;

PROCEDURE Run(p: Project; VAR args: Ropes.PieceList; cwd: Rope; VAR run: PlsRun.Result;
              VAR r: Result): BOOLEAN;
(* poc with the settings' arguments, the import path and args, in cwd;
   FALSE, with r.failure, if it could not be run *)
VAR command, env: Ropes.PieceList; i: LONGINT;
BEGIN
  Ropes.ClearList(command);
  Ropes.AppendPiece(command, p.settings.poc);
  FOR i := 0 TO p.settings.arguments.n - 1 DO Ropes.AppendPiece(command, p.settings.arguments.items[i]) END;
  Ropes.AppendPiece(command, Ropes.FromString("-clear-import-path"));
  Ropes.AppendPiece(command, Ropes.FromString("-import-path"));
  Ropes.AppendPiece(command, p.symDir);
  EnvImportPath(env);
  FOR i := 0 TO env.n - 1 DO
    Ropes.AppendPiece(command, Ropes.FromString("-import-path"));
    Ropes.AppendPiece(command, env.items[i])
  END;
  FOR i := 0 TO p.settings.importPath.n - 1 DO
    Ropes.AppendPiece(command, Ropes.FromString("-import-path"));
    Ropes.AppendPiece(command, p.settings.importPath.items[i])
  END;
  FOR i := 0 TO args.n - 1 DO Ropes.AppendPiece(command, args.items[i]) END;
  PlsRun.Run(command.items, command.n, cwd, p.settings.timeoutMs, run);
  CASE run.outcome OF
  | PlsRun.ended: RETURN TRUE
  | PlsRun.notFound: r.failure := Ropes.Cat(Ropes.FromString("poc not found: "), p.settings.poc)
  | PlsRun.timedOut:
      r.failure := Ropes.Cat(Ropes.FromString("poc took longer than "), Seconds(p.settings.timeoutMs));
      r.failure := Ropes.AppendString(r.failure, " s")
  | PlsRun.stopped: r.failure := Ropes.FromString("stopped")
  ELSE
    r.failure := Ropes.Cat(Ropes.FromString("poc could not be run: "), run.error)
  END;
  RETURN FALSE
END Run;

PROCEDURE ScratchCopy(p: Project; path, text: Rope; purpose: ARRAY OF CHAR): Rope;
(* text written under path's own file name in a directory of its own *)
VAR d, copy: Rope;
BEGIN
  d := PlsPaths.Join(PlsPaths.JoinString(p.scratch, purpose), Ropes.Substring(HashOf(path), 0, 16));
  IF PlsFiles.MakeDirs(d) THEN END;
  copy := PlsPaths.Join(d, PlsPaths.Basename(path));
  IF PlsFiles.Write(copy, text) THEN END;
  RETURN copy
END ScratchCopy;

PROCEDURE Real(file, given, copy, path, cwd: Rope): Rope;
(* the absolute path of the file poc names; given and copy (either may
   be NIL) are names of path *)
VAR full: Rope;
BEGIN
  IF ((given # NIL) & Ropes.Equal(file, given)) OR ((copy # NIL) & Ropes.Equal(file, copy)) THEN
    RETURN path
  END;
  full := PlsPaths.Abspath(PlsPaths.Join(cwd, file));
  IF ((given # NIL) & Ropes.Equal(full, given)) OR ((copy # NIL) & Ropes.Equal(full, copy)) THEN
    RETURN path
  END;
  RETURN full
END Real;

PROCEDURE Collect(output: Rope; given, copy, path, cwd: Rope; VAR r: Result);
(* adds poc's messages to r, each under the absolute path of its file *)
VAR d, next: Diagnostic; n: Note;
BEGIN
  d := ParseOutput(output);
  WHILE d # NIL DO
    next := d.next;
    d.file := Real(d.file, given, copy, path, cwd);
    n := d.notes;
    WHILE n # NIL DO n.file := Real(n.file, given, copy, path, cwd); n := n.next END;
    Add(FilesOf(r, d.file), d);
    d := next
  END
END Collect;

PROCEDURE SymOf(p: Project; module, src: Rope): Rope;
(* the interface poc reads for module: the one written when its source
   is found; else the first on poc's import path; else none (the
   cache's, which is not there) *)
VAR cached, given: Rope; dirs: Ropes.PieceList; i: LONGINT;
BEGIN
  cached := PlsPaths.Join(p.symDir, Ropes.AppendString(module, ".sym"));
  IF src # NIL THEN RETURN cached END;
  SearchDirs(p, p.symDir, dirs);
  FOR i := 0 TO dirs.n - 1 DO
    given := PlsPaths.Join(dirs.items[i], Ropes.AppendString(module, ".sym"));
    IF PlsFiles.IsFile(given) THEN RETURN given END
  END;
  RETURN cached
END SymOf;

PROCEDURE ForgetCheck*(p: Project; path: Rope);
(* the next check of path runs poc even if nothing has changed *)
BEGIN IF RopeTables.Delete(p.checked, path) THEN END
END ForgetCheck;

PROCEDURE DependencyKey(p: Project; VAR h: PlsScanner.Header; text: Rope): Rope;
(* text, and the interfaces of what it imports now in the cache *)
VAR s: Hasher; i: LONGINT; sym: Rope;
BEGIN
  StartHash(s); Part(s, text);
  FOR i := 0 TO h.count - 1 DO
    Part(s, h.imports[i].module);
    IF PlsFiles.Read(PlsPaths.Join(p.symDir, Ropes.AppendString(h.imports[i].module, ".sym")), sym) THEN
      Part(s, sym)
    ELSE PartString(s, "")
    END
  END;
  RETURN PlsSha256.Hex(s.s)
END DependencyKey;

PROCEDURE Emit(p: Project; path, text: Rope; VAR r: Result): BOOLEAN;
(* writes path's interface; FALSE if poc could not be run *)
VAR h: PlsScanner.Header; key, sym, given, hash: Rope; e: RopeTables.Entry;
    state: ModuleState; args: Ropes.PieceList; run: PlsRun.Result;
BEGIN
  PlsScanner.ParseHeader(text, h);
  key := DependencyKey(p, h, text);
  IF h.name # NIL THEN sym := PlsPaths.Join(p.symDir, Ropes.AppendString(h.name, ".sym"))
  ELSE sym := NIL
  END;
  e := RopeTables.Find(p.modules, path);
  IF (e # NIL) & Ropes.Equal(e(ModuleState).dependencies, key) THEN
    state := e(ModuleState);
    IF ~state.ok OR (sym = NIL) THEN RETURN TRUE END;
    hash := PlsFiles.Hash(sym);
    IF (hash # NIL) & (state.sym # NIL) & Ropes.Equal(hash, state.sym) THEN RETURN TRUE END
  END;
  IF RopeTables.Find(p.openTexts, path) # NIL THEN given := ScratchCopy(p, path, text, "emit")
  ELSE given := path
  END;
  Ropes.ClearList(args);
  Ropes.AppendPiece(args, Ropes.FromString("-output-dir"));
  Ropes.AppendPiece(args, p.symDir);
  Ropes.AppendPiece(args, Ropes.FromString("-emit-interface"));
  Ropes.AppendPiece(args, given);
  IF ~Run(p, args, p.emptyDir, run, r) THEN RETURN FALSE END;
  IF FilesOf(r, path) # NIL THEN END;
  Collect(run.err, given, NIL, path, p.emptyDir, r);
  Ropes.AppendPiece(r.emitted, path);
  NEW(state); state.dependencies := key; state.ok := run.status = 0; state.sym := NIL;
  IF state.ok & (sym # NIL) THEN state.sym := PlsFiles.Hash(sym) END;
  RopeTables.Put(p.modules, path, state);
  RETURN TRUE
END Emit;

PROCEDURE Member(VAR l: Ropes.PieceList; r: Rope): BOOLEAN;
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO l.n - 1 DO IF Ropes.Equal(l.items[i], r) THEN RETURN TRUE END END;
  RETURN FALSE
END Member;

PROCEDURE WriteInterfaces(p: Project; path, text: Rope; VAR r: Result;
                          VAR chain, done: Ropes.PieceList; read: RopeTables.Table): BOOLEAN;
(* writes the interfaces of the modules path's text imports, those they
   import first; read gets the interface poc will read for each module
   imported, directly or not. FALSE if poc could not be run. *)
VAR h: PlsScanner.Header; i, j: LONGINT; fromDir, src, srcText: Rope; k: KeyEntry;
    sub: Ropes.PieceList;
BEGIN
  PlsScanner.ParseHeader(text, h);
  fromDir := PlsPaths.Dirname(path);
  FOR i := 0 TO h.count - 1 DO
    src := Locate(p, h.imports[i].module, fromDir);
    IF RopeTables.Find(read, h.imports[i].module) = NIL THEN
      NEW(k); k.value := SymOf(p, h.imports[i].module, src);
      RopeTables.Put(read, h.imports[i].module, k)
    END;
    IF (src # NIL) & ~Member(chain, src) & ~Member(done, src) & ~Ropes.Equal(src, path) THEN
      Ropes.AppendPiece(done, src);
      srcText := TextOf(p, src);
      IF srcText # NIL THEN
        Ropes.ClearList(sub);   (* chain + (src,) *)
        FOR j := 0 TO chain.n - 1 DO Ropes.AppendPiece(sub, chain.items[j]) END;
        Ropes.AppendPiece(sub, src);
        IF ~WriteInterfaces(p, src, srcText, r, sub, done, read) THEN RETURN FALSE END;
        IF ~Emit(p, src, srcText, r) THEN RETURN FALSE END
      END
    END
  END;
  RETURN TRUE
END WriteInterfaces;

PROCEDURE Less(a, b: Rope): BOOLEAN;
BEGIN RETURN Ropes.Compare(a, b) < 0
END Less;

PROCEDURE Check*(p: Project; path: Rope; VAR r: Result);
(* checks the module at path (its editor text if it is open), first
   writing the interfaces it needs *)
VAR text, copy, cwd, key, hash, message: Rope; read: RopeTables.Table;
    chain, done, modules, args: Ropes.PieceList; e: RopeTables.Entry; k: KeyEntry;
    s: Hasher; i: LONGINT; run: PlsRun.Result; f: FileDiagnostics; d: Diagnostic;
BEGIN
  InitResult(r);
  text := TextOf(p, path);
  IF text = NIL THEN r.failure := Ropes.Cat(Ropes.FromString("cannot read "), path); RETURN END;
  read := RopeTables.New(NIL);
  Ropes.ClearList(chain); Ropes.AppendPiece(chain, path);
  Ropes.ClearList(done);
  IF ~WriteInterfaces(p, path, text, r, chain, done, read) THEN RETURN END;
  StartHash(s); Part(s, text);
  IF p.settings.strict THEN PartString(s, "True") ELSE PartString(s, "False") END;
  Ropes.ClearList(modules);
  e := RopeTables.First(read);
  WHILE e # NIL DO Ropes.AppendPiece(modules, e.key); e := RopeTables.Next(e) END;
  Ropes.SortList(modules, Less);
  FOR i := 0 TO modules.n - 1 DO
    Part(s, modules.items[i]);
    e := RopeTables.Find(read, modules.items[i]);
    Part(s, e(KeyEntry).value);
    hash := PlsFiles.Hash(e(KeyEntry).value);
    IF hash = NIL THEN PartString(s, "") ELSE Part(s, hash) END
  END;
  key := PlsSha256.Hex(s.s);
  e := RopeTables.Find(p.checked, path);
  IF (e # NIL) & Ropes.Equal(e(KeyEntry).value, key) THEN r.unchanged := TRUE; RETURN END;
  ForgetCheck(p, path);
  copy := ScratchCopy(p, path, text, "check");
  cwd := PlsPaths.Dirname(copy);
  Ropes.ClearList(args);
  IF p.settings.strict THEN Ropes.AppendPiece(args, Ropes.FromString("-strict")) END;
  Ropes.AppendPiece(args, Ropes.FromString("-check"));
  Ropes.AppendPiece(args, PlsPaths.Basename(copy));
  IF ~Run(p, args, cwd, run, r) THEN RETURN END;
  f := FilesOf(r, path);
  Collect(run.err, PlsPaths.Basename(copy), copy, path, cwd, r);
  IF (run.status # 0) & (run.status # 1) & (f.first = NIL) THEN
    message := Ropes.Trim(run.err);
    IF Ropes.Length(message) = 0 THEN
      message := Ropes.Cat(Ropes.FromString("poc exited with status "), Ropes.FromInt(run.status))
    END;
    NEW(d); d.file := path; d.line := 1; d.column := 1; d.severity := Ropes.FromString("error");
    d.message := Ropes.Cat(Ropes.FromString("poc failed: "), message);
    Add(f, d)
  ELSE
    NEW(k); k.value := key; RopeTables.Put(p.checked, path, k)
  END
END Check;

END PlsPoc.
