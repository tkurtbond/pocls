MODULE PlsPoc; (* Running poc: its messages, the interfaces, the checks *)

(* Ported from pocls/poc.py at fdb3ce5: parse_output, Settings, Result,
   _remove_stale_scratch, _hash, and of Project what a check needs:
   _configure, close, the search path, text_of, locate, _run,
   _scratch_copy, _collect, _write_interfaces, _sym_of, forget_check,
   _dependency_key, _emit and check; _poc_stamp, _poc_says,
   _library_dirs, library_of, _is_library_source, source_of, importable,
   and modules.json (_read_modules_file, _load_modules, save_modules),
   written byte for byte as json.dump writes it.

   From poc.py at 8b9110c (D4.6): show_module, interface_file,
   _interface_declarations, interface_names, count_interface,
   summarize_interface, declaration_in_interface and
   declaration_position.

   From poc.py at 8b9110c (D4.7): _has_index, the -index of check and
   the indexes it keeps, index_of, sources, module_key, users_of and
   index_for. A module's key, which module_key gives and users_of
   takes, is its source's absolute path, or "library:M" or "none:M":
   a path starts with "/", so the three cannot be confused.

   With poc.py in the same commit (E5): Settings.workspace,
   _workspace_dirs, _library_modules, _own_libraries, _leave_out, and
   _library_dirs's library path leaving out the workspace's own
   libraries (its links made with ln -s, there being no symlink in
   UnixFiles).

   With poc.py in the same commit (E6): Cancelled, Result.cancelled,
   Project.cancel and cancel_fd (here cancel and cancelFd), asked
   before each interface written and, through PlsRun, while poc -check
   runs; and imported_sources.

   With poc.py in the same commit (B9): _drop_stale, which removes the
   cache's interface of a module whose recorded source is gone.

   D4.9, not in pocls: Project.readOnly and wanted, for the requests the
   server answers while poc runs; and cancel asked while any run of poc
   waits, stopping only a check's.

   Texts are bytes, never decoded. *)

IMPORT Ropes, RopeTables, Platform, UnixProcesses, Json, Utf8,
  PlsSha256, PlsPaths, PlsFiles, PlsRun, PlsScanner, PlsPositions, PlsIndex;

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
    unchanged*: BOOLEAN;               (* nothing the check reads has changed *)
    cancelled*: BOOLEAN                (* stopped by Project.cancel: no messages *)
  END;

  Settings* = RECORD
    poc*: Rope;
    importPath*: Ropes.PieceList;      (* absolute *)
    arguments*: Ropes.PieceList;
    timeoutMs*: LONGINT;
    strict*: BOOLEAN;
    (* the root and the workspace folders: a library whose modules all
       have their sources there is taken from them (E5) *)
    workspace*: Ropes.PieceList
  END;

  TextEntry = POINTER TO RECORD (RopeTables.EntryDesc) text: Rope END;
  FileText = POINTER TO RECORD (RopeTables.EntryDesc) stamp: PlsFiles.Stamp; text: Rope END;
  ModuleState = POINTER TO RECORD (RopeTables.EntryDesc)
    dependencies: Rope; ok: BOOLEAN; sym: Rope
  END;
  KeyEntry = POINTER TO RECORD (RopeTables.EntryDesc) value: Rope END;
  BoolEntry = POINTER TO RECORD (RopeTables.EntryDesc) value: BOOLEAN END;
  JsonEntry = POINTER TO RECORD (RopeTables.EntryDesc) value: Json.Value END;
  IndexEntry = POINTER TO RECORD (RopeTables.EntryDesc) index: PlsIndex.Index END;

  (* importable's: a module, and where: a library's directory, a source,
     or an interface on the import path *)
  Importable* = POINTER TO RECORD (RopeTables.EntryDesc) where*: Rope END;

  Project* = POINTER TO ProjectDesc;
  ProjectDesc* = RECORD
    root*: Rope;                       (* NIL if none *)
    settings*: Settings;
    cacheRoot*, base*, symDir*, scratch*, emptyDir*: Rope;
    openTexts: RopeTables.Table;       (* absolute path -> editor text *)
    modules: RopeTables.Table;         (* path -> ModuleState *)
    checked: RopeTables.Table;         (* path -> what its last check read *)
    stamp: Rope;                       (* _poc_stamp; NIL if poc is not found *)
    modulesDirty: BOOLEAN;
    interfaceCache: RopeTables.Table;  (* _hash(path, text, sym) -> BoolEntry *)
    showCache: RopeTables.Table;       (* module, fromDir, the .sym's hash -> TextEntry *)
    libraryDirs*: Ropes.PieceList;
    libraryArgs: Ropes.PieceList;      (* poc's library path, when it leaves out ownLibraries *)
    ownLibraries*: Ropes.PieceList;    (* the workspace's own libraries, sorted (E5) *)
    hasIndex-: BOOLEAN;                (* this poc writes a name index (-check -index) *)
    indexes: RopeTables.Table;         (* path -> the IndexEntry of its last check that gave one *)
    files: RopeTables.Table;           (* path -> FileText: TextOf's last read of it (E8) *)
    textHashes: RopeTables.Table;      (* path -> TextHashed: StartText's last hash of its text (E8) *)
    absDirs: RopeTables.Table;         (* dir -> TextEntry: Locate's Abspath of it (E8) *)
    located: RopeTables.Table;         (* dir -> Located: WriteInterfaces's Locate (E9) *)
    locatedDirs: RopeTables.Table;     (* dir -> SearchedDir: the directories it searched *)
    locateGen, locatedGen: LONGINT;    (* changes to open documents and settings; as of located *)
    locatedRecent: BOOLEAN;            (* a directory searched changed too recently to tell *)
    headers: RopeTables.Table;         (* path -> HeaderEntry: HeaderOf's (E9) *)
    (* While cancel is set, a check asks it, before each interface it
       writes, and while poc -check runs, whenever cancelFd (the
       client's input) can be read, whether to stop: a newer edit has
       made the check useless (E6). An interface being written is not
       stopped. *)
    cancel*: PlsRun.CancelProc;
    cancelFd*: LONGINT;
    (* D4.9, not in pocls: while readOnly is set, nothing runs poc or
       changes the cache: what would sets wanted instead and fails, and
       the server answers the request later. cancel is asked while any
       run of poc waits, not only a check's. *)
    readOnly*, wanted*: BOOLEAN
  END;

  Hasher = RECORD s: PlsSha256.State END;
  TextHashed = POINTER TO RECORD (RopeTables.EntryDesc) text: Rope; h: Hasher END;
  Located = POINTER TO RECORD (RopeTables.EntryDesc) modules: RopeTables.Table END;  (* module -> TextEntry *)
  SearchedDir = POINTER TO RECORD (RopeTables.EntryDesc) exists: BOOLEAN; stamp: PlsFiles.Stamp END;
  HeaderEntry = POINTER TO RECORD (RopeTables.EntryDesc) text: Rope; h: PlsScanner.Header END;

CONST
  summaryLines* = 24;       (* an interface this long or shorter is shown whole *)
  summaryNames* = 8;        (* names listed for each CONST, TYPE or VAR section *)
  summaryProcedures* = 20;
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
  r.failure := NIL; r.unchanged := FALSE; r.cancelled := FALSE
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

PROCEDURE StartText(p: Project; VAR h: Hasher; path, text: Rope);
(* StartHash, then Part(h, text): the state that leaves is kept for path
   while its text is the same rope, as TextOf gives it while the file is
   unchanged, so a check does not hash again the text of each module it
   imports.  Unlike pocls (E8) *)
VAR e: RopeTables.Entry; t: TextHashed;
BEGIN
  e := RopeTables.Find(p.textHashes, path);
  IF (e # NIL) & (e(TextHashed).text = text) THEN h := e(TextHashed).h
  ELSE
    StartHash(h); Part(h, text);
    NEW(t); t.text := text; t.h := h; RopeTables.Put(p.textHashes, path, t)
  END
END StartText;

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

PROCEDURE PocStamp(poc: Rope): Rope;
(* which poc this is: its file, size and time (ns), so that a poc
   reinstalled or rebuilt does not trust the interfaces an earlier one
   wrote; NIL if it is not found *)
VAR found, real, r: Rope; st: PlsFiles.Stamp;
BEGIN
  found := PlsFiles.Which(poc);
  IF found = NIL THEN RETURN NIL END;
  real := PlsFiles.Realpath(found);
  IF real = NIL THEN RETURN NIL END;
  IF ~PlsFiles.Stat(real, st) THEN RETURN NIL END;
  r := Ropes.AppendChar(real, " ");
  r := Ropes.Cat(r, Ropes.FromInt(st.size));
  r := Ropes.AppendChar(r, " ");
  RETURN Ropes.Cat(r, Ropes.FromInt(st.mtime))
END PocStamp;

PROCEDURE Member(VAR l: Ropes.PieceList; r: Rope): BOOLEAN;
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO l.n - 1 DO IF Ropes.Equal(l.items[i], r) THEN RETURN TRUE END END;
  RETURN FALSE
END Member;

PROCEDURE PocSays(p: Project; arg: ARRAY OF CHAR): Rope;
(* poc's standard output for arg (after the settings' arguments), run in
   the root; NIL if it fails *)
VAR command: Ropes.PieceList; i: LONGINT; cwd: Rope; run: PlsRun.Result;
BEGIN
  Ropes.ClearList(command);
  Ropes.AppendPiece(command, p.settings.poc);
  FOR i := 0 TO p.settings.arguments.n - 1 DO Ropes.AppendPiece(command, p.settings.arguments.items[i]) END;
  Ropes.AppendPiece(command, Ropes.FromString(arg));
  IF (p.root # NIL) & PlsFiles.IsDir(p.root) THEN cwd := p.root ELSE cwd := p.emptyDir END;
  PlsRun.Run(command.items, command.n, cwd, p.settings.timeoutMs, run);
  IF (run.outcome = PlsRun.ended) & (run.status = 0) THEN
    IF run.out = NIL THEN RETURN Ropes.FromString("") END;
    RETURN run.out
  END;
  RETURN NIL
END PocSays;

PROCEDURE IsWordChar(c: CHAR): BOOLEAN;
BEGIN
  RETURN (c >= "a") & (c <= "z") OR (c >= "A") & (c <= "Z") OR IsDigit(c) OR (c = "_")
END IsWordChar;

PROCEDURE IsSpace(c: CHAR): BOOLEAN;
BEGIN RETURN (c = " ") OR (c >= 9X) & (c <= 0DX)
END IsSpace;

PROCEDURE TargetLine(line: Rope; VAR triple, model: Rope): BOOLEAN;
(* ^target ([^\s,]+).*size model -(\w+), on one line *)
VAR i, j, k, len: LONGINT;
BEGIN
  len := Ropes.Length(line);
  IF ~Ropes.HasPrefix(line, "target ") THEN RETURN FALSE END;
  i := 7;
  WHILE (i < len) & ~IsSpace(Ropes.Fetch(line, i)) & (Ropes.Fetch(line, i) # ",") DO INC(i) END;
  IF i = 7 THEN RETURN FALSE END;
  triple := Ropes.Substring(line, 7, i - 7);
  (* .* is greedy: the last "size model -" with a word after it *)
  j := Ropes.RFind(line, "size model -", len);
  WHILE j >= i DO
    k := j + 12;
    WHILE (k < len) & IsWordChar(Ropes.Fetch(line, k)) DO INC(k) END;
    IF k > j + 12 THEN model := Ropes.Substring(line, j + 12, k - j - 12); RETURN TRUE END;
    j := Ropes.RFind(line, "size model -", j)
  END;
  RETURN FALSE
END TargetLine;

PROCEDURE EnvImportPath*(VAR l: Ropes.PieceList);
(* env_import_path: POC_IMPORT_PATH's directories *)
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

PROCEDURE WorkspaceDirs(p: Project; VAR dirs: Ropes.PieceList);
(* _workspace_dirs: its root and folders, and the directories of the
   import path within them *)
VAR roots, env: Ropes.PieceList; i: LONGINT;

  PROCEDURE Add(d: Rope);
  VAR j: LONGINT; r: Rope; inside: BOOLEAN;
  BEGIN
    d := PlsPaths.Abspath(d);
    IF Member(dirs, d) THEN RETURN END;
    inside := FALSE;
    FOR j := 0 TO roots.n - 1 DO
      r := roots.items[j];
      WHILE (Ropes.Length(r) > 0) & (Ropes.Fetch(r, Ropes.Length(r) - 1) = "/") DO
        r := Ropes.Substring(r, 0, Ropes.Length(r) - 1)
      END;
      inside := inside OR Ropes.HasPrefixRope(d, Ropes.AppendChar(r, "/"))
    END;
    IF inside THEN Ropes.AppendPiece(dirs, d) END
  END Add;

BEGIN
  Ropes.ClearList(roots); Ropes.ClearList(dirs);
  FOR i := 0 TO p.settings.workspace.n - 1 DO
    Ropes.AppendPiece(roots, PlsPaths.Abspath(p.settings.workspace.items[i]));
    Ropes.AppendPiece(dirs, roots.items[i])
  END;
  EnvImportPath(env);
  FOR i := 0 TO env.n - 1 DO Add(env.items[i]) END;
  FOR i := 0 TO p.settings.importPath.n - 1 DO Add(p.settings.importPath.items[i]) END
END WorkspaceDirs;

PROCEDURE LibraryModules(path: Rope; VAR modules: Ropes.PieceList);
(* _library_modules: the modules of the library whose .library file is
   at path (its "module M KEY" lines) *)
VAR text, line: Rope; lines: Ropes.Pieces; i, j, k, len: LONGINT;
BEGIN
  Ropes.ClearList(modules);
  IF ~PlsFiles.Read(path, text) THEN RETURN END;
  lines := PlsPositions.SplitLines(text);
  FOR i := 0 TO LEN(lines^) - 1 DO
    line := lines[i]; len := Ropes.Length(line);
    j := 0;
    WHILE (j < len) & IsSpace(Ropes.Fetch(line, j)) DO INC(j) END;
    IF (j + 6 < len) & Ropes.EqualString(Ropes.Substring(line, j, 6), "module") & IsSpace(Ropes.Fetch(line, j + 6)) THEN
      j := j + 6;
      WHILE (j < len) & IsSpace(Ropes.Fetch(line, j)) DO INC(j) END;
      k := j;
      WHILE (k < len) & ~IsSpace(Ropes.Fetch(line, k)) DO INC(k) END;
      IF k > j THEN Ropes.AppendPiece(modules, Ropes.Substring(line, j, k - j)) END
    END
  END
END LibraryModules;

PROCEDURE OwnLibraries(p: Project; VAR libraryDirs, left: Ropes.PieceList);
(* _own_libraries: the libraries on the library path whose modules all
   have their sources in the workspace (a library's own checkout), into
   p.ownLibraries, sorted; left, the names of their files to leave out
   of the library path: L.library, and M.owner and M.sym of each of
   their modules. poc is to take them from those sources, so that an
   edit to one reaches the modules that import it (E5). *)
VAR dirs, names, modules: Ropes.PieceList; sources: RopeTables.Table; mark: KeyEntry;
    i, j, k: LONGINT; name, library, t: Rope; all: BOOLEAN;
BEGIN
  Ropes.ClearList(p.ownLibraries); Ropes.ClearList(left);
  sources := RopeTables.New(NIL);
  WorkspaceDirs(p, dirs);
  FOR i := 0 TO dirs.n - 1 DO
    PlsFiles.ListKept(dirs.items[i], names);
    FOR j := 0 TO names.n - 1 DO
      name := names.items[j];
      IF Ropes.HasSuffix(name, ".Mod") OR Ropes.HasSuffix(name, ".mod") THEN
        NEW(mark); RopeTables.Put(sources, Ropes.Substring(name, 0, Ropes.Length(name) - 4), mark)
      END
    END
  END;
  IF RopeTables.First(sources) = NIL THEN RETURN END;
  FOR i := 0 TO libraryDirs.n - 1 DO
    PlsFiles.ListKept(libraryDirs.items[i], names);
    FOR j := 0 TO names.n - 1 DO
      name := names.items[j];
      IF Ropes.HasSuffix(name, ".library") THEN
        LibraryModules(PlsPaths.Join(libraryDirs.items[i], name), modules);
        all := modules.n > 0;
        FOR k := 0 TO modules.n - 1 DO all := all & (RopeTables.Find(sources, modules.items[k]) # NIL) END;
        library := Ropes.Substring(name, 0, Ropes.Length(name) - 8);
        IF all & ~Member(p.ownLibraries, library) THEN
          Ropes.AppendPiece(p.ownLibraries, library);
          Ropes.AppendPiece(left, name);
          FOR k := 0 TO modules.n - 1 DO
            Ropes.AppendPiece(left, Ropes.AppendString(modules.items[k], ".owner"));
            Ropes.AppendPiece(left, Ropes.AppendString(modules.items[k], ".sym"))
          END
        END
      END
    END
  END;
  FOR i := 1 TO p.ownLibraries.n - 1 DO   (* sorted *)
    j := i;
    WHILE (j > 0) & (Ropes.Compare(p.ownLibraries.items[j - 1], p.ownLibraries.items[j]) > 0) DO
      t := p.ownLibraries.items[j]; p.ownLibraries.items[j] := p.ownLibraries.items[j - 1];
      p.ownLibraries.items[j - 1] := t; DEC(j)
    END
  END
END OwnLibraries;

PROCEDURE LeaveOut(p: Project; base, farm, triple: Rope; VAR models, left: Ropes.PieceList): BOOLEAN;
(* _leave_out: makes farm a library directory like base, of links to its
   files, but without those named in left; FALSE, and none made, when
   base has none of them *)
VAR names, command: Ropes.PieceList; i, j: LONGINT; any: BOOLEAN; d, to: Rope; run: PlsRun.Result;
BEGIN
  any := FALSE;
  FOR i := 0 TO models.n - 1 DO
    PlsFiles.ListKept(PlsPaths.Join(PlsPaths.Join(base, triple), models.items[i]), names);
    FOR j := 0 TO names.n - 1 DO any := any OR Member(left, names.items[j]) END
  END;
  IF ~any THEN RETURN FALSE END;
  FOR i := 0 TO models.n - 1 DO
    d := PlsPaths.Join(PlsPaths.Join(base, triple), models.items[i]);
    to := PlsPaths.Join(PlsPaths.Join(farm, triple), models.items[i]);
    IF PlsFiles.MakeDirs(to) THEN END;
    PlsFiles.ListKept(d, names);
    Ropes.ClearList(command);
    Ropes.AppendPiece(command, Ropes.FromString("ln"));
    Ropes.AppendPiece(command, Ropes.FromString("-s"));
    FOR j := 0 TO names.n - 1 DO
      IF ~Member(left, names.items[j]) THEN Ropes.AppendPiece(command, PlsPaths.Join(d, names.items[j])) END
    END;
    IF command.n > 2 THEN
      Ropes.AppendPiece(command, to);
      PlsRun.Run(command.items, command.n, to, p.settings.timeoutMs, run)
    END
  END;
  RETURN TRUE
END LeaveOut;

PROCEDURE LibraryDirs(p: Project);
(* _library_dirs: where poc looks for a module in a library, in order:
   for each directory of its library path, <dir>/<triple>/<model>,
   after <model>-g under -g. A module is a library's when one of them
   has its .owner file (Libraries.FindOwner). Sets p.libraryArgs, what
   poc is given for its library path: none, or one that leaves out the
   workspace's own libraries (OwnLibraries). *)
VAR version, path, triple, model, cwd, farm: Rope; lines, given: Ropes.Pieces; i, j: LONGINT;
    models, bases, all, left: Ropes.PieceList; found: BOOLEAN;
BEGIN
  Ropes.ClearList(p.libraryDirs); Ropes.ClearList(p.libraryArgs); Ropes.ClearList(p.ownLibraries);
  version := PocSays(p, "-version");
  path := PocSays(p, "-print-library-path");
  IF (version = NIL) OR (path = NIL) THEN RETURN END;
  lines := PlsPositions.SplitLines(version);
  found := FALSE; i := 0;
  WHILE ~found & (i < LEN(lines^)) DO found := TargetLine(lines[i], triple, model); INC(i) END;
  IF ~found THEN RETURN END;
  IF p.root # NIL THEN cwd := p.root ELSE cwd := PlsPaths.Cwd() END;
  Ropes.ClearList(models);
  IF Member(p.settings.arguments, Ropes.FromString("-g")) THEN
    Ropes.AppendPiece(models, Ropes.AppendString(model, "-g"))
  END;
  Ropes.AppendPiece(models, model);
  given := PlsPositions.SplitLines(path);
  Ropes.ClearList(bases);
  FOR i := 0 TO LEN(given^) - 1 DO
    IF Ropes.Length(given[i]) > 0 THEN Ropes.AppendPiece(bases, PlsPaths.Join(cwd, given[i])) END
  END;
  Ropes.ClearList(all);
  FOR i := 0 TO bases.n - 1 DO
    FOR j := 0 TO models.n - 1 DO
      Ropes.AppendPiece(all, PlsPaths.Join(PlsPaths.Join(bases.items[i], triple), models.items[j]))
    END
  END;
  OwnLibraries(p, all, left);
  IF p.ownLibraries.n > 0 THEN
    Ropes.AppendPiece(p.libraryArgs, Ropes.FromString("-clear-library-path"));
    FOR i := 0 TO bases.n - 1 DO
      farm := PlsPaths.Join(PlsPaths.JoinString(p.scratch, "library"), Ropes.FromInt(i));
      IF LeaveOut(p, bases.items[i], farm, triple, models, left) THEN bases.items[i] := farm END;
      Ropes.AppendPiece(p.libraryArgs, Ropes.FromString("-library-path"));
      Ropes.AppendPiece(p.libraryArgs, bases.items[i])
    END
  END;
  FOR i := 0 TO bases.n - 1 DO
    FOR j := 0 TO models.n - 1 DO
      Ropes.AppendPiece(p.libraryDirs, PlsPaths.Join(PlsPaths.Join(bases.items[i], triple), models.items[j]))
    END
  END
END LibraryDirs;

PROCEDURE LibraryOf*(p: Project; module: Rope): Rope;
(* the directory of the library that has module, NIL if none has it:
   there poc takes it from, never from its source *)
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO p.libraryDirs.n - 1 DO
    IF PlsFiles.IsFile(PlsPaths.Join(p.libraryDirs.items[i], Ropes.AppendString(module, ".owner"))) THEN
      RETURN p.libraryDirs.items[i]
    END
  END;
  RETURN NIL
END LibraryOf;

(* -- modules.json: the cache's keys, kept on disk so that a server
   started again does not write every interface again. Only interfaces
   written without errors are kept (a module with errors is tried
   again, so that its messages are seen), each with the hash of the
   .sym it wrote: one that another server (or another source of the
   module) has since replaced is written again. *)

PROCEDURE ModulesFile(p: Project): Rope;
BEGIN RETURN PlsPaths.JoinString(p.base, "modules.json")
END ModulesFile;

PROCEDURE IsOne(v: Json.Value): BOOLEAN;
(* v == 1, as Python has it: 1, 1.0 and true *)
BEGIN
  IF v IS Json.Number THEN
    IF v(Json.Number).integral THEN RETURN v(Json.Number).int = 1 END;
    RETURN v(Json.Number).real = 1.0
  ELSIF v IS Json.Bool THEN RETURN v(Json.Bool).value
  END;
  RETURN FALSE
END IsOne;

PROCEDURE HexAt(r: Rope; i: LONGINT): LONGINT;
(* the four hex digits at i; -1 if they are not *)
VAR n, k: LONGINT; c: CHAR;
BEGIN
  IF i + 4 > Ropes.Length(r) THEN RETURN -1 END;
  n := 0;
  FOR k := i TO i + 3 DO
    c := Ropes.Fetch(r, k);
    IF IsDigit(c) THEN n := n * 16 + ORD(c) - ORD("0")
    ELSIF (c >= "a") & (c <= "f") THEN n := n * 16 + ORD(c) - ORD("a") + 10
    ELSIF (c >= "A") & (c <= "F") THEN n := n * 16 + ORD(c) - ORD("A") + 10
    ELSE RETURN -1
    END
  END;
  RETURN n
END HexAt;

PROCEDURE SurrogateBytes(text: Rope): Rope;
(* text with each lone \udc80 to \udcff, which Python writes for a byte
   of a path that is not UTF-8 (surrogateescape), made that byte again:
   Json takes a string's bytes as they are, but refuses a lone
   surrogate *)
VAR b: Ropes.Builder; i, start, len, n: LONGINT; changed: BOOLEAN;
BEGIN
  len := Ropes.Length(text); changed := FALSE;
  Ropes.StartBuilder(b);
  i := Ropes.IndexChar(text, "\", 0); start := 0;
  WHILE (i >= 0) & (i + 1 < len) DO
    IF Ropes.Fetch(text, i + 1) # "u" THEN INC(i, 2)
    ELSE
      n := HexAt(text, i + 2);
      IF (n >= 0D800H) & (n <= 0DBFFH) THEN INC(i, 12)   (* a pair *)
      ELSIF (n >= 0DC80H) & (n <= 0DCFFH) THEN
        Ropes.PutRope(b, Ropes.Substring(text, start, i - start));
        Ropes.PutChar(b, CHR(n - 0DC00H));
        INC(i, 6); start := i; changed := TRUE
      ELSE INC(i, 6)
      END
    END;
    IF i < len THEN i := Ropes.IndexChar(text, "\", i) END
  END;
  IF ~changed THEN RETURN text END;
  Ropes.PutRope(b, Ropes.Substring(text, start, len - start));
  RETURN Ropes.Built(b)
END SurrogateBytes;

PROCEDURE ReadModulesFile(p: Project): Json.Object;
(* the "modules" of modules.json, if it is version 1 and from this poc;
   an empty object if not *)
VAR text: Rope; v, version, poc, modules: Json.Value; err: Json.Error; o: Json.Object;
BEGIN
  o := Json.NewObject();
  IF ~PlsFiles.Read(ModulesFile(p), text) OR ~Json.Parse(SurrogateBytes(text), v, err)
      OR ~(v IS Json.Object) THEN
    RETURN o
  END;
  version := v(Json.Object).Get("version");
  poc := v(Json.Object).Get("poc");
  modules := v(Json.Object).Get("modules");
  IF (version = NIL) OR ~IsOne(version) OR (poc = NIL) OR ~(poc IS Json.String)
      OR ~Ropes.Equal(poc(Json.String).value, p.stamp) THEN
    RETURN o
  END;
  IF (modules # NIL) & (modules IS Json.Object) THEN RETURN modules(Json.Object) END;
  RETURN o
END ReadModulesFile;

PROCEDURE StringOf(o: Json.Object; key: ARRAY OF CHAR; VAR s: Rope): BOOLEAN;
VAR v: Json.Value;
BEGIN
  v := o.Get(key);
  IF (v # NIL) & (v IS Json.String) THEN s := v(Json.String).value; RETURN TRUE END;
  RETURN FALSE
END StringOf;

PROCEDURE LoadModules(p: Project);
VAR modules: Json.Object; i: LONGINT; v: Json.Value; key, sym: Rope; state: ModuleState;
BEGIN
  IF p.stamp = NIL THEN RETURN END;
  modules := ReadModulesFile(p);
  FOR i := 0 TO modules.length - 1 DO
    v := modules.ValueAt(i);
    IF (v IS Json.Object) & StringOf(v(Json.Object), "key", key) & StringOf(v(Json.Object), "sym", sym) THEN
      NEW(state); state.dependencies := key; state.ok := TRUE; state.sym := sym;
      RopeTables.Put(p.modules, modules.KeyAt(i), state)
    END
  END
END LoadModules;

PROCEDURE Hex4(VAR b: Ropes.Builder; n: LONGINT);
CONST digits = "0123456789abcdef";
VAR i: LONGINT; d: ARRAY 17 OF CHAR;
BEGIN
  d := digits;
  Ropes.PutString(b, "\u");
  FOR i := 3 TO 0 BY -1 DO Ropes.PutChar(b, d[n DIV ASH(1, 4 * i) MOD 16]) END
END Hex4;

PROCEDURE PutJsonString(VAR b: Ropes.Builder; r: Rope);
(* json.dumps(s) with ensure_ascii, of r decoded as Python decodes a
   path: UTF-8, each byte that is not as \udcXX (surrogateescape) *)
VAR c: Ropes.Chars; i, j, len: LONGINT; rune: Utf8.Rune; ch: CHAR;
BEGIN
  Ropes.PutChar(b, 22X);
  len := Ropes.Length(r);
  IF len > 0 THEN
    c := Ropes.ToChars(r); i := 0;
    WHILE i < len DO
      ch := c[i];
      IF ch = 22X THEN Ropes.PutString(b, "\"); Ropes.PutChar(b, 22X); INC(i)
      ELSIF ch = "\" THEN Ropes.PutString(b, "\\"); INC(i)
      ELSIF ch = 0AX THEN Ropes.PutString(b, "\n"); INC(i)
      ELSIF ch = 0DX THEN Ropes.PutString(b, "\r"); INC(i)
      ELSIF ch = 09X THEN Ropes.PutString(b, "\t"); INC(i)
      ELSIF ch = 08X THEN Ropes.PutString(b, "\b"); INC(i)
      ELSIF ch = 0CX THEN Ropes.PutString(b, "\f"); INC(i)
      ELSIF (ch < " ") OR (ch = 7FX) THEN Hex4(b, ORD(ch)); INC(i)
      ELSIF ch < 80X THEN Ropes.PutChar(b, ch); INC(i)
      ELSE
        j := i;
        IF Utf8.Decode(c^, i, rune) & (i <= len) THEN
          IF rune >= 10000H THEN
            Hex4(b, 0D800H + (rune - 10000H) DIV 400H);
            Hex4(b, 0DC00H + (rune - 10000H) MOD 400H)
          ELSE Hex4(b, rune)
          END
        ELSE
          IF i > len THEN i := len END;
          WHILE j < i DO Hex4(b, 0DC00H + ORD(c[j])); INC(j) END
        END
      END
    END
  END;
  Ropes.PutChar(b, 22X)
END PutJsonString;

PROCEDURE PutJson(VAR b: Ropes.Builder; v: Json.Value);
(* json.dump's text for v, with its separators ", " and ": " *)
VAR i: LONGINT; o: Json.Object; a: Json.Array;
BEGIN
  IF v IS Json.String THEN PutJsonString(b, v(Json.String).value)
  ELSIF v IS Json.Object THEN
    o := v(Json.Object);
    Ropes.PutChar(b, "{");
    FOR i := 0 TO o.length - 1 DO
      IF i > 0 THEN Ropes.PutString(b, ", ") END;
      PutJsonString(b, o.KeyAt(i)); Ropes.PutString(b, ": "); PutJson(b, o.ValueAt(i))
    END;
    Ropes.PutChar(b, "}")
  ELSIF v IS Json.Array THEN
    a := v(Json.Array);
    Ropes.PutChar(b, "[");
    FOR i := 0 TO a.length - 1 DO
      IF i > 0 THEN Ropes.PutString(b, ", ") END;
      PutJson(b, a.Item(i))
    END;
    Ropes.PutChar(b, "]")
  ELSIF (v IS Json.Number) & v(Json.Number).integral THEN Ropes.PutInt(b, v(Json.Number).int)
  ELSE Ropes.PutRope(b, Json.ToRope(v))   (* null, true, false; a real as Json writes it *)
  END
END PutJson;

PROCEDURE SaveModules(p: Project);
(* writes the keys of the interfaces written since the last time, merged
   with what other servers using the cache wrote *)
VAR old, entry, top: Json.Object; merged: RopeTables.Table; i: LONGINT; e, found: RopeTables.Entry;
    j: JsonEntry; state: ModuleState; b: Ropes.Builder; new: Rope;
BEGIN
  IF ~p.modulesDirty OR (p.stamp = NIL) THEN RETURN END;
  p.modulesDirty := FALSE;
  old := ReadModulesFile(p);
  merged := RopeTables.New(NIL);   (* a table, for Json.Object has no delete *)
  FOR i := 0 TO old.length - 1 DO
    e := RopeTables.Find(merged, old.KeyAt(i));
    IF e # NIL THEN e(JsonEntry).value := old.ValueAt(i)
    ELSE NEW(j); j.value := old.ValueAt(i); RopeTables.Put(merged, old.KeyAt(i), j)
    END
  END;
  e := RopeTables.First(p.modules);
  WHILE e # NIL DO
    state := e(ModuleState);
    IF state.ok & (Ropes.Length(state.sym) > 0) THEN
      entry := Json.NewObject();
      entry.PutRope("key", state.dependencies); entry.PutRope("sym", state.sym);
      found := RopeTables.Find(merged, e.key);
      IF found # NIL THEN found(JsonEntry).value := entry
      ELSE NEW(j); j.value := entry; RopeTables.Put(merged, e.key, j)
      END
    ELSIF RopeTables.Delete(merged, e.key) THEN
    END;
    e := RopeTables.Next(e)
  END;
  top := Json.NewObject();
  e := RopeTables.First(merged);
  WHILE e # NIL DO top.Set(e.key, e(JsonEntry).value); e := RopeTables.Next(e) END;
  Ropes.StartBuilder(b);
  Ropes.PutString(b, '{"version": 1, "poc": '); PutJsonString(b, p.stamp);
  Ropes.PutString(b, ', "modules": '); PutJson(b, top); Ropes.PutChar(b, "}");
  new := Ropes.Cat(ModulesFile(p), Ropes.FromString(".new-"));
  new := Ropes.Cat(new, Ropes.FromInt(Platform.PID));
  IF ~PlsFiles.Write(new, Ropes.Built(b)) OR ~PlsFiles.Rename(new, ModulesFile(p)) THEN
    IF PlsFiles.Remove(new) THEN END
  END
END SaveModules;

PROCEDURE HasIndex(p: Project): BOOLEAN;
(* _has_index: whether this poc writes a name index: a line of poc -help
   that is -index, after blanks, as ^\s*-index\b finds it *)
VAR command: Ropes.PieceList; run: PlsRun.Result; said: Rope; i, n: LONGINT; c: CHAR;
BEGIN
  Ropes.ClearList(command);
  Ropes.AppendPiece(command, p.settings.poc); Ropes.AppendPiece(command, Ropes.FromString("-help"));
  PlsRun.Run(command.items, command.n, p.emptyDir, p.settings.timeoutMs, run);
  IF run.outcome # PlsRun.ended THEN RETURN FALSE END;
  said := Ropes.Cat(run.out, run.err);
  n := Ropes.Length(said); i := 0;
  WHILE i < n DO
    WHILE (i < n) & IsSpace(Ropes.Fetch(said, i)) DO INC(i) END;
    IF Ropes.MatchAt(said, i, "-index") THEN
      IF i + 6 >= n THEN RETURN TRUE END;
      c := Ropes.Fetch(said, i + 6);
      IF ~IsWordChar(c) THEN RETURN TRUE END
    END;
    i := Ropes.IndexChar(said, 0AX, i);
    IF i < 0 THEN i := n ELSE INC(i) END
  END;
  RETURN FALSE
END HasIndex;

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
  p.stamp := PocStamp(p.settings.poc);
  p.modulesDirty := FALSE;
  p.interfaceCache := RopeTables.New(NIL);
  p.showCache := RopeTables.New(NIL);
  p.checked := RopeTables.New(NIL);
  LibraryDirs(p);
  p.hasIndex := HasIndex(p);
  p.indexes := RopeTables.New(NIL);
  LoadModules(p)
END Configure;

PROCEDURE NewProject*(root, cacheRoot: Rope; VAR settings: Settings): Project;
VAR p: Project;
BEGIN
  NEW(p); p.root := root; p.cacheRoot := cacheRoot; p.settings := settings;
  p.cancel := NIL; p.cancelFd := -1; p.readOnly := FALSE; p.wanted := FALSE;
  p.openTexts := RopeTables.New(NIL);
  p.files := RopeTables.New(NIL); p.absDirs := RopeTables.New(NIL);
  p.textHashes := RopeTables.New(NIL); p.headers := RopeTables.New(NIL);
  Configure(p);
  RETURN p
END NewProject;

PROCEDURE Close*(p: Project);
BEGIN PlsFiles.RemoveTree(p.scratch)
END Close;

PROCEDURE Reconfigure*(p: Project; VAR settings: Settings);
BEGIN Close(p); p.settings := settings; Configure(p); INC(p.locateGen)
END Reconfigure;

PROCEDURE SetOpenText*(p: Project; path, text: Rope);
VAR e: TextEntry;
BEGIN
  IF RopeTables.Find(p.openTexts, path) = NIL THEN INC(p.locateGen) END;
  NEW(e); e.text := text; RopeTables.Put(p.openTexts, path, e)
END SetOpenText;

PROCEDURE ForgetOpenText*(p: Project; path: Rope);
BEGIN IF RopeTables.Delete(p.openTexts, path) THEN INC(p.locateGen) END
END ForgetOpenText;

PROCEDURE ClearOpenTexts*(p: Project);
BEGIN RopeTables.Clear(p.openTexts); INC(p.locateGen)
END ClearOpenTexts;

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
(* the editor's text if it is open, else the file's; NIL if neither.
   Unlike pocls, which reads the file every time, a file's text is kept
   while its stamp is unchanged and older than PlsFiles's two seconds,
   so the same rope comes back, IndexOf knows it by the pointer, and
   nothing is read or allocated (E8) *)
VAR e: RopeTables.Entry; text: Rope; f: FileText; s: PlsFiles.Stamp; stable: BOOLEAN;
BEGIN
  e := RopeTables.Find(p.openTexts, path);
  IF e # NIL THEN
    text := e(TextEntry).text;
    IF text = NIL THEN text := Ropes.FromString("") END;
    RETURN text
  END;
  stable := PlsFiles.GetStamp(path, s);
  e := RopeTables.Find(p.files, path);
  IF stable & (e # NIL) & PlsFiles.SameStamp(e(FileText).stamp, s) THEN RETURN e(FileText).text END;
  IF PlsFiles.Read(path, text) THEN
    IF text = NIL THEN text := Ropes.FromString("") END;
    IF stable THEN NEW(f); f.stamp := s; f.text := text; RopeTables.Put(p.files, path, f)
    ELSIF (e # NIL) & RopeTables.Delete(p.files, path) THEN
    END;
    RETURN text
  END;
  IF (e # NIL) & RopeTables.Delete(p.files, path) THEN END;
  RETURN NIL
END TextOf;

PROCEDURE AbsDir(p: Project; dir: Rope): Rope;
(* PlsPaths.Abspath(dir), kept: poclso never changes its directory *)
VAR e: RopeTables.Entry; t: TextEntry;
BEGIN
  e := RopeTables.Find(p.absDirs, dir);
  IF e # NIL THEN RETURN e(TextEntry).text END;
  NEW(t); t.text := PlsPaths.Abspath(dir); RopeTables.Put(p.absDirs, dir, t);
  RETURN t.text
END AbsDir;

PROCEDURE Locate*(p: Project; module, fromDir: Rope): Rope;
(* the source of module, an open one first; NIL if none.  Each search
   directory is made absolute once and kept, unlike pocls, which makes
   each candidate absolute: the same, as a module name has no "/" (E8) *)
VAR dirs, candidates: Ropes.PieceList; i: LONGINT; d: Rope;
BEGIN
  SearchDirs(p, fromDir, dirs);
  Ropes.ClearList(candidates);
  FOR i := 0 TO dirs.n - 1 DO
    d := AbsDir(p, dirs.items[i]);
    Ropes.AppendPiece(candidates, PlsPaths.Join(d, Ropes.AppendString(module, ".Mod")));
    Ropes.AppendPiece(candidates, PlsPaths.Join(d, Ropes.AppendString(module, ".mod")))
  END;
  FOR i := 0 TO candidates.n - 1 DO
    IF RopeTables.Find(p.openTexts, candidates.items[i]) # NIL THEN RETURN candidates.items[i] END
  END;
  FOR i := 0 TO candidates.n - 1 DO
    IF PlsFiles.IsFile(candidates.items[i]) THEN RETURN candidates.items[i] END
  END;
  RETURN NIL
END Locate;

PROCEDURE StartLocating(p: Project);
(* before a walk of WriteInterfaces: forgets what LocatedFrom found if a
   document was opened or closed, the settings changed, or a directory
   it searched changed (a file made, removed or renamed in it) *)
VAR ok: BOOLEAN; e: RopeTables.Entry; d: SearchedDir; st: PlsFiles.Stamp;
BEGIN
  ok := (p.located # NIL) & (p.locatedGen = p.locateGen) & ~p.locatedRecent;
  e := NIL;
  IF ok THEN e := RopeTables.First(p.locatedDirs) END;
  WHILE ok & (e # NIL) DO
    d := e(SearchedDir);
    IF d.exists THEN ok := PlsFiles.GetStamp(d.key, st) & PlsFiles.SameStamp(st, d.stamp)
    ELSE ok := ~PlsFiles.Stat(d.key, st)
    END;
    e := RopeTables.Next(e)
  END;
  IF ~ok THEN
    p.located := RopeTables.New(NIL); p.locatedDirs := RopeTables.New(NIL);
    p.locatedGen := p.locateGen; p.locatedRecent := FALSE
  END
END StartLocating;

PROCEDURE LocatedFrom(p: Project; module, fromDir: Rope): Rope;
(* Locate(p, module, fromDir), kept from one walk of WriteInterfaces to
   the next while StartLocating finds nothing it depends on changed: a
   walk looks for each module once for each module that imports it, and
   a check walks all a module imports.  Unlike pocls, which looks every
   time (E9) *)
VAR e: RopeTables.Entry; l: Located; t: TextEntry; dirs: Ropes.PieceList; i: LONGINT; a: Rope;
    d: SearchedDir;
BEGIN
  e := RopeTables.Find(p.located, fromDir);
  IF e = NIL THEN
    SearchDirs(p, fromDir, dirs);
    FOR i := 0 TO dirs.n - 1 DO
      a := AbsDir(p, dirs.items[i]);
      IF RopeTables.Find(p.locatedDirs, a) = NIL THEN
        NEW(d); d.exists := PlsFiles.Stat(a, d.stamp);
        IF d.exists & ~PlsFiles.GetStamp(a, d.stamp) THEN p.locatedRecent := TRUE END;
        RopeTables.Put(p.locatedDirs, a, d)
      END
    END;
    NEW(l); l.modules := RopeTables.New(NIL); RopeTables.Put(p.located, fromDir, l)
  ELSE l := e(Located)
  END;
  e := RopeTables.Find(l.modules, module);
  IF e # NIL THEN RETURN e(TextEntry).text END;
  NEW(t); t.text := Locate(p, module, fromDir); RopeTables.Put(l.modules, module, t);
  RETURN t.text
END LocatedFrom;

PROCEDURE HeaderOf(p: Project; path, text: Rope; VAR h: PlsScanner.Header);
(* PlsScanner.ParseHeader(text, h), kept while path's text is the same
   rope: a check reads the header of each module it reaches, often the
   same texts as the last. Unlike pocls, which parses it every time (E9) *)
VAR e: RopeTables.Entry; he: HeaderEntry;
BEGIN
  e := RopeTables.Find(p.headers, path);
  IF (e # NIL) & (e(HeaderEntry).text = text) THEN h := e(HeaderEntry).h; RETURN END;
  PlsScanner.ParseHeader(text, h);
  IF e = NIL THEN NEW(he); RopeTables.Put(p.headers, path, he) ELSE he := e(HeaderEntry) END;
  he.text := text; he.h := h
END HeaderOf;

PROCEDURE IsSource*(name: Rope): BOOLEAN;
BEGIN
  RETURN Ropes.EqualString(PlsPaths.Ext(name), ".Mod") OR Ropes.EqualString(PlsPaths.Ext(name), ".mod")
END IsSource;

PROCEDURE Found(t: RopeTables.Table; module, where: Rope);
(* found.setdefault(module, where) *)
VAR e: Importable;
BEGIN
  IF RopeTables.Find(t, module) = NIL THEN NEW(e); e.where := where; RopeTables.Put(t, module, e) END
END Found;

PROCEDURE GetImportable*(p: Project; fromDir: Rope): RopeTables.Table;
(* importable: the modules a module in fromDir can import, as poc finds
   them, each an Importable with where it is: a library's (the
   directory of its .owner), a source in fromDir or on the import path,
   or an interface (.sym) on the import path *)
VAR t: RopeTables.Table; i, j: LONGINT; names, importPath, dirs, env: Ropes.PieceList;
    name, ext, d: Rope; e: RopeTables.Entry;
BEGIN
  t := RopeTables.New(NIL);
  FOR i := 0 TO p.libraryDirs.n - 1 DO
    PlsFiles.ListKept(p.libraryDirs.items[i], names);
    FOR j := 0 TO names.n - 1 DO
      name := names.items[j];
      IF Ropes.EqualString(PlsPaths.Ext(name), ".owner") & (Ropes.Length(name) > 6) THEN
        Found(t, Ropes.Substring(name, 0, Ropes.Length(name) - 6), p.libraryDirs.items[i])
      END
    END
  END;
  Ropes.ClearList(importPath);
  EnvImportPath(env);
  FOR i := 0 TO env.n - 1 DO Ropes.AppendPiece(importPath, env.items[i]) END;
  FOR i := 0 TO p.settings.importPath.n - 1 DO Ropes.AppendPiece(importPath, p.settings.importPath.items[i]) END;
  Ropes.ClearList(dirs);
  IF Ropes.Length(fromDir) > 0 THEN Ropes.AppendPiece(dirs, fromDir) END;
  FOR i := 0 TO importPath.n - 1 DO Ropes.AppendPiece(dirs, importPath.items[i]) END;
  FOR i := 0 TO dirs.n - 1 DO
    d := dirs.items[i];
    PlsFiles.ListKept(d, names);
    FOR j := 0 TO names.n - 1 DO
      name := names.items[j]; ext := PlsPaths.Ext(name);
      IF IsSource(name) OR Ropes.EqualString(ext, ".sym") & Member(importPath, d) THEN
        Found(t, PlsPaths.Root(name), PlsPaths.Join(d, name))
      END
    END
  END;
  e := RopeTables.First(p.openTexts);
  WHILE e # NIL DO
    IF Ropes.Equal(PlsPaths.Dirname(e.key), fromDir)
        & (Ropes.HasSuffix(e.key, ".Mod") OR Ropes.HasSuffix(e.key, ".mod")) THEN
      Found(t, PlsPaths.Root(PlsPaths.Basename(e.key)), e.key)
    END;
    e := RopeTables.Next(e)
  END;
  RETURN t
END GetImportable;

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
              VAR r: Result; cancellable: BOOLEAN): BOOLEAN;
(* poc with the settings' arguments, the import path and args, in cwd;
   FALSE, with r.failure, if it could not be run, or with r.cancelled,
   if cancellable and p.cancel stopped it *)
VAR command, env: Ropes.PieceList; i: LONGINT;
BEGIN
  Ropes.ClearList(command);
  Ropes.AppendPiece(command, p.settings.poc);
  IF p.readOnly THEN p.wanted := TRUE; r.failure := Ropes.FromString("deferred"); RETURN FALSE END;
  FOR i := 0 TO p.settings.arguments.n - 1 DO Ropes.AppendPiece(command, p.settings.arguments.items[i]) END;
  FOR i := 0 TO p.libraryArgs.n - 1 DO Ropes.AppendPiece(command, p.libraryArgs.items[i]) END;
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
  IF p.cancel # NIL THEN
    PlsRun.watch := p.cancelFd; PlsRun.Cancel := p.cancel; PlsRun.stoppable := cancellable
  END;
  PlsRun.Run(command.items, command.n, cwd, p.settings.timeoutMs, run);
  PlsRun.watch := -1; PlsRun.Cancel := NIL; PlsRun.stoppable := FALSE;
  CASE run.outcome OF
  | PlsRun.ended: RETURN TRUE
  | PlsRun.cancelled: r.cancelled := TRUE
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

PROCEDURE IsLibrarySource(p: Project; path, text, library, module: Rope): BOOLEAN;
(* whether text, the source at path, is that of module in the library in
   the directory library: whether the interface poc writes from it is
   the library's, byte for byte *)
VAR libSym, key, given, out: Rope; s: Hasher; e: RopeTables.Entry; b: BoolEntry;
    args: Ropes.PieceList; run: PlsRun.Result; r: Result; hash: Rope;
BEGIN
  libSym := PlsFiles.Hash(PlsPaths.Join(library, Ropes.AppendString(module, ".sym")));
  IF libSym = NIL THEN RETURN FALSE END;
  StartHash(s); Part(s, path); Part(s, text); Part(s, libSym);
  key := PlsSha256.Hex(s.s);
  e := RopeTables.Find(p.interfaceCache, key);
  IF e = NIL THEN
    IF p.readOnly THEN p.wanted := TRUE; RETURN FALSE END;
    IF RopeTables.Find(p.openTexts, path) # NIL THEN given := ScratchCopy(p, path, text, "show")
    ELSE given := path
    END;
    out := PlsPaths.Join(PlsPaths.JoinString(p.scratch, "compare"), Ropes.Substring(key, 0, 16));
    IF PlsFiles.MakeDirs(out) THEN END;
    Ropes.ClearList(args);
    Ropes.AppendPiece(args, Ropes.FromString("-output-dir"));
    Ropes.AppendPiece(args, out);
    Ropes.AppendPiece(args, Ropes.FromString("-emit-interface"));
    Ropes.AppendPiece(args, given);
    InitResult(r);
    IF ~Run(p, args, PlsPaths.Dirname(path), run, r, FALSE) THEN RETURN FALSE END;
    hash := PlsFiles.Hash(PlsPaths.Join(out, Ropes.AppendString(module, ".sym")));
    NEW(b); b.value := (hash # NIL) & Ropes.Equal(hash, libSym);
    RopeTables.Put(p.interfaceCache, key, b);
    PlsFiles.RemoveTree(out);
    e := b
  END;
  RETURN e(BoolEntry).value
END IsLibrarySource;

PROCEDURE SourceOf*(p: Project; module, fromPath: Rope): Rope;
(* the source to go to for module, imported by the module at fromPath
   (NIL if none): as Locate finds it, but for a library's module only one
   whose interface is the library's (not an older checkout, nor another
   module of the same name); NIL for another, so that definition goes to
   the library's interface *)
VAR src, library, text, fromDir: Rope;
BEGIN
  IF fromPath # NIL THEN fromDir := PlsPaths.Dirname(fromPath) ELSE fromDir := NIL END;
  src := Locate(p, module, fromDir);
  library := LibraryOf(p, module);
  IF (src = NIL) OR (library = NIL) THEN RETURN src END;
  text := TextOf(p, src);
  IF (text # NIL) & IsLibrarySource(p, src, text, library, module) THEN RETURN src END;
  RETURN NIL
END SourceOf;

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

PROCEDURE DropStale(p: Project; module: Rope);
(* _drop_stale: removes the cache's interface of module, whose source is
   not found, if it was written from a source no longer reachable: one
   deleted, or in no directory searched (a workspace folder gone, E4).
   One with no record of its source, or written from a source still
   there, is kept, for another server sharing the cache may have written
   it from a source this one does not see (B9) *)
VAR sym, hash, name, recorded, path, d: Rope; modules: Json.Object; v: Json.Value;
    e: RopeTables.Entry; state: ModuleState; from, dirs, env: Ropes.PieceList; i: LONGINT;

  PROCEDURE Named(path: Rope): BOOLEAN;
  VAR base: Rope;
  BEGIN
    base := PlsPaths.Basename(path);
    RETURN Ropes.Equal(base, Ropes.AppendString(module, ".Mod"))
      OR Ropes.Equal(base, Ropes.AppendString(module, ".mod"))
  END Named;

BEGIN
  sym := PlsPaths.Join(p.symDir, Ropes.AppendString(module, ".sym"));
  IF ~PlsFiles.IsFile(sym) THEN RETURN END;
  hash := PlsFiles.Hash(sym);
  IF hash = NIL THEN RETURN END;
  Ropes.ClearList(from);
  modules := ReadModulesFile(p);
  FOR i := 0 TO modules.length - 1 DO
    name := modules.KeyAt(i); v := modules.ValueAt(i);
    e := RopeTables.Find(p.modules, name);
    IF ((e = NIL) OR ~e(ModuleState).ok) & Named(name) & (v IS Json.Object)
        & StringOf(v(Json.Object), "sym", recorded) & Ropes.Equal(recorded, hash) THEN
      Ropes.AppendPiece(from, name)
    END
  END;
  e := RopeTables.First(p.modules);
  WHILE e # NIL DO
    state := e(ModuleState);
    IF state.ok & (state.sym # NIL) & Ropes.Equal(state.sym, hash) & Named(e.key) & ~Member(from, e.key) THEN
      Ropes.AppendPiece(from, e.key)
    END;
    e := RopeTables.Next(e)
  END;
  IF from.n = 0 THEN RETURN END;
  Ropes.ClearList(dirs);
  IF p.root # NIL THEN Ropes.AppendPiece(dirs, PlsPaths.Abspath(p.root)) END;
  e := RopeTables.First(p.openTexts);
  WHILE e # NIL DO Ropes.AppendPiece(dirs, PlsPaths.Abspath(PlsPaths.Dirname(e.key))); e := RopeTables.Next(e) END;
  EnvImportPath(env);
  FOR i := 0 TO env.n - 1 DO Ropes.AppendPiece(dirs, PlsPaths.Abspath(env.items[i])) END;
  FOR i := 0 TO p.settings.importPath.n - 1 DO
    Ropes.AppendPiece(dirs, PlsPaths.Abspath(p.settings.importPath.items[i]))
  END;
  FOR i := 0 TO from.n - 1 DO
    path := from.items[i]; d := PlsPaths.Dirname(path);
    IF (RopeTables.Find(p.openTexts, path) # NIL) OR Member(dirs, d) & PlsFiles.IsFile(path) THEN RETURN END
  END;
  IF ~PlsFiles.Remove(sym) THEN RETURN END;
  FOR i := 0 TO from.n - 1 DO
    e := RopeTables.Find(p.modules, from.items[i]);
    IF e # NIL THEN state := e(ModuleState)
    ELSE NEW(state); RopeTables.Put(p.modules, from.items[i], state)
    END;
    state.dependencies := Ropes.FromString(""); state.ok := FALSE; state.sym := NIL
  END;
  p.modulesDirty := TRUE;
  RopeTables.Clear(p.showCache)
END DropStale;

PROCEDURE ForgetCheck*(p: Project; path: Rope);
(* the next check of path runs poc even if nothing has changed *)
BEGIN IF RopeTables.Delete(p.checked, path) THEN END
END ForgetCheck;

PROCEDURE DependencyKey(p: Project; VAR h: PlsScanner.Header; path, text: Rope): Rope;
(* text, and the interfaces of what it imports: a library's, or those
   now in the cache *)
VAR s: Hasher; i: LONGINT; sym, dir: Rope;
BEGIN
  StartText(p, s, path, text);
  FOR i := 0 TO h.count - 1 DO
    Part(s, h.imports[i].module);
    dir := LibraryOf(p, h.imports[i].module);
    IF dir = NIL THEN dir := p.symDir END;
    IF PlsFiles.Read(PlsPaths.Join(dir, Ropes.AppendString(h.imports[i].module, ".sym")), sym) THEN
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
  HeaderOf(p, path, text, h);
  key := DependencyKey(p, h, path, text);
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
  IF (p.cancel # NIL) & p.cancel() THEN r.cancelled := TRUE; RETURN FALSE END;
  IF RopeTables.Find(p.openTexts, path) # NIL THEN given := ScratchCopy(p, path, text, "emit")
  ELSE given := path
  END;
  Ropes.ClearList(args);
  Ropes.AppendPiece(args, Ropes.FromString("-output-dir"));
  Ropes.AppendPiece(args, p.symDir);
  Ropes.AppendPiece(args, Ropes.FromString("-emit-interface"));
  Ropes.AppendPiece(args, given);
  IF ~Run(p, args, p.emptyDir, run, r, FALSE) THEN RETURN FALSE END;
  IF FilesOf(r, path) # NIL THEN END;
  Collect(run.err, given, NIL, path, p.emptyDir, r);
  Ropes.AppendPiece(r.emitted, path);
  (* a module already there keeps its place, as in a dict, and so in
     modules.json *)
  IF e # NIL THEN state := e(ModuleState)
  ELSE NEW(state); RopeTables.Put(p.modules, path, state)
  END;
  state.dependencies := key; state.ok := run.status = 0; state.sym := NIL;
  IF state.ok & (sym # NIL) THEN state.sym := PlsFiles.Hash(sym) END;
  p.modulesDirty := TRUE;
  RopeTables.Clear(p.showCache);
  RETURN TRUE
END Emit;

PROCEDURE WriteInterfaces(p: Project; path, text: Rope; VAR r: Result;
                          VAR chain, done: Ropes.PieceList; read: RopeTables.Table): BOOLEAN;
(* writes the interfaces of the modules path's text imports, those they
   import first; read gets the interface poc will read for each module
   imported, directly or not. FALSE if poc could not be run. *)
VAR h: PlsScanner.Header; i, j: LONGINT; fromDir, src, srcText, library: Rope; k: KeyEntry;
    sub: Ropes.PieceList;
BEGIN
  HeaderOf(p, path, text, h);
  fromDir := PlsPaths.Dirname(path);
  FOR i := 0 TO h.count - 1 DO
    library := LibraryOf(p, h.imports[i].module);
    IF library # NIL THEN   (* poc takes it from the library *)
      src := NIL;
      IF RopeTables.Find(read, h.imports[i].module) = NIL THEN
        NEW(k); k.value := PlsPaths.Join(library, Ropes.AppendString(h.imports[i].module, ".sym"));
        RopeTables.Put(read, h.imports[i].module, k)
      END
    ELSE
      src := LocatedFrom(p, h.imports[i].module, fromDir);
      IF src = NIL THEN DropStale(p, h.imports[i].module) END;
      IF RopeTables.Find(read, h.imports[i].module) = NIL THEN
        NEW(k); k.value := SymOf(p, h.imports[i].module, src);
        RopeTables.Put(read, h.imports[i].module, k)
      END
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
    found: PlsIndex.Index; ie: IndexEntry;
BEGIN
  InitResult(r);
  IF p.readOnly THEN p.wanted := TRUE; r.failure := Ropes.FromString("deferred"); RETURN END;
  text := TextOf(p, path);
  IF text = NIL THEN r.failure := Ropes.Cat(Ropes.FromString("cannot read "), path); RETURN END;
  read := RopeTables.New(NIL);
  Ropes.ClearList(chain); Ropes.AppendPiece(chain, path);
  Ropes.ClearList(done);
  StartLocating(p);
  IF ~WriteInterfaces(p, path, text, r, chain, done, read) THEN SaveModules(p); RETURN END;
  SaveModules(p);
  StartText(p, s, path, text);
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
  IF p.hasIndex THEN Ropes.AppendPiece(args, Ropes.FromString("-index")) END;
  Ropes.AppendPiece(args, PlsPaths.Basename(copy));
  IF ~Run(p, args, cwd, run, r, TRUE) THEN RETURN END;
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
    NEW(k); k.value := key; RopeTables.Put(p.checked, path, k);
    IF p.hasIndex THEN found := PlsIndex.Parse(run.out, text, path) ELSE found := NIL END;
    IF found # NIL THEN
      d := f.first;
      WHILE (d # NIL) & ~Ropes.EqualString(d.severity, "error") DO d := d.next END;
      found.errors := d # NIL;
      NEW(ie); ie.index := found; RopeTables.Put(p.indexes, path, ie)
    END
  END
END Check;

PROCEDURE ImportedSources*(p: Project; path: Rope; VAR found: Ropes.PieceList);
(* imported_sources: the sources of the modules the module at path
   imports, directly or not, whose interfaces pocls writes: those whose
   edits change what its check reads *)
VAR todo: Ropes.PieceList; q, text, src: Rope; h: PlsScanner.Header; i, next: LONGINT;
BEGIN
  Ropes.ClearList(found); Ropes.ClearList(todo); Ropes.AppendPiece(todo, path); next := 0;
  WHILE next < todo.n DO
    q := todo.items[next]; INC(next);
    text := TextOf(p, q);
    IF text # NIL THEN
      HeaderOf(p, q, text, h);
      FOR i := 0 TO h.count - 1 DO
        IF LibraryOf(p, h.imports[i].module) = NIL THEN
          src := Locate(p, h.imports[i].module, PlsPaths.Dirname(q));
          IF (src # NIL) & ~Member(found, src) & ~Ropes.Equal(src, path) THEN
            Ropes.AppendPiece(found, src); Ropes.AppendPiece(todo, src)
          END
        END
      END
    END
  END
END ImportedSources;

PROCEDURE IndexOf*(p: Project; path, text: Rope): PlsIndex.Index;
(* index_of: the name index of path's last check, if it was made from text *)
VAR e: RopeTables.Entry; ix: PlsIndex.Index;
BEGIN
  e := RopeTables.Find(p.indexes, path);
  IF e = NIL THEN RETURN NIL END;
  ix := e(IndexEntry).index;
  IF (ix.text = text) OR Ropes.Equal(ix.text, text) THEN RETURN ix END;
  RETURN NIL
END IndexOf;

PROCEDURE StoredIndex*(p: Project; path: Rope): PlsIndex.Index;
(* indexes.get(path): the name index of path's last check, of whatever text *)
VAR e: RopeTables.Entry;
BEGIN
  e := RopeTables.Find(p.indexes, path);
  IF e = NIL THEN RETURN NIL END;
  RETURN e(IndexEntry).index
END StoredIndex;

PROCEDURE ForgetIndex*(p: Project; path: Rope);
(* indexes.pop(path) *)
BEGIN IF RopeTables.Delete(p.indexes, path) THEN END
END ForgetIndex;

(* -- the project's modules, for references across them *)

PROCEDURE Sources*(p: Project; VAR found: Ropes.PieceList);
(* sources: the project's module sources: those in the root, in the
   directories of the open modules and on the import path (where poc
   looks for an imported module's source), and the open ones, first *)
VAR dirs, seen, names, env: Ropes.PieceList; e: RopeTables.Entry; i, j: LONGINT; d, path: Rope;
    have: RopeTables.Table; mark: RopeTables.Entry;

  PROCEDURE Add(path: Rope);
  BEGIN
    IF RopeTables.Find(have, path) = NIL THEN
      NEW(mark); RopeTables.Put(have, path, mark); Ropes.AppendPiece(found, path)
    END
  END Add;

BEGIN
  Ropes.ClearList(found); have := RopeTables.New(NIL);
  Ropes.ClearList(dirs);
  IF p.root # NIL THEN Ropes.AppendPiece(dirs, p.root) END;
  e := RopeTables.First(p.openTexts);
  WHILE e # NIL DO Ropes.AppendPiece(dirs, PlsPaths.Dirname(e.key)); Add(e.key); e := RopeTables.Next(e) END;
  EnvImportPath(env);
  FOR i := 0 TO env.n - 1 DO Ropes.AppendPiece(dirs, env.items[i]) END;
  FOR i := 0 TO p.settings.importPath.n - 1 DO Ropes.AppendPiece(dirs, p.settings.importPath.items[i]) END;
  Ropes.ClearList(seen);
  FOR i := 0 TO dirs.n - 1 DO
    d := PlsPaths.Abspath(dirs.items[i]);
    IF ~Member(seen, d) THEN
      Ropes.AppendPiece(seen, d);
      PlsFiles.ListKept(d, names);
      FOR j := 0 TO names.n - 1 DO
        path := PlsPaths.Join(d, names.items[j]);
        IF IsSource(names.items[j]) & PlsFiles.IsFile(path) THEN Add(path) END
      END
    END
  END
END Sources;

PROCEDURE ModuleKey*(p: Project; module, fromPath: Rope): Rope;
(* module_key: which module poc takes for module, imported by the module
   at fromPath (NIL for none): "library:M" for a library's, the path of
   its source, or "none:M" when it has none *)
VAR dir, path: Rope;
BEGIN
  IF LibraryOf(p, module) # NIL THEN RETURN Ropes.Cat(Ropes.FromString("library:"), module) END;
  IF fromPath # NIL THEN dir := PlsPaths.Dirname(fromPath) ELSE dir := NIL END;
  path := Locate(p, module, dir);
  IF path # NIL THEN RETURN path END;
  RETURN Ropes.Cat(Ropes.FromString("none:"), module)
END ModuleKey;

PROCEDURE UsersOf*(p: Project; key: Rope; VAR users: Ropes.PieceList);
(* users_of: the sources of the project's modules that import the module
   key (as ModuleKey gives it) directly or through others, and its own
   source: those that can name what it declares *)
(* Unlike pocls, it keeps each ModuleKey it finds for the call, by the
   importer's directory and the module: Locate's path ropes cost more in
   Oberon-2 than Python's os.path does (D4.8b). *)
TYPE Keys = POINTER TO RECORD (RopeTables.EntryDesc) keys: Ropes.PieceList END;
  Known = POINTER TO RECORD (RopeTables.EntryDesc) moduleKey: Rope END;
VAR sources: Ropes.PieceList; imports, known, reached: RopeTables.Table; i, j: LONGINT;
    text, dir, which: Rope; h: PlsScanner.Header; k: Keys; e: RopeTables.Entry;
    kn: Known; mark: RopeTables.Entry; grew: BOOLEAN;
BEGIN
  Sources(p, sources);
  imports := RopeTables.New(NIL); known := RopeTables.New(NIL);
  FOR i := 0 TO sources.n - 1 DO
    text := TextOf(p, sources.items[i]);
    IF text # NIL THEN
      PlsScanner.ParseHeader(text, h);
      NEW(k); Ropes.ClearList(k.keys);
      dir := Ropes.AppendString(PlsPaths.Dirname(sources.items[i]), " ");
      FOR j := 0 TO h.count - 1 DO
        which := Ropes.Cat(dir, h.imports[j].module);
        e := RopeTables.Find(known, which);
        IF e = NIL THEN
          NEW(kn); kn.moduleKey := ModuleKey(p, h.imports[j].module, sources.items[i]);
          RopeTables.Put(known, which, kn); e := kn
        END;
        Ropes.AppendPiece(k.keys, e(Known).moduleKey)
      END;
      RopeTables.Put(imports, sources.items[i], k)
    END
  END;
  reached := RopeTables.New(NIL); NEW(mark); RopeTables.Put(reached, key, mark);
  Ropes.ClearList(users);
  IF RopeTables.Find(imports, key) # NIL THEN Ropes.AppendPiece(users, key) END;
  REPEAT
    grew := FALSE;
    e := RopeTables.First(imports);
    WHILE e # NIL DO
      IF RopeTables.Find(reached, e.key) = NIL THEN
        j := 0;
        WHILE (j < e(Keys).keys.n) & (RopeTables.Find(reached, e(Keys).keys.items[j]) = NIL) DO INC(j) END;
        IF j < e(Keys).keys.n THEN
          NEW(mark); RopeTables.Put(reached, e.key, mark); Ropes.AppendPiece(users, e.key); grew := TRUE
        END
      END;
      e := RopeTables.Next(e)
    END
  UNTIL ~grew
END UsersOf;

PROCEDURE IndexFor*(p: Project; path: Rope): PlsIndex.Index;
(* index_for: the name index of the module at path (its editor text if
   it is open), checking it if the last check was not of this text; its
   messages are not kept *)
VAR text: Rope; found: PlsIndex.Index; r: Result;
BEGIN
  text := TextOf(p, path);
  IF (text = NIL) OR ~p.hasIndex THEN RETURN NIL END;
  found := IndexOf(p, path, text);
  IF (found = NIL) & p.readOnly THEN p.wanted := TRUE
  ELSIF found = NIL THEN
    ForgetCheck(p, path);
    Check(p, path, r);
    found := IndexOf(p, path, text)
  END;
  RETURN found
END IndexFor;

(* -- interfaces, as poc -show-module prints them *)

PROCEDURE ShowModule*(p: Project; module, fromPath: Rope): Rope;
(* show_module: poc -show-module's text for module, NIL if poc finds
   none. Kept by the interface poc reads, which another server sharing
   the cache may rewrite; a failure is not kept, so the next hover asks
   poc again. *)
VAR text, fromDir, library, sym, hash, key: Rope; r: Result; chain, done, args: Ropes.PieceList;
    e: RopeTables.Entry; t: TextEntry; run: PlsRun.Result; b: Ropes.Builder;
BEGIN
  IF p.readOnly THEN p.wanted := TRUE; RETURN NIL END;   (* it may write interfaces *)
  IF fromPath # NIL THEN
    text := TextOf(p, fromPath);
    IF text # NIL THEN
      InitResult(r);
      Ropes.ClearList(chain); Ropes.AppendPiece(chain, fromPath); Ropes.ClearList(done);
      StartLocating(p);
      IF ~WriteInterfaces(p, fromPath, text, r, chain, done, RopeTables.New(NIL)) THEN
        SaveModules(p); RETURN NIL
      END;
      SaveModules(p)
    END;
    fromDir := PlsPaths.Dirname(fromPath)
  ELSE fromDir := NIL
  END;
  library := LibraryOf(p, module);
  IF library # NIL THEN sym := PlsPaths.Join(library, Ropes.AppendString(module, ".sym"))
  ELSIF (fromDir = NIL) OR (Ropes.Length(fromDir) = 0) THEN sym := SymOf(p, module, Locate(p, module, NIL))
  ELSE sym := SymOf(p, module, Locate(p, module, fromDir))
  END;
  hash := PlsFiles.Hash(sym);
  Ropes.StartBuilder(b);
  Ropes.PutRope(b, module); Ropes.PutChar(b, 0X); Ropes.PutRope(b, fromDir); Ropes.PutChar(b, 0X);
  Ropes.PutRope(b, hash);
  key := Ropes.Built(b);
  e := RopeTables.Find(p.showCache, key);
  IF e # NIL THEN RETURN e(TextEntry).text END;
  InitResult(r);
  Ropes.ClearList(args);
  Ropes.AppendPiece(args, Ropes.FromString("-show-module"));
  Ropes.AppendPiece(args, module);
  IF ~Run(p, args, p.emptyDir, run, r, FALSE) OR (run.status # 0) THEN RETURN NIL END;
  NEW(t); t.text := run.out; RopeTables.Put(p.showCache, key, t);
  RETURN run.out
END ShowModule;

PROCEDURE InterfaceFile*(p: Project; module, fromPath: Rope; VAR path, text: Rope): BOOLEAN;
(* interface_file: a read-only file holding module's interface, as poc
   -show-module prints it, for a module with no source to go to (one
   from a library): its path and its text; FALSE if poc finds no module *)
VAR shown, d, old, new, fromDir: Rope;
BEGIN
  shown := ShowModule(p, module, fromPath);
  IF shown = NIL THEN RETURN FALSE END;
  text := Ropes.Cat(Ropes.FromString(Mark), module);
  text := Ropes.AppendString(text, "'s interface, from poc -show-module; its source was not found. *)");
  text := Ropes.Cat(Ropes.AppendChar(text, 0AX), shown);
  IF fromPath # NIL THEN fromDir := PlsPaths.Dirname(fromPath) ELSE fromDir := NIL END;
  d := PlsPaths.Join(PlsPaths.JoinString(p.base, "interfaces"), Ropes.Substring(HashOf(fromDir), 0, 16));
  path := PlsPaths.Join(d, Ropes.AppendString(module, ".Def"));
  IF PlsFiles.Read(path, old) & Ropes.Equal(old, text) THEN RETURN TRUE END;
  IF ~PlsFiles.MakeDirs(d) THEN RETURN FALSE END;
  new := Ropes.Cat(Ropes.AppendString(path, ".new-"), Ropes.FromInt(Platform.PID));
  IF ~PlsFiles.WriteMode(new, text, 292) (* 444 octal *) OR ~PlsFiles.Rename(new, path) THEN
    IF PlsFiles.Remove(new) THEN END;
    RETURN FALSE
  END;
  RETURN TRUE
END InterfaceFile;

PROCEDURE InterfaceLines*(interface: Rope): Ropes.Pieces;
(* interface.splitlines(), for poc's text: split at newlines, with no
   empty last line for a final newline *)
VAR nl: ARRAY 2 OF CHAR; n: LONGINT;
BEGIN
  n := Ropes.Length(interface);
  IF (n > 0) & (Ropes.Fetch(interface, n - 1) = 0AX) THEN interface := Ropes.Substring(interface, 0, n - 1) END;
  nl[0] := 0AX; nl[1] := 0X;
  RETURN Ropes.SplitArray(interface, nl)
END InterfaceLines;

PROCEDURE Spaces(line: Rope; i: LONGINT): LONGINT;
(* the end of the white space at i *)
VAR n: LONGINT;
BEGIN
  n := Ropes.Length(line);
  WHILE (i < n) & IsSpace(Ropes.Fetch(line, i)) DO INC(i) END;
  RETURN i
END Spaces;

PROCEDURE Word(line: Rope; i: LONGINT): LONGINT;
(* the end of the \w characters at i *)
VAR n: LONGINT;
BEGIN
  n := Ropes.Length(line);
  WHILE (i < n) & IsWordChar(Ropes.Fetch(line, i)) DO INC(i) END;
  RETURN i
END Word;

PROCEDURE AnyOf(line: Rope; i: LONGINT; set: ARRAY OF CHAR): BOOLEAN;
(* line[i] is one of set's characters *)
VAR c: CHAR; j: LONGINT;
BEGIN
  IF i >= Ropes.Length(line) THEN RETURN FALSE END;
  c := Ropes.Fetch(line, i); j := 0;
  WHILE (j < LEN(set)) & (set[j] # 0X) DO
    IF set[j] = c THEN RETURN TRUE END;
    INC(j)
  END;
  RETURN FALSE
END AnyOf;

PROCEDURE Declares(line: Rope; VAR start, end: LONGINT): BOOLEAN;
(* _DECLARED, ^\s+(\w+)[*-]?\s*[,:=]: the name is line[start .. end-1] *)
VAR i: LONGINT;
BEGIN
  start := Spaces(line, 0);
  IF start = 0 THEN RETURN FALSE END;
  end := Word(line, start);
  IF end = start THEN RETURN FALSE END;
  i := end;
  IF AnyOf(line, i, "*-") THEN INC(i) END;
  RETURN AnyOf(line, Spaces(line, i), ",:=")
END Declares;

PROCEDURE ProcedureName(line: Rope; VAR start, end: LONGINT): BOOLEAN;
(* _PROCEDURE, ^\s+PROCEDURE\s*(\w+)[*-]?: not a type-bound one *)
VAR i: LONGINT;
BEGIN
  i := Spaces(line, 0);
  IF (i = 0) OR ~Ropes.MatchAt(line, i, "PROCEDURE") THEN RETURN FALSE END;
  start := Spaces(line, i + 9); end := Word(line, start);
  RETURN end > start
END ProcedureName;

PROCEDURE NameAt(line: Rope; i: LONGINT; name: Rope; VAR column: LONGINT): BOOLEAN;
(* NAME[*-]?\s* at i, its column in column; the next character is left to the caller *)
BEGIN
  column := i;
  RETURN Ropes.MatchAtRope(line, i, name)
END NameAt;

PROCEDURE DeclarationOf(line, name: Rope; VAR column: LONGINT; VAR isProcedure: BOOLEAN): BOOLEAN;
(* _interface_declarations' patterns:
   ^\s+PROCEDURE\s*(?:\([^)]*\)\s* )?(NAME)[*-]?\s*[(;:]  (with no space before the ?), or
   ^(\s+)(NAME)[*-]?\s*[,:=] *)
VAR i, j, close: LONGINT;
BEGIN
  i := Spaces(line, 0);
  IF i = 0 THEN RETURN FALSE END;
  IF Ropes.MatchAt(line, i, "PROCEDURE") THEN
    j := Spaces(line, i + 9);
    IF AnyOf(line, j, "(") THEN
      close := Ropes.IndexChar(line, ")", j);
      IF close >= 0 THEN j := Spaces(line, close + 1) ELSE j := -1 END
    END;
    IF (j >= 0) & NameAt(line, j, name, column) THEN
      j := j + Ropes.Length(name);
      IF AnyOf(line, j, "*-") THEN INC(j) END;
      IF AnyOf(line, Spaces(line, j), "(;:") THEN isProcedure := TRUE; RETURN TRUE END
    END
  END;
  IF NameAt(line, i, name, column) THEN
    j := i + Ropes.Length(name);
    IF AnyOf(line, j, "*-") THEN INC(j) END;
    IF AnyOf(line, Spaces(line, j), ",:=") THEN isProcedure := FALSE; RETURN TRUE END
  END;
  RETURN FALSE
END DeclarationOf;

PROCEDURE SectionOf(stripped: Rope): Rope;
(* stripped if it is CONST, TYPE or VAR; else NIL *)
BEGIN
  IF Ropes.EqualString(stripped, "CONST") OR Ropes.EqualString(stripped, "TYPE")
      OR Ropes.EqualString(stripped, "VAR") THEN
    RETURN stripped
  END;
  RETURN NIL
END SectionOf;

PROCEDURE FindDeclaration(interface, name: Rope; VAR line, column: LONGINT; VAR text, section: Rope): BOOLEAN;
(* the first of _interface_declarations: its line index, the line, its
   section keyword (NIL for a procedure), the name's column *)
VAR lines: Ropes.Pieces; i: LONGINT; stripped, current: Rope; isProcedure: BOOLEAN;
BEGIN
  lines := InterfaceLines(interface); current := NIL;
  FOR i := 0 TO LEN(lines^) - 1 DO
    stripped := Ropes.Trim(lines[i]);
    IF SectionOf(stripped) # NIL THEN current := stripped
    ELSIF DeclarationOf(lines[i], name, column, isProcedure) THEN
      line := i; text := lines[i];
      IF isProcedure THEN section := NIL ELSE section := current END;
      RETURN TRUE
    END
  END;
  RETURN FALSE
END FindDeclaration;

PROCEDURE WithoutSemicolon(r: Rope): Rope;
(* r.rstrip(";") *)
VAR n: LONGINT;
BEGIN
  n := Ropes.Length(r);
  WHILE (n > 0) & (Ropes.Fetch(r, n - 1) = ";") DO DEC(n) END;
  RETURN Ropes.Substring(r, 0, n)
END WithoutSemicolon;

PROCEDURE InterfaceNames*(interface: Rope; VAR names, kinds, decls: Ropes.PieceList);
(* interface_names: the names poc -show-module's text declares, each
   with CONST, TYPE, VAR or PROCEDURE and the declaration as written
   there, without its ";". Type-bound procedures, named through their
   receiver's type, are left out. *)
VAR lines: Ropes.Pieces; i, start, end, stop, j: LONGINT; line, stripped, section, decl, kind: Rope;
BEGIN
  Ropes.ClearList(names); Ropes.ClearList(kinds); Ropes.ClearList(decls);
  lines := InterfaceLines(interface); section := NIL;
  FOR i := 0 TO LEN(lines^) - 1 DO
    line := lines[i]; stripped := Ropes.Trim(line);
    IF SectionOf(stripped) # NIL THEN section := stripped
    ELSIF ProcedureName(line, start, end) THEN
      section := NIL;
      Ropes.AppendPiece(names, Ropes.Substring(line, start, end - start));
      Ropes.AppendPiece(kinds, Ropes.FromString("PROCEDURE"));
      Ropes.AppendPiece(decls, WithoutSemicolon(stripped))
    ELSIF ~Ropes.HasPrefix(line, "    ") THEN section := NIL
    ELSIF (section # NIL) & Declares(line, start, end) THEN
      (* re.findall(r"\w+", the text before the first ":" or "=") *)
      decl := WithoutSemicolon(stripped); kind := section;
      stop := 0;
      WHILE (stop < Ropes.Length(stripped)) & ~AnyOf(stripped, stop, ":=") DO INC(stop) END;
      j := 0;
      WHILE j < stop DO
        end := Word(stripped, j);
        IF end > j THEN
          IF end > stop THEN end := stop END;
          Ropes.AppendPiece(names, Ropes.Substring(stripped, j, end - j));
          Ropes.AppendPiece(kinds, kind); Ropes.AppendPiece(decls, decl);
          j := end
        ELSE INC(j)
        END
      END
    END
  END
END InterfaceNames;

PROCEDURE CountWord(VAR b: Ropes.Builder; VAR first: BOOLEAN; n: LONGINT; one, many: ARRAY OF CHAR);
BEGIN
  IF n # 0 THEN
    IF ~first THEN Ropes.PutString(b, ", ") END;
    first := FALSE;
    Ropes.PutInt(b, n); Ropes.PutChar(b, " ");
    IF n = 1 THEN Ropes.PutString(b, one) ELSE Ropes.PutString(b, many) END
  END
END CountWord;

PROCEDURE CountInterface*(interface: Rope): Rope;
(* count_interface: how many constants, types, variables and procedures
   poc -show-module's text declares: "67 constants, 4 types, 4 procedures" *)
VAR lines: Ropes.Pieces; i, consts, types, vars, procs, start, end: LONGINT;
    line, stripped, section: Rope; b: Ropes.Builder; first: BOOLEAN;
BEGIN
  consts := 0; types := 0; vars := 0; procs := 0; section := NIL;
  lines := InterfaceLines(interface);
  FOR i := 0 TO LEN(lines^) - 1 DO
    line := lines[i]; stripped := Ropes.Trim(line);
    IF SectionOf(stripped) # NIL THEN section := stripped
    ELSIF Ropes.HasPrefix(stripped, "PROCEDURE") THEN section := NIL; INC(procs)
    ELSIF (section # NIL) & Ropes.HasPrefix(line, "    ") & Declares(line, start, end) THEN
      IF Ropes.EqualString(section, "CONST") THEN INC(consts)
      ELSIF Ropes.EqualString(section, "TYPE") THEN INC(types)
      ELSE INC(vars)
      END
    ELSIF ~Ropes.HasPrefix(line, "    ") THEN section := NIL
    END
  END;
  Ropes.StartBuilder(b); first := TRUE;
  CountWord(b, first, consts, "constant", "constants");
  CountWord(b, first, types, "type", "types");
  CountWord(b, first, vars, "variable", "variables");
  CountWord(b, first, procs, "procedure", "procedures");
  IF first THEN RETURN Ropes.FromString("nothing exported") END;
  RETURN Ropes.Built(b)
END CountInterface;

PROCEDURE CloseSection(VAR out: Ropes.PieceList; VAR section: Rope; VAR names: Ropes.PieceList);
(* summarize_interface's close() *)
VAR b: Ropes.Builder; i: LONGINT;
BEGIN
  IF section # NIL THEN
    Ropes.StartBuilder(b); Ropes.PutString(b, "  "); Ropes.PutRope(b, section); Ropes.PutChar(b, " ");
    i := 0;
    WHILE (i < names.n) & (i < summaryNames) DO
      IF i > 0 THEN Ropes.PutString(b, ", ") END;
      Ropes.PutRope(b, names.items[i]); INC(i)
    END;
    IF names.n > summaryNames THEN
      (* ", … (* N in all *)" *)
      Ropes.PutString(b, ", "); Ropes.PutChar(b, 0E2X); Ropes.PutChar(b, 80X); Ropes.PutChar(b, 0A6X);
      Ropes.PutString(b, " (* "); Ropes.PutInt(b, names.n); Ropes.PutString(b, " in all *)")
    END;
    Ropes.AppendPiece(out, Ropes.Built(b));
    section := NIL
  END
END CloseSection;

PROCEDURE SummarizeInterface*(interface: Rope): Rope;
(* summarize_interface: poc -show-module's text for a hover. Its first
   line, all that some clients show at once, also says how many of each
   kind of name the module exports. The rest is the text whole if
   short; else each CONST, TYPE and VAR section as one line of its names
   (the first few, and how many), and the procedures' headings (the
   first summaryProcedures). *)
VAR lines: Ropes.Pieces; n, i, procedures, start, end: LONGINT; out, names: Ropes.PieceList;
    line, stripped, section, first: Rope; nl: ARRAY 2 OF CHAR; skip: BOOLEAN;
BEGIN
  n := Ropes.Length(interface);
  WHILE (n > 0) & (Ropes.Fetch(interface, n - 1) = 0AX) DO DEC(n) END;
  lines := InterfaceLines(Ropes.Substring(interface, 0, n));
  nl[0] := 0AX; nl[1] := 0X;
  IF (n > 0) & Ropes.HasPrefix(lines[0], "MODULE ") THEN
    first := Ropes.AppendString(lines[0], "  (* ");
    first := Ropes.Cat(first, CountInterface(interface));
    lines[0] := Ropes.AppendString(first, " *)")
  END;
  IF n = 0 THEN RETURN NIL END;
  Ropes.ClearList(out);
  IF LEN(lines^) <= summaryLines THEN
    FOR i := 0 TO LEN(lines^) - 1 DO Ropes.AppendPiece(out, lines[i]) END;
    RETURN Ropes.JoinList(out, nl)
  END;
  section := NIL; procedures := 0;
  FOR i := 0 TO LEN(lines^) - 1 DO
    line := lines[i]; stripped := Ropes.Trim(line); skip := FALSE;
    IF SectionOf(stripped) # NIL THEN
      CloseSection(out, section, names);
      section := stripped; Ropes.ClearList(names); skip := TRUE
    ELSIF section # NIL THEN
      IF Declares(line, start, end) & Ropes.HasPrefix(line, "    ") THEN
        Ropes.AppendPiece(names, Ropes.Substring(line, start, end - start)); skip := TRUE
      ELSE CloseSection(out, section, names)
      END
    END;
    IF ~skip THEN
      IF Ropes.HasPrefix(stripped, "PROCEDURE") THEN
        INC(procedures);
        skip := procedures > summaryProcedures
      ELSIF Ropes.HasPrefix(stripped, "END ") & (procedures > summaryProcedures) THEN
        Ropes.AppendPiece(out, Ropes.AppendString(Ropes.Cat(Ropes.FromString("  (* and "),
          Ropes.FromInt(procedures - summaryProcedures)), " more procedures *)"))
      END;
      IF ~skip THEN Ropes.AppendPiece(out, line) END
    END
  END;
  CloseSection(out, section, names);
  RETURN Ropes.JoinList(out, nl)
END SummarizeInterface;

PROCEDURE DeclarationInInterface*(interface, name: Rope): Rope;
(* declaration_in_interface: the declaration of name in poc
   -show-module's text, under the keyword of its section: "PROCEDURE
   P*(x: INTEGER): INTEGER;" or "CONST max* = 10;"; NIL if none *)
VAR line, column: LONGINT; text, section: Rope;
BEGIN
  IF ~FindDeclaration(interface, name, line, column, text, section) THEN RETURN NIL END;
  text := Ropes.Trim(text);
  IF section = NIL THEN RETURN text END;
  RETURN Ropes.Cat(Ropes.AppendChar(section, " "), text)
END DeclarationInInterface;

PROCEDURE DeclarationPosition*(interface, name: Rope; VAR line, column: LONGINT): BOOLEAN;
(* declaration_position: where name is declared in poc -show-module's
   text, both 0-based, the column in bytes *)
VAR text, section: Rope;
BEGIN RETURN FindDeclaration(interface, name, line, column, text, section)
END DeclarationPosition;

END PlsPoc.
