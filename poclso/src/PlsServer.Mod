MODULE PlsServer; (* The LSP server: the loop, the lifecycle, the documents, the diagnostics *)

(* Ported from pocls/server.py at fdb3ce5: Server's loop, dispatch,
   settings, lifecycle, the document notifications, the checks and
   their diagnostics (D4.4).
   From server.py at 8b9110c (D4.6): hover, definition, documentSymbol,
   completion and signatureHelp, by the scanner and poc -show-module.
   From server.py at 8b9110c (D4.7): poc's name index for hover,
   definition and documentSymbol, references, documentHighlight,
   prepareRename, rename, the command pocls.renameAcrossProject,
   workspace/symbol, indexing while idle and the file watchers.
   With server.py in the same commit (E4): the workspace folders.
   With server.py in the same commit (E5): the workspace in the
   settings, and the log line "libraries from source".
   With server.py in the same commit (E6): a check stopped by a message
   that makes it useless, _makes_useless, and the log line "cancelled".
   D4.9, not in pocls: while poc runs, requests that need no poc
   (documentSymbol, and hover, definition and completion when what is
   kept answers them) are answered (AnswerEarly); the rest wait.
   Columns inside are bytes, as in PlsScanner. *)

IMPORT Ropes, RopeTables, Json, Clocks, PlsStop,
  PlsLog, PlsRpc, PlsPoc, PlsPaths, PlsUris, PlsFiles, PlsPositions, PlsScanner, PlsMembers,
  PlsIndex, PlsSymbols;

CONST
  Version* = "0.1.0";

  MethodNotFound = -32601;
  InvalidParams = -32602;
  NotInitialized = -32002;
  InvalidRequest = -32600;
  RequestFailed = -32803;

  RenameAcross = "pocls.renameAcrossProject";   (* RENAME_ACROSS, and _RENAME_ANNOTATION *)
  SourcePattern = "*.{Mod,mod}";

  MaxDelay = 2000000000;    (* ns: checks wait for a pause in messages no longer than this *)
  Slice = 200;              (* ms: the longest wait, so a stop request is seen *)

  (* UNIVERSE_TYPES, ..., KEYWORDS: sorted *)
  UniverseTypes = "BOOLEAN CARDINAL CHAR HUGECARD HUGEINT INTEGER LONGCARD LONGINT LONGREAL REAL SET SHORTCARD SHORTINT";
  UniverseConstants = "FALSE TRUE";
  UniverseProcedures = "ABS ASH ASSERT CAP CHR COPY DEC ENTIER EXCL HALT INC INCL LEN LONG MAX MIN NEW ODD ORD SHORT SIZE VAL";
  SystemTypes = "ADDRESS BYTE CARD CARD16 CARD32 CARD64 CARD8 INT16 INT32 INT64 INT8 PTR SET32 SET64";
  SystemProcedures = "ADR BIT GET LSH MOVE NEW PUT ROT VAL";
  Keywords = "ARRAY BEGIN BY CASE CONST DIV DO ELSE ELSIF END EXIT FOR IF IMPORT IN IS LOOP MOD MODULE NIL OF OR POINTER PROCEDURE RECORD REPEAT RETURN THEN TO TYPE UNTIL VAR WHILE WITH";

TYPE
  Rope = Ropes.Rope;

  Document = POINTER TO DocumentDesc;
  DocumentDesc = RECORD
    uri, path, text: Rope;
    version: HUGEINT;
    next: Document
  END;

  Handler = PROCEDURE (params: Json.Value): Json.Value;
  HandlerEntry = POINTER TO RECORD (RopeTables.EntryDesc) handler: Handler END;
  Mark = POINTER TO RECORD (RopeTables.EntryDesc) END;

  (* a predeclared procedure's headings *)
  Headings = POINTER TO RECORD (RopeTables.EntryDesc) forms: Ropes.PieceList END;
  Longs = POINTER TO ARRAY OF LONGINT;

  (* _resolver: reads the modules the module at path imports *)
  ServerResolver = POINTER TO RECORD (PlsMembers.ResolverDesc)
    path: Rope;
    loaded: RopeTables.Table        (* module -> Loaded *)
  END;
  Loaded = POINTER TO RECORD (RopeTables.EntryDesc) context: PlsMembers.Context END;

  (* a SymbolInformation kept, written as JSON only into a reply: as
     JSON objects each took about 1.3 KB, 17 MB for pofltk's. Unlike
     pocls, which keeps the JSON (E10). *)
  WsSymbol = RECORD
    name, container: Rope;          (* container NIL for none *)
    kind: LONGINT;
    line1, char1, line2, char2: LONGINT   (* the client's *)
  END;
  WsSymbols = POINTER TO ARRAY OF WsSymbol;

  (* outlines[path]: what workspace/symbol made of a module *)
  Outlined = POINTER TO RECORD (RopeTables.EntryDesc)
    text: Rope;
    index: PlsIndex.Index;
    uri: Rope;
    symbols: WsSymbols; n: LONGINT; (* symbols[0 .. n-1] *)
    hasStamp: BOOLEAN;
    stamp: PlsFiles.Stamp           (* the file's, if it was read *)
  END;

  (* a workspace/symbol reply: outlined[k].symbols[index[k]] for k
     below n, written straight from the records (E10) *)
  WsMatches = POINTER TO ARRAY OF Outlined;
  WsReply = POINTER TO RECORD (Json.WriterDesc)
    outlined: WsMatches; index: Longs; n: LONGINT
  END;

  (* the places a rename changes in one module: (line, start, end), sorted *)
  Places = POINTER TO RECORD (RopeTables.EntryDesc)
    line, start, end: Longs;
    n: LONGINT
  END;

  (* _family_across's: a target, the module declaring it, its index, its declaration *)
  FamilyMember = POINTER TO RECORD
    target: PlsIndex.Target;
    path: Rope;
    index: PlsIndex.Index;
    decl: PlsIndex.Decl;
    next: FamilyMember
  END;

VAR
  handlers: RopeTables.Table;
  documents: Document;              (* in the order opened *)
  encoding: INTEGER;
  root: Rope;                       (* the first workspace folder; NIL if none *)
  folders: Ropes.PieceList;         (* the workspace folders (E4) *)
  initOptions, clientSettings: Json.Object;
  settings: PlsPoc.Settings;
  debounceMs: LONGINT;
  cacheRoot: Rope;
  project-: PlsPoc.Project;
  initialized, shutdownRequested: BOOLEAN;
  pending: Ropes.PieceList;         (* URIs to check, in order *)
  hasDeadline: BOOLEAN;
  deadline: HUGEINT;                (* Clocks.Monotonic's ns *)
  (* the document being checked, and the sources it imports, worked out
     when first needed (readsKnown), for MakesUseless (E6) *)
  checking: Document;
  reads: Ropes.PieceList;
  readsKnown: BOOLEAN;
  (* D4.9: a request answered while poc runs is being handled (early),
     and the request at the head of the queue that could not be, for it
     needed poc (deferred): it waits for the end of the run *)
  early: BOOLEAN;
  deferred: Json.Value;
  published, warned: RopeTables.Table;
  (* bad params of the message being handled *)
  bad: BOOLEAN;
  badMessage: Rope;
  predeclaredHeadings, systemHeadings: RopeTables.Table;   (* name -> Headings *)
  (* RequestFailed: the request cannot be done, and why *)
  failed: BOOLEAN;
  failMessage: Rope;
  clientCaps: Json.Object;          (* the client's capabilities, from initialize *)
  requestsSent: LONGINT;
  outlines: RopeTables.Table;       (* path -> Outlined *)
  (* indexing the project's modules that are not open while idle, so
     that references across them do not wait for it *)
  backgroundIndex, warmNeeded: BOOLEAN;
  warmQueue: Ropes.PieceList;       (* those still to index *)
  watching: Rope;                   (* the file watchers registered with the client, as JSON; NIL if none *)

(* -- reading params *)

PROCEDURE Bad(what: ARRAY OF CHAR);
BEGIN
  IF ~bad THEN bad := TRUE; badMessage := Ropes.FromString(what) END
END Bad;

PROCEDURE AsObject(v: Json.Value): Json.Object;
BEGIN
  IF (v # NIL) & (v IS Json.Object) THEN RETURN v(Json.Object) END;
  RETURN NIL
END AsObject;

PROCEDURE Field(o: Json.Object; key: ARRAY OF CHAR): Json.Value;
(* o's field key, NIL if none or o is none *)
BEGIN
  IF o = NIL THEN RETURN NIL END;
  RETURN o.Get(key)
END Field;

PROCEDURE ObjectField(o: Json.Object; key: ARRAY OF CHAR): Json.Object;
BEGIN RETURN AsObject(Field(o, key))
END ObjectField;

PROCEDURE StringOf(v: Json.Value): Rope;
(* a string's value, NIL if v is not a string *)
BEGIN
  IF (v # NIL) & (v IS Json.String) THEN
    IF v(Json.String).value = NIL THEN RETURN Ropes.FromString("") END;
    RETURN v(Json.String).value
  END;
  RETURN NIL
END StringOf;

PROCEDURE StringField(o: Json.Object; key: ARRAY OF CHAR): Rope;
BEGIN RETURN StringOf(Field(o, key))
END StringField;

PROCEDURE NeedString(o: Json.Object; key: ARRAY OF CHAR): Rope;
VAR s: Rope;
BEGIN
  s := StringField(o, key);
  IF s = NIL THEN Bad("a string is missing"); s := Ropes.FromString("") END;
  RETURN s
END NeedString;

PROCEDURE NumberOf(v: Json.Value; default: LONGREAL): LONGREAL;
BEGIN
  IF (v # NIL) & (v IS Json.Number) THEN
    IF v(Json.Number).integral THEN RETURN v(Json.Number).int END;
    RETURN v(Json.Number).real
  END;
  RETURN default
END NumberOf;

PROCEDURE Truthy(v: Json.Value): BOOLEAN;
(* Python's bool of a JSON value *)
BEGIN
  IF v = NIL THEN RETURN FALSE
  ELSIF v IS Json.Bool THEN RETURN v(Json.Bool).value
  ELSIF v IS Json.Number THEN RETURN NumberOf(v, 0) # 0
  ELSIF v IS Json.String THEN RETURN Ropes.Length(v(Json.String).value) > 0
  ELSIF v IS Json.Array THEN RETURN v(Json.Array).length > 0
  ELSIF v IS Json.Object THEN RETURN v(Json.Object).length > 0
  END;
  RETURN FALSE
END Truthy;

(* -- output *)

PROCEDURE Send(m: Json.Object);
BEGIN m.PutStr("jsonrpc", "2.0"); PlsRpc.Write(m)
END Send;

PROCEDURE Notify(method: ARRAY OF CHAR; params: Json.Value);
VAR m: Json.Object;
BEGIN
  m := Json.NewObject(); m.PutStr("method", method); m.Put("params", params); Send(m)
END Notify;

PROCEDURE SendError(id: Json.Value; code: LONGINT; message: Rope);
VAR m, e: Json.Object;
BEGIN
  m := Json.NewObject(); m.Put("id", id);
  e := Json.NewObject(); e.PutInt("code", code); e.PutRope("message", message);
  m.Put("error", e); Send(m)
END SendError;

PROCEDURE Request(method: ARRAY OF CHAR; params: Json.Value);
(* sends a request to the client; its answer is only logged *)
VAR m: Json.Object;
BEGIN
  INC(requestsSent);
  m := Json.NewObject();
  m.PutRope("id", Ropes.Cat(Ropes.FromString("pocls-"), Ropes.FromInt(requestsSent)));
  m.PutStr("method", method); m.Put("params", params);
  Send(m)
END Request;

PROCEDURE Fail(message: Rope);
(* raise RequestFailed(message): the handler answers with this error *)
BEGIN
  IF ~failed THEN failed := TRUE; failMessage := message END
END Fail;

PROCEDURE Show(message: Rope);
(* tells the user once, as an error, and logs it *)
VAR p: Json.Object; mark: Mark;
BEGIN
  IF RopeTables.Find(warned, message) = NIL THEN
    NEW(mark); RopeTables.Put(warned, message, mark);
    p := Json.NewObject(); p.PutInt("type", 1);
    p.PutRope("message", Ropes.Cat(Ropes.FromString("pocls: "), message));
    Notify("window/showMessage", p)
  END;
  PlsLog.Log(message)
END Show;

(* -- documents *)

PROCEDURE DocumentOf(uri: Rope): Document;
VAR d: Document;
BEGIN
  d := documents;
  WHILE (d # NIL) & ~Ropes.Equal(d.uri, uri) DO d := d.next END;
  RETURN d
END DocumentOf;

PROCEDURE AddDocument(doc: Document);
VAR d: Document;
BEGIN
  doc.next := NIL;
  IF documents = NIL THEN documents := doc
  ELSE
    d := documents;
    WHILE d.next # NIL DO d := d.next END;
    d.next := doc
  END
END AddDocument;

PROCEDURE RemoveDocument(doc: Document);
VAR d: Document;
BEGIN
  IF documents = doc THEN documents := doc.next
  ELSE
    d := documents;
    WHILE (d # NIL) & (d.next # doc) DO d := d.next END;
    IF d # NIL THEN d.next := doc.next END
  END
END RemoveDocument;

PROCEDURE IsOpen(path: Rope): BOOLEAN;
VAR d: Document;
BEGIN
  d := documents;
  WHILE (d # NIL) & ~Ropes.Equal(d.path, path) DO d := d.next END;
  RETURN d # NIL
END IsOpen;

PROCEDURE UriOf(path: Rope): Rope;
VAR d: Document;
BEGIN
  d := documents;
  WHILE d # NIL DO
    IF Ropes.Equal(d.path, path) THEN RETURN d.uri END;
    d := d.next
  END;
  RETURN PlsUris.FromPath(path)
END UriOf;

PROCEDURE SameAsFile(path, text: Rope): BOOLEAN;
VAR file: Rope;
BEGIN RETURN PlsFiles.Read(path, file) & Ropes.Equal(file, text)
END SameAsFile;

(* -- settings *)

PROCEDURE Repr(r: Rope): Rope;
(* Python's repr of a string, for the usual ones *)
BEGIN
  IF Ropes.IndexChar(r, "'", 0) >= 0 THEN
    RETURN Ropes.AppendChar(Ropes.Cat(Ropes.FromChar(22X), r), 22X)
  END;
  RETURN Ropes.AppendChar(Ropes.Cat(Ropes.FromChar("'"), r), "'")
END Repr;

PROCEDURE ReprList(VAR l: Ropes.PieceList): Rope;
VAR b: Ropes.Builder; i: LONGINT;
BEGIN
  Ropes.StartBuilder(b); Ropes.PutChar(b, "[");
  FOR i := 0 TO l.n - 1 DO
    IF i > 0 THEN Ropes.PutString(b, ", ") END;
    Ropes.PutRope(b, Repr(l.items[i]))
  END;
  Ropes.PutChar(b, "]");
  RETURN Ropes.Built(b)
END ReprList;

PROCEDURE SameList(VAR a, b: Ropes.PieceList): BOOLEAN;
VAR i: LONGINT;
BEGIN
  IF a.n # b.n THEN RETURN FALSE END;
  FOR i := 0 TO a.n - 1 DO IF ~Ropes.Equal(a.items[i], b.items[i]) THEN RETURN FALSE END END;
  RETURN TRUE
END SameList;

PROCEDURE InList(VAR l: Ropes.PieceList; r: Rope): BOOLEAN;
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO l.n - 1 DO IF Ropes.Equal(l.items[i], r) THEN RETURN TRUE END END;
  RETURN FALSE
END InList;

PROCEDURE SameRope(a, b: Rope): BOOLEAN;
(* NIL only for NIL *)
BEGIN RETURN (a = NIL) & (b = NIL) OR (a # NIL) & (b # NIL) & Ropes.Equal(a, b)
END SameRope;

PROCEDURE SameSettings(VAR a, b: PlsPoc.Settings): BOOLEAN;
BEGIN
  RETURN Ropes.Equal(a.poc, b.poc) & SameList(a.importPath, b.importPath)
    & SameList(a.arguments, b.arguments) & (a.timeoutMs = b.timeoutMs) & (a.strict = b.strict)
    & SameList(a.workspace, b.workspace)
END SameSettings;

PROCEDURE Merge(into, from: Json.Object);
VAR it: Json.PairIter; key: Rope; v: Json.Value;
BEGIN
  IF from = NIL THEN RETURN END;
  from.Pairs(it);
  WHILE it.Next(key, v) DO into.Set(key, v) END
END Merge;

PROCEDURE Absolute(base, p: Rope): Rope;
BEGIN RETURN PlsPaths.Normpath(PlsPaths.Join(base, PlsPaths.Expanduser(p)))
END Absolute;

PROCEDURE ^ Probe(): BOOLEAN;

PROCEDURE ApplySettings(): BOOLEAN;
(* reads the settings again; TRUE if they changed *)
VAR merged: Json.Object; config, text, base, a, cache, newCache, xdg: Rope; v: Json.Value;
    err: Json.Error; s: PlsPoc.Settings; arr: Json.Array; i: LONGINT; args: Ropes.PieceList;
    strict: BOOLEAN; d: Document; b: Ropes.Builder;
BEGIN
  merged := Json.NewObject();
  IF root # NIL THEN
    config := PlsPaths.JoinString(root, ".pocls.json");
    IF PlsFiles.Read(config, text) THEN
      IF Json.Parse(text, v, err) & (v IS Json.Object) THEN Merge(merged, v(Json.Object))
      ELSE
        Ropes.StartBuilder(b); Ropes.PutString(b, "cannot read "); Ropes.PutRope(b, config);
        Ropes.PutString(b, ": ");
        IF err # NIL THEN Ropes.PutRope(b, err.msg) ELSE Ropes.PutString(b, "not an object") END;
        Show(Ropes.Built(b))
      END
    END
  END;
  Merge(merged, initOptions);
  Merge(merged, clientSettings);

  IF root # NIL THEN base := root ELSE base := PlsPaths.Cwd() END;
  s.poc := StringField(merged, "poc");
  IF (s.poc = NIL) OR (Ropes.Length(s.poc) = 0) THEN s.poc := Ropes.FromString("poc") END;
  Ropes.ClearList(s.importPath);
  v := Field(merged, "importPath");
  IF (v # NIL) & (v IS Json.Array) THEN
    arr := v(Json.Array);
    FOR i := 0 TO arr.length - 1 DO
      a := StringOf(arr.Item(i));
      IF a # NIL THEN Ropes.AppendPiece(s.importPath, Absolute(base, a)) END
    END
  END;
  (* each workspace folder is a root of the import path, after
     importPath, so its modules can import each other's (E4) *)
  FOR i := 0 TO folders.n - 1 DO
    IF ~InList(s.importPath, folders.items[i]) THEN Ropes.AppendPiece(s.importPath, folders.items[i]) END
  END;
  Ropes.ClearList(s.workspace);
  IF root # NIL THEN Ropes.AppendPiece(s.workspace, root) END;
  FOR i := 0 TO folders.n - 1 DO
    IF ~SameRope(folders.items[i], root) THEN Ropes.AppendPiece(s.workspace, folders.items[i]) END
  END;
  Ropes.ClearList(args);
  v := Field(merged, "arguments");
  IF (v # NIL) & (v IS Json.Array) THEN
    arr := v(Json.Array);
    FOR i := 0 TO arr.length - 1 DO
      a := StringOf(arr.Item(i));
      IF a = NIL THEN a := Json.ToRope(arr.Item(i)) END;
      IF (i > 0) & (Ropes.EqualString(args.items[i - 1], "-library-path")
                    OR Ropes.EqualString(args.items[i - 1], "-import-path")) THEN
        a := Absolute(base, a)   (* poc runs in other directories *)
      END;
      Ropes.AppendPiece(args, a)
    END
  END;
  strict := Truthy(Field(merged, "strict"));
  Ropes.ClearList(s.arguments);
  FOR i := 0 TO args.n - 1 DO
    IF Ropes.EqualString(args.items[i], "-strict") THEN strict := TRUE
    ELSE Ropes.AppendPiece(s.arguments, args.items[i])
    END
  END;
  s.strict := strict;
  v := Field(merged, "timeout");
  IF Truthy(v) THEN s.timeoutMs := ENTIER(NumberOf(v, 60) * 1000) ELSE s.timeoutMs := 60000 END;
  debounceMs := ENTIER(NumberOf(Field(merged, "debounceMs"), 300));
  backgroundIndex := ~merged.Has("indexInBackground") OR Truthy(Field(merged, "indexInBackground"));
  warmNeeded := TRUE;
  cache := StringField(merged, "cacheDir");
  IF (cache # NIL) & (Ropes.Length(cache) > 0) THEN newCache := Absolute(base, cache)
  ELSE
    xdg := PlsPaths.Getenv("XDG_CACHE_HOME");
    IF (xdg = NIL) OR (Ropes.Length(xdg) = 0) THEN xdg := PlsPaths.Expanduser(Ropes.FromString("~/.cache")) END;
    newCache := PlsPaths.JoinString(xdg, "pocls")
  END;
  IF (project # NIL) & SameSettings(s, settings) & Ropes.Equal(newCache, cacheRoot) THEN
    RETURN FALSE   (* as before: keep what is cached *)
  END;
  settings := s;
  IF (project = NIL) OR ~Ropes.Equal(newCache, cacheRoot) OR ~SameRope(project.root, root) THEN
    IF project # NIL THEN PlsPoc.Close(project) END;
    cacheRoot := newCache;
    project := PlsPoc.NewProject(root, cacheRoot, settings);
    project.cancel := Probe; project.cancelFd := 0
  ELSE
    PlsPoc.Reconfigure(project, settings)
  END;
  d := documents;
  WHILE d # NIL DO PlsPoc.SetOpenText(project, d.path, d.text); d := d.next END;
  Ropes.StartBuilder(b);
  Ropes.PutString(b, "settings: poc="); Ropes.PutRope(b, s.poc);
  Ropes.PutString(b, " import_path="); Ropes.PutRope(b, ReprList(s.importPath));
  Ropes.PutString(b, " arguments="); Ropes.PutRope(b, ReprList(s.arguments));
  Ropes.PutString(b, " strict=");
  IF s.strict THEN Ropes.PutString(b, "True") ELSE Ropes.PutString(b, "False") END;
  Ropes.PutString(b, " cache="); Ropes.PutRope(b, project.base);
  PlsLog.Log(Ropes.Built(b));
  IF project.ownLibraries.n > 0 THEN   (* E5 *)
    Ropes.StartBuilder(b); Ropes.PutString(b, "libraries from source: ");
    FOR i := 0 TO project.ownLibraries.n - 1 DO
      IF i > 0 THEN Ropes.PutString(b, ", ") END;
      Ropes.PutRope(b, project.ownLibraries.items[i])
    END;
    PlsLog.Log(Ropes.Built(b))
  END;
  RETURN TRUE
END ApplySettings;

(* -- checking *)

PROCEDURE Schedule(uri: Rope; atOnce, only: BOOLEAN);
(* checks every open document soon, uri first; only: just uri, and what
   was already waiting *)
VAR order: Ropes.PieceList; i: LONGINT; d: Document;

  PROCEDURE In(u: Rope): BOOLEAN;
  VAR j: LONGINT;
  BEGIN
    FOR j := 0 TO order.n - 1 DO IF Ropes.Equal(order.items[j], u) THEN RETURN TRUE END END;
    RETURN FALSE
  END In;

BEGIN
  Ropes.ClearList(order);
  IF (uri # NIL) & (DocumentOf(uri) # NIL) THEN Ropes.AppendPiece(order, uri) END;
  FOR i := 0 TO pending.n - 1 DO
    IF ~In(pending.items[i]) THEN Ropes.AppendPiece(order, pending.items[i]) END
  END;
  IF ~only THEN
    d := documents;
    WHILE d # NIL DO
      IF ~In(d.uri) THEN Ropes.AppendPiece(order, d.uri) END;
      d := d.next
    END
  END;
  pending := order;
  hasDeadline := TRUE;
  deadline := Clocks.Monotonic();
  IF ~atOnce THEN deadline := deadline + debounceMs * 1000000 END
END Schedule;

PROCEDURE Publish(uri: Rope; diagnostics: Json.Array);
VAR p: Json.Object; doc: Document; mark: Mark;
BEGIN
  IF diagnostics.length = 0 THEN
    IF ~RopeTables.Delete(published, uri) THEN RETURN END
  ELSE NEW(mark); RopeTables.Put(published, uri, mark)
  END;
  p := Json.NewObject(); p.PutRope("uri", uri); p.Put("diagnostics", diagnostics);
  doc := DocumentOf(uri);
  IF doc # NIL THEN p.PutInt("version", doc.version) END;
  Notify("textDocument/publishDiagnostics", p)
END Publish;

PROCEDURE LinesOf(path: Rope): Ropes.Pieces;
VAR text: Rope;
BEGIN
  text := PlsPoc.TextOf(project, path);
  IF text = NIL THEN RETURN NIL END;
  RETURN PlsPositions.SplitLines(text)
END LinesOf;

PROCEDURE LineOf(lines: Ropes.Pieces; ln: LONGINT): Rope;
BEGIN
  IF (lines # NIL) & (ln >= 0) & (ln < LEN(lines^)) THEN RETURN lines[ln] END;
  RETURN Ropes.FromString("")
END LineOf;

PROCEDURE Position(lines: Ropes.Pieces; ln, col: LONGINT): Json.Object;
VAR p: Json.Object;
BEGIN
  p := Json.NewObject(); p.PutInt("line", ln);
  p.PutInt("character", PlsPositions.ToClient(LineOf(lines, ln), col, encoding));
  RETURN p
END Position;

PROCEDURE Range(lines: Ropes.Pieces; line1, col1, line2, col2: LONGINT): Json.Object;
VAR r: Json.Object;
BEGIN
  r := Json.NewObject();
  r.Put("start", Position(lines, line1, col1)); r.Put("end", Position(lines, line2, col2));
  RETURN r
END Range;

PROCEDURE PocRange(lines: Ropes.Pieces; line, column: LONGINT): Json.Object;
(* the range of the word poc's 1-based line and byte column are at *)
VAR ln, n, char, end, rest: LONGINT; text: Rope; w: PlsScanner.Word;
BEGIN
  IF lines = NIL THEN n := 0 ELSE n := LEN(lines^) END;
  ln := line - 1;
  IF ln < 0 THEN ln := 0 END;
  IF ln >= n THEN ln := n - 1; IF ln < 0 THEN ln := 0 END END;
  text := LineOf(lines, ln);
  IF column > 0 THEN char := PlsPositions.PocToColumn(text, column) ELSE char := 0 END;
  end := char + 1;
  IF PlsScanner.WordAt(text, char, w) & (w.start <= char) & (char < w.end) THEN
    end := w.end;
    IF w.onQualifier THEN   (* M.x as a whole *)
      rest := PlsScanner.QualifiedRest(text, end);
      IF rest >= 0 THEN end := rest END
    END
  END;
  IF end > Ropes.Length(text) THEN end := Ropes.Length(text) END;
  IF end <= char THEN end := char END;
  RETURN Range(lines, ln, char, ln, end)
END PocRange;

PROCEDURE SeverityOf(sev: Rope): LONGINT;
BEGIN
  IF Ropes.EqualString(sev, "warning") THEN RETURN 2
  ELSIF Ropes.EqualString(sev, "note") THEN RETURN 3
  END;
  RETURN 1
END SeverityOf;

PROCEDURE ToLsp(d: PlsPoc.Diagnostic; path: Rope): Json.Object;
VAR lines, noteLines: Ropes.Pieces; result, info, location: Json.Object; related: Json.Array;
    message: Rope; n: PlsPoc.Note;
BEGIN
  lines := LinesOf(path);
  result := Json.NewObject();
  result.Put("range", PocRange(lines, d.line, d.column));
  result.PutInt("severity", SeverityOf(d.severity));
  result.PutStr("source", "poc");
  message := d.message;
  related := Json.NewArray();
  n := d.notes;
  WHILE n # NIL DO
    IF Ropes.Equal(n.file, path) THEN noteLines := lines ELSE noteLines := LinesOf(n.file) END;
    IF (n.line > 0) & (noteLines # NIL) & (LEN(noteLines^) > 0) THEN
      location := Json.NewObject();
      location.PutRope("uri", UriOf(n.file));
      location.Put("range", PocRange(noteLines, n.line, n.column));
      info := Json.NewObject(); info.Put("location", location); info.PutRope("message", n.message);
      related.Append(info)
    ELSE
      message := Ropes.Cat(Ropes.AppendChar(message, 0AX), n.message)
    END;
    n := n.next
  END;
  result.PutRope("message", message);
  IF related.length > 0 THEN result.Put("relatedInformation", related) END;
  RETURN result
END ToLsp;

PROCEDURE Misplaced(d: PlsPoc.Diagnostic; doc: Document): Json.Object;
(* a message about a file the client cannot show: put on the IMPORT it
   is about, if one is named in it, else at the start *)
VAR lines: Ropes.Pieces; h: PlsScanner.Header; rng, result: Json.Object; text, message: Rope;
    n: PlsPoc.Note; i: LONGINT; t: PlsScanner.Token; c: Ropes.Chars;
BEGIN
  lines := PlsPositions.SplitLines(doc.text);
  PlsScanner.ParseHeader(doc.text, h);
  rng := Range(lines, 0, 0, 0, 0);
  text := Ropes.CatSep(d.file, " ", d.message);
  n := d.notes;
  WHILE n # NIL DO text := Ropes.CatSep(text, " ", n.message); n := n.next END;
  i := 0;
  LOOP
    IF i >= h.count THEN EXIT END;
    c := Ropes.ToChars(h.imports[i].module);
    IF Ropes.Find(text, c^, 0) >= 0 THEN
      t := h.imports[i].aliasToken;
      rng := Range(lines, t.line, t.column, t.line, t.endColumn);
      EXIT
    END;
    INC(i)
  END;
  message := Ropes.Cat(Ropes.AppendString(PlsPaths.Basename(d.file), ": "), d.message);
  n := d.notes;
  WHILE n # NIL DO message := Ropes.Cat(Ropes.AppendChar(message, 0AX), n.message); n := n.next END;
  result := Json.NewObject();
  result.Put("range", rng);
  result.PutInt("severity", SeverityOf(d.severity));
  result.PutStr("source", "poc");
  result.PutRope("message", message);
  RETURN result
END Misplaced;

PROCEDURE MakesUseless(v: Json.Value): BOOLEAN;
(* _makes_useless: whether the message v makes the check of checking
   useless (E6): an edit of the module checked or of one it imports, or
   its opening or closing, which may change the text poc reads; or one
   that checks every module again or ends the server *)
VAR m, params: Json.Object; method, uri, path: Rope; uris: Ropes.PieceList; a: Json.Array;
    w: Json.Value; i: LONGINT;
BEGIN
  IF ~(v IS Json.Object) THEN RETURN FALSE END;
  m := v(Json.Object);
  method := StringField(m, "method");
  IF method = NIL THEN RETURN FALSE END;
  IF Ropes.EqualString(method, "workspace/didChangeConfiguration")
      OR Ropes.EqualString(method, "workspace/didChangeWorkspaceFolders")
      OR Ropes.EqualString(method, "shutdown") OR Ropes.EqualString(method, "exit") THEN
    RETURN TRUE
  END;
  params := ObjectField(m, "params");
  Ropes.ClearList(uris);
  IF Ropes.EqualString(method, "textDocument/didOpen") OR Ropes.EqualString(method, "textDocument/didChange")
      OR Ropes.EqualString(method, "textDocument/didClose") THEN
    uri := StringField(ObjectField(params, "textDocument"), "uri");
    IF uri # NIL THEN Ropes.AppendPiece(uris, uri) END
  ELSIF Ropes.EqualString(method, "workspace/didChangeWatchedFiles") THEN
    w := Field(params, "changes");
    IF (w # NIL) & (w IS Json.Array) THEN
      a := w(Json.Array);
      FOR i := 0 TO a.length - 1 DO
        uri := StringField(AsObject(a.Item(i)), "uri");
        IF uri # NIL THEN Ropes.AppendPiece(uris, uri) END
      END
    END
  ELSE RETURN FALSE
  END;
  FOR i := 0 TO uris.n - 1 DO
    IF Ropes.Equal(uris.items[i], checking.uri) THEN RETURN TRUE END;
    IF PlsUris.ToPath(uris.items[i], path) THEN
      IF ~readsKnown THEN PlsPoc.ImportedSources(project, checking.path, reads); readsKnown := TRUE END;
      IF InList(reads, path) THEN RETURN TRUE END
    END
  END;
  RETURN FALSE
END MakesUseless;

PROCEDURE CheckDocument(doc: Document): BOOLEAN;
(* checks doc and publishes its messages; FALSE if a message that came
   in meanwhile made the check useless, and it was stopped (E6) *)
VAR started: HUGEINT; r: PlsPoc.Result; b: Ropes.Builder; i: LONGINT;
    mine, theirs: Json.Array; f: PlsPoc.FileDiagnostics; d: PlsPoc.Diagnostic;
BEGIN
  IF Ropes.HasPrefix(doc.text, PlsPoc.Mark) THEN RETURN TRUE END;   (* an interface pocls wrote *)
  started := Clocks.Monotonic();
  checking := doc; readsKnown := FALSE;
  PlsPoc.Check(project, doc.path, r);
  checking := NIL; Ropes.ClearList(reads);
  IF PlsStop.Requested() THEN RETURN TRUE END;
  IF r.cancelled THEN
    Ropes.StartBuilder(b);
    Ropes.PutString(b, "cancelled "); Ropes.PutRope(b, doc.path); Ropes.PutString(b, " after ");
    Ropes.PutRope(b, PlsLog.Seconds(Clocks.Monotonic() - started)); Ropes.PutString(b, " s");
    PlsLog.Log(Ropes.Built(b));
    RETURN FALSE
  END;
  Ropes.StartBuilder(b);
  IF r.unchanged THEN Ropes.PutString(b, "unchanged ") ELSE Ropes.PutString(b, "checked ") END;
  Ropes.PutRope(b, doc.path); Ropes.PutString(b, " in ");
  Ropes.PutRope(b, PlsLog.Seconds(Clocks.Monotonic() - started));
  Ropes.PutString(b, " s (interfaces: ");
  IF r.emitted.n = 0 THEN Ropes.PutString(b, "none") END;
  FOR i := 0 TO r.emitted.n - 1 DO
    IF i > 0 THEN Ropes.PutString(b, ", ") END;
    Ropes.PutRope(b, PlsPaths.Basename(r.emitted.items[i]))
  END;
  Ropes.PutChar(b, ")");
  PlsLog.Log(Ropes.Built(b));
  IF r.failure # NIL THEN Show(r.failure); RETURN TRUE END;
  mine := Json.NewArray();
  f := r.files;
  WHILE f # NIL DO
    IF r.unchanged & Ropes.Equal(f.path, doc.path) THEN (* its messages stand *)
    ELSIF Ropes.Equal(f.path, doc.path) THEN
      d := f.first;
      WHILE d # NIL DO mine.Append(ToLsp(d, doc.path)); d := d.next END
    ELSIF IsOpen(f.path) THEN (* its own check publishes its messages *)
    ELSIF PlsFiles.IsFile(f.path) THEN
      theirs := Json.NewArray();
      d := f.first;
      WHILE d # NIL DO theirs.Append(ToLsp(d, f.path)); d := d.next END;
      Publish(UriOf(f.path), theirs)
    ELSE
      d := f.first;
      WHILE d # NIL DO mine.Append(Misplaced(d, doc)); d := d.next END
    END;
    f := f.next
  END;
  IF ~r.unchanged THEN Publish(doc.uri, mine) END;   (* else what was published stands *)
  RETURN TRUE
END CheckDocument;

PROCEDURE RunChecks;
VAR todo, rest: Ropes.PieceList; i, j: LONGINT; doc: Document;
BEGIN
  hasDeadline := FALSE;
  todo := pending; Ropes.ClearList(pending);
  FOR i := 0 TO todo.n - 1 DO
    doc := DocumentOf(todo.items[i]);
    IF (doc # NIL) & ~PlsStop.Requested() & ~CheckDocument(doc) THEN
      (* stopped by a message: it is handled first, and the checks left
         are done after it, as it schedules them *)
      Ropes.ClearList(rest);
      FOR j := i TO todo.n - 1 DO Ropes.AppendPiece(rest, todo.items[j]) END;
      FOR j := 0 TO pending.n - 1 DO
        IF ~InList(rest, pending.items[j]) THEN Ropes.AppendPiece(rest, pending.items[j]) END
      END;
      pending := rest; hasDeadline := TRUE; deadline := Clocks.Monotonic();
      RETURN
    END
  END
END RunChecks;

(* -- the file watchers *)

PROCEDURE Within(path, root: Rope): BOOLEAN;
(* _within: whether path is root or a directory under it *)
VAR p, r: Rope;
BEGIN
  p := PlsPaths.Abspath(path); r := PlsPaths.Abspath(root);
  IF Ropes.Equal(p, r) THEN RETURN TRUE END;
  WHILE (Ropes.Length(r) > 0) & (Ropes.Fetch(r, Ropes.Length(r) - 1) = "/") DO
    r := Ropes.Substring(r, 0, Ropes.Length(r) - 1)
  END;
  RETURN Ropes.HasPrefixRope(p, Ropes.AppendChar(r, "/"))
END Within;

PROCEDURE FileWatchers(VAR importPath, folders: Ropes.PieceList; relative: BOOLEAN): Json.Array;
(* file_watchers: the watchers of the project's sources: those in the
   workspace, and, if the client takes relative patterns, those in each
   directory of the import path outside its folders (that exists) *)
VAR watchers: Json.Array; w, g: Json.Object; i, j: LONGINT; d: Rope; inside: BOOLEAN;
BEGIN
  watchers := Json.NewArray();
  w := Json.NewObject(); w.PutStr("globPattern", "**/*.{Mod,mod}"); watchers.Append(w);
  IF relative THEN
    FOR i := 0 TO importPath.n - 1 DO
      d := importPath.items[i];
      inside := FALSE;
      FOR j := 0 TO folders.n - 1 DO inside := inside OR Within(d, folders.items[j]) END;
      IF PlsFiles.IsDir(d) & ~inside THEN
        g := Json.NewObject();
        g.PutRope("baseUri", PlsUris.FromPath(PlsPaths.Abspath(d)));
        g.PutStr("pattern", SourcePattern);
        w := Json.NewObject(); w.Put("globPattern", g); watchers.Append(w)
      END
    END
  END;
  RETURN watchers
END FileWatchers;

PROCEDURE Registration(): Json.Object;
VAR r: Json.Object;
BEGIN
  r := Json.NewObject();
  r.PutStr("id", "pocls-watch"); r.PutStr("method", "workspace/didChangeWatchedFiles");
  RETURN r
END Registration;

PROCEDURE Watch;
(* _watch: asks the client to tell of the project's sources changed on
   disk (workspace/didChangeWatchedFiles), if it can be asked: those in
   the workspace, and with relative patterns those on the import path *)
VAR watched, p, r, options: Json.Object; dirs: Ropes.PieceList; i: LONGINT; watchers, a: Json.Array;
    text: Rope;
BEGIN
  watched := ObjectField(ObjectField(clientCaps, "workspace"), "didChangeWatchedFiles");
  IF ~Truthy(Field(watched, "dynamicRegistration")) OR (project = NIL) THEN RETURN END;
  PlsPoc.EnvImportPath(dirs);
  FOR i := 0 TO settings.importPath.n - 1 DO Ropes.AppendPiece(dirs, settings.importPath.items[i]) END;
  watchers := FileWatchers(dirs, folders, Truthy(Field(watched, "relativePatternSupport")));
  text := Json.ToRope(watchers);
  IF (watching # NIL) & Ropes.Equal(text, watching) THEN RETURN END;
  IF watching # NIL THEN
    a := Json.NewArray(); a.Append(Registration());
    p := Json.NewObject(); p.Put("unregisterations", a);
    Request("client/unregisterCapability", p)
  END;
  r := Registration();
  options := Json.NewObject(); options.Put("watchers", watchers); r.Put("registerOptions", options);
  a := Json.NewArray(); a.Append(r);
  p := Json.NewObject(); p.Put("registrations", a);
  Request("client/registerCapability", p);
  watching := text
END Watch;

(* -- the handlers *)

PROCEDURE OnInitialize(params: Json.Value): Json.Value;
VAR p, caps, general, options, result, sync, save, info: Json.Object; v: Json.Value;
    offered, given, trigger: Json.Array; i: LONGINT; s, rootUri, path: Rope; rest: Ropes.PieceList;
BEGIN
  p := AsObject(params);
  caps := ObjectField(p, "capabilities");
  clientCaps := caps;
  general := ObjectField(caps, "general");
  encoding := PlsPositions.utf16;
  v := Field(general, "positionEncodings");
  IF (v # NIL) & (v IS Json.Array) THEN
    offered := v(Json.Array);
    FOR i := 0 TO offered.length - 1 DO
      s := StringOf(offered.Item(i));
      IF (s # NIL) & Ropes.EqualString(s, "utf-8") THEN encoding := PlsPositions.utf8 END
    END
  END;
  Ropes.ClearList(folders);
  v := Field(p, "workspaceFolders");
  IF (v # NIL) & (v IS Json.Array) THEN
    given := v(Json.Array);
    FOR i := 0 TO given.length - 1 DO
      s := StringField(AsObject(given.Item(i)), "uri");
      IF (s # NIL) & PlsUris.ToPath(s, path) THEN Ropes.AppendPiece(folders, path) END
    END
  END;
  rootUri := StringField(p, "rootUri");
  IF ((rootUri = NIL) OR (Ropes.Length(rootUri) = 0)) & (folders.n > 0) THEN
    root := folders.items[0]
  ELSIF (rootUri # NIL) & (Ropes.Length(rootUri) > 0) THEN
    IF PlsUris.ToPath(rootUri, path) THEN root := path END
  ELSE
    s := StringField(p, "rootPath");
    IF (s # NIL) & (Ropes.Length(s) > 0) THEN root := PlsPaths.Abspath(s) END
  END;
  IF (root # NIL) & ~InList(folders, root) THEN   (* the root first *)
    rest := folders; Ropes.ClearList(folders); Ropes.AppendPiece(folders, root);
    FOR i := 0 TO rest.n - 1 DO Ropes.AppendPiece(folders, rest.items[i]) END
  END;
  options := ObjectField(p, "initializationOptions");
  IF (options # NIL) & options.Has("pocls") THEN initOptions := ObjectField(options, "pocls")
  ELSE initOptions := options
  END;
  IF ApplySettings() THEN END;
  initialized := TRUE;

  result := Json.NewObject();
  caps := Json.NewObject();
  IF encoding = PlsPositions.utf8 THEN caps.PutStr("positionEncoding", "utf-8")
  ELSE caps.PutStr("positionEncoding", "utf-16")
  END;
  sync := Json.NewObject();
  sync.PutBool("openClose", TRUE); sync.PutInt("change", 1);
  save := Json.NewObject(); save.PutBool("includeText", FALSE); sync.Put("save", save);
  caps.Put("textDocumentSync", sync);
  caps.PutBool("hoverProvider", TRUE);
  caps.PutBool("definitionProvider", TRUE);
  caps.PutBool("documentSymbolProvider", TRUE);
  options := Json.NewObject(); trigger := Json.NewArray(); trigger.AppendStr(".");
  options.Put("triggerCharacters", trigger);
  caps.Put("completionProvider", options);
  options := Json.NewObject(); trigger := Json.NewArray();
  trigger.AppendStr("("); trigger.AppendStr(",");
  options.Put("triggerCharacters", trigger);
  trigger := Json.NewArray(); trigger.AppendStr(")");
  options.Put("retriggerCharacters", trigger);
  caps.Put("signatureHelpProvider", options);
  caps.PutBool("workspaceSymbolProvider", TRUE);
  caps.PutBool("referencesProvider", TRUE);
  caps.PutBool("documentHighlightProvider", TRUE);
  options := Json.NewObject(); options.PutBool("prepareProvider", TRUE);
  caps.Put("renameProvider", options);
  options := Json.NewObject(); trigger := Json.NewArray(); trigger.AppendStr(RenameAcross);
  options.Put("commands", trigger);
  caps.Put("executeCommandProvider", options);
  options := Json.NewObject(); info := Json.NewObject();
  info.PutBool("supported", TRUE); info.PutBool("changeNotifications", TRUE);
  options.Put("workspaceFolders", info);
  caps.Put("workspace", options);
  result.Put("capabilities", caps);
  info := Json.NewObject(); info.PutStr("name", "poclso"); info.PutStr("version", Version);
  result.Put("serverInfo", info);
  RETURN result
END OnInitialize;

PROCEDURE OnInitialized(params: Json.Value): Json.Value;
BEGIN Watch; RETURN NIL
END OnInitialized;

PROCEDURE OnShutdown(params: Json.Value): Json.Value;
BEGIN
  shutdownRequested := TRUE;
  IF project # NIL THEN PlsPoc.Close(project) END;
  RETURN NIL
END OnShutdown;

PROCEDURE OnDidChangeConfiguration(params: Json.Value): Json.Value;
VAR v: Json.Value; s: Json.Object;
BEGIN
  v := Field(AsObject(params), "settings");
  IF (v # NIL) & (v IS Json.Object) THEN
    s := ObjectField(v(Json.Object), "pocls");
    IF s = NIL THEN s := Json.NewObject() END;
    clientSettings := s;
    IF ApplySettings() THEN
      Schedule(NIL, FALSE, FALSE);
      Watch   (* the import path, maybe another *)
    END
  END;
  RETURN NIL
END OnDidChangeConfiguration;

PROCEDURE OnDidChangeWorkspaceFolders(params: Json.Value): Json.Value;
(* folders added and removed: the root is the first left (E4) *)
VAR event: Json.Object; v: Json.Value; a: Json.Array; i: LONGINT; s, path: Rope;
    removed, left: Ropes.PieceList;
BEGIN
  Ropes.ClearList(removed); Ropes.ClearList(left);
  event := ObjectField(AsObject(params), "event");
  v := Field(event, "removed");
  IF (v # NIL) & (v IS Json.Array) THEN
    a := v(Json.Array);
    FOR i := 0 TO a.length - 1 DO
      s := StringField(AsObject(a.Item(i)), "uri");
      IF (s # NIL) & PlsUris.ToPath(s, path) THEN Ropes.AppendPiece(removed, path) END
    END
  END;
  FOR i := 0 TO folders.n - 1 DO
    IF ~InList(removed, folders.items[i]) THEN Ropes.AppendPiece(left, folders.items[i]) END
  END;
  v := Field(event, "added");
  IF (v # NIL) & (v IS Json.Array) THEN
    a := v(Json.Array);
    FOR i := 0 TO a.length - 1 DO
      s := StringField(AsObject(a.Item(i)), "uri");
      IF (s # NIL) & PlsUris.ToPath(s, path) & ~InList(left, path) THEN Ropes.AppendPiece(left, path) END
    END
  END;
  folders := left;
  IF folders.n > 0 THEN root := folders.items[0] ELSE root := NIL END;
  IF ApplySettings() THEN
    Schedule(NIL, FALSE, FALSE);
    Watch
  END;
  RETURN NIL
END OnDidChangeWorkspaceFolders;

PROCEDURE TextDocument(params: Json.Value): Json.Object;
VAR item: Json.Object;
BEGIN
  item := ObjectField(AsObject(params), "textDocument");
  IF item = NIL THEN Bad("no textDocument") END;
  RETURN item
END TextDocument;

PROCEDURE OnDidOpen(params: Json.Value): Json.Value;
VAR item: Json.Object; uri, path, text: Rope; doc: Document; same: BOOLEAN; v: Json.Value;
BEGIN
  item := TextDocument(params);
  uri := NeedString(item, "uri");
  IF bad OR ~PlsUris.ToPath(uri, path) THEN RETURN NIL END;
  text := StringField(item, "text");
  IF text = NIL THEN text := Ropes.FromString("") END;
  NEW(doc); doc.uri := uri; doc.path := path; doc.text := text; doc.version := 0;
  v := Field(item, "version");
  IF (v # NIL) & (v IS Json.Number) THEN doc.version := v(Json.Number).int END;
  same := SameAsFile(path, text);
  IF DocumentOf(uri) # NIL THEN RemoveDocument(DocumentOf(uri)) END;
  AddDocument(doc);
  PlsPoc.SetOpenText(project, path, text);
  PlsPoc.ForgetCheck(project, path);   (* its messages were taken away at its close *)
  (* The other open modules saw the file; if the editor's text is the
     same, opening it changes nothing for them. *)
  Schedule(uri, TRUE, same);
  warmNeeded := TRUE;   (* its directory's modules, maybe new *)
  RETURN NIL
END OnDidOpen;

PROCEDURE OnDidChange(params: Json.Value): Json.Value;
VAR item: Json.Object; doc: Document; v: Json.Value; changes: Json.Array; text: Rope;
BEGIN
  item := TextDocument(params);
  IF bad THEN RETURN NIL END;
  doc := DocumentOf(NeedString(item, "uri"));
  IF doc = NIL THEN RETURN NIL END;
  v := Field(AsObject(params), "contentChanges");
  IF (v = NIL) OR ~(v IS Json.Array) OR (v(Json.Array).length = 0) THEN RETURN NIL END;
  changes := v(Json.Array);
  text := NeedString(AsObject(changes.Item(changes.length - 1)), "text");   (* the sync is Full *)
  IF bad THEN RETURN NIL END;
  doc.text := text;
  v := Field(item, "version");
  IF (v # NIL) & (v IS Json.Number) THEN doc.version := v(Json.Number).int END;
  PlsPoc.SetOpenText(project, doc.path, text);
  Schedule(doc.uri, FALSE, FALSE);
  RETURN NIL
END OnDidChange;

PROCEDURE OnDidSave(params: Json.Value): Json.Value;
VAR uri: Rope;
BEGIN
  uri := NeedString(TextDocument(params), "uri");
  IF ~bad & (DocumentOf(uri) # NIL) THEN Schedule(uri, TRUE, FALSE) END;
  RETURN NIL
END OnDidSave;

PROCEDURE OnDidClose(params: Json.Value): Json.Value;
VAR uri: Rope; doc: Document; rest: Ropes.PieceList; i: LONGINT;
BEGIN
  uri := NeedString(TextDocument(params), "uri");
  IF bad THEN RETURN NIL END;
  doc := DocumentOf(uri);
  IF doc = NIL THEN RETURN NIL END;
  RemoveDocument(doc);
  PlsPoc.ForgetOpenText(project, doc.path);
  PlsPoc.ForgetIndex(project, doc.path);
  Ropes.ClearList(rest);
  FOR i := 0 TO pending.n - 1 DO
    IF ~Ropes.Equal(pending.items[i], uri) THEN Ropes.AppendPiece(rest, pending.items[i]) END
  END;
  pending := rest;
  Publish(uri, Json.NewArray());
  warmNeeded := TRUE;   (* its file, now the project's text *)
  IF ~SameAsFile(doc.path, doc.text) THEN
    Schedule(NIL, FALSE, FALSE)   (* the others see the file again, not the editor's text *)
  END;
  RETURN NIL
END OnDidClose;

(* -- what is at a position (D4.6) *)

PROCEDURE S(s: ARRAY OF CHAR): Rope;
BEGIN RETURN Ropes.FromString(s)
END S;

PROCEDURE Empty(r: Rope): BOOLEAN;
BEGIN RETURN Ropes.Length(r) = 0
END Empty;

PROCEDURE Cat3(a: ARRAY OF CHAR; b: Rope; c: ARRAY OF CHAR): Rope;
BEGIN RETURN Ropes.AppendString(Ropes.Cat(Ropes.FromString(a), b), c)
END Cat3;

PROCEDURE Noted(a: ARRAY OF CHAR; b: Rope; c: ARRAY OF CHAR): Rope;
(* "\n" + a + b + c *)
VAR r: Rope;
BEGIN r := Ropes.AppendChar(NIL, 0AX); RETURN Ropes.AppendString(Ropes.Cat(Ropes.AppendString(r, a), b), c)
END Noted;

PROCEDURE IsDigit(ch: CHAR): BOOLEAN;
BEGIN RETURN (ch >= "0") & (ch <= "9")
END IsDigit;

PROCEDURE IsIdentChar(ch: CHAR): BOOLEAN;
BEGIN
  RETURN (ch >= "A") & (ch <= "Z") OR (ch >= "a") & (ch <= "z") OR IsDigit(ch) OR (ch = "_")
END IsIdentChar;

PROCEDURE IsBlank(ch: CHAR): BOOLEAN;
(* \s, as Python's str.split and rstrip have it for ASCII *)
BEGIN RETURN (ch = " ") OR (ch >= 09X) & (ch <= 0DX)
END IsBlank;

PROCEDURE Collapse(r: Rope): Rope;
(* " ".join(r.split()) *)
VAR b: Ropes.Builder; i, n: LONGINT; ch: CHAR; blank, any: BOOLEAN;
BEGIN
  Ropes.StartBuilder(b); n := Ropes.Length(r); blank := FALSE; any := FALSE;
  FOR i := 0 TO n - 1 DO
    ch := Ropes.Fetch(r, i);
    IF IsBlank(ch) THEN blank := TRUE
    ELSE
      IF blank & any THEN Ropes.PutChar(b, " ") END;
      Ropes.PutChar(b, ch); blank := FALSE; any := TRUE
    END
  END;
  RETURN Ropes.Built(b)
END Collapse;

PROCEDURE PositionOf(params: Json.Value; VAR line, character: LONGINT);
VAR pos: Json.Object;
BEGIN
  pos := ObjectField(AsObject(params), "position");
  IF pos = NIL THEN Bad("no position"); line := -1; character := 0; RETURN END;
  line := ENTIER(NumberOf(Field(pos, "line"), -1));
  character := ENTIER(NumberOf(Field(pos, "character"), 0))
END PositionOf;

PROCEDURE DocumentAt(params: Json.Value; VAR doc: Document; VAR lines: Ropes.Pieces;
                     VAR line, char: LONGINT): BOOLEAN;
(* the document params name, its lines, and the position in them, its
   column poclso's; FALSE if the document is not open or the line is
   not in it *)
VAR uri: Rope; character: LONGINT;
BEGIN
  uri := NeedString(TextDocument(params), "uri");
  doc := NIL; lines := NIL;
  IF bad THEN RETURN FALSE END;
  doc := DocumentOf(uri);
  IF doc = NIL THEN RETURN FALSE END;
  lines := PlsPositions.SplitLines(doc.text);
  PositionOf(params, line, character);
  IF bad OR (line < 0) OR (line >= LEN(lines^)) THEN RETURN FALSE END;
  char := PlsPositions.FromClient(lines[line], character, encoding);
  RETURN TRUE
END DocumentAt;

PROCEDURE WordOf(params: Json.Value; VAR doc: Document; VAR lines: Ropes.Pieces;
                 VAR line: LONGINT; VAR w: PlsScanner.Word): BOOLEAN;
(* _word: the word at the position params give *)
VAR char: LONGINT;
BEGIN
  RETURN DocumentAt(params, doc, lines, line, char) & PlsScanner.WordAt(lines[line], char, w)
END WordOf;

PROCEDURE UpTo(lines: Ropes.Pieces; line: LONGINT; last: Rope): Rope;
(* "\n".join(lines[:line] + [last]) *)
VAR b: Ropes.Builder; i: LONGINT;
BEGIN
  Ropes.StartBuilder(b);
  FOR i := 0 TO line - 1 DO Ropes.PutRope(b, lines[i]); Ropes.PutChar(b, 0AX) END;
  Ropes.PutRope(b, last);
  RETURN Ropes.Built(b)
END UpTo;

PROCEDURE ImportNamed(VAR h: PlsScanner.Header; alias: Rope): LONGINT;
(* _imports(doc)[alias]: the index of the import of that alias, the last
   if there are two; -1 if none *)
VAR i: LONGINT;
BEGIN
  IF alias = NIL THEN RETURN -1 END;
  i := h.count - 1;
  WHILE (i >= 0) & ~Ropes.Equal(h.imports[i].alias, alias) DO DEC(i) END;
  RETURN i
END ImportNamed;

PROCEDURE ImportAt(VAR h: PlsScanner.Header; line: LONGINT; VAR w: PlsScanner.Word): LONGINT;
(* _import_at: the import whose alias or module name (in "a := M", M
   too) the word at line is, in the IMPORT list itself; -1 if none *)
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO h.count - 1 DO
    IF (h.imports[i].aliasToken.line = line) & (h.imports[i].aliasToken.column = w.start)
       OR (h.imports[i].moduleToken.line = line) & (h.imports[i].moduleToken.column = w.start) THEN
      RETURN i
    END
  END;
  RETURN -1
END ImportAt;

PROCEDURE OutlineOf(path: Rope): PlsScanner.Symbol;
VAR text: Rope;
BEGIN
  IF path = NIL THEN RETURN NIL END;
  text := PlsPoc.TextOf(project, path);
  IF text = NIL THEN RETURN NIL END;
  RETURN PlsScanner.Outline(PlsScanner.Tokenize(text))
END OutlineOf;

PROCEDURE TopLevel(path, name: Rope): PlsScanner.Symbol;
(* find_top_level(_outline_of(path), name), NIL for no path *)
VAR outline: PlsScanner.Symbol;
BEGIN
  outline := OutlineOf(path);
  IF outline = NIL THEN RETURN NIL END;
  RETURN PlsScanner.FindTopLevel(outline, name)
END TopLevel;

PROCEDURE InScope(text, name: Rope; line, col: LONGINT): PlsScanner.Symbol;
(* find_in_scope(outline(tokenize(text)), name, (line, col)) *)
VAR module: PlsScanner.Symbol; pos: PlsScanner.Pos;
BEGIN
  module := PlsScanner.Outline(PlsScanner.Tokenize(text));
  IF module = NIL THEN RETURN NIL END;
  pos.line := line; pos.col := col;
  RETURN PlsScanner.FindInScope(module, name, pos)
END InScope;

PROCEDURE Describe(sym: PlsScanner.Symbol): Rope;
(* _describe: a declaration of sym, from the outline *)
VAR b: Ropes.Builder; mark: Rope;
BEGIN
  mark := sym.mark;
  IF (mark = NIL) & sym.exported THEN mark := S("*") END;
  IF (sym.kind = PlsScanner.functionKind) OR (sym.kind = PlsScanner.methodKind) THEN
    RETURN sym.detail
  ELSIF sym.kind = PlsScanner.moduleKind THEN
    RETURN Ropes.Cat(S("MODULE "), sym.name)
  END;
  Ropes.StartBuilder(b);
  IF sym.kind = PlsScanner.variableKind THEN Ropes.PutString(b, "VAR ")
  ELSIF sym.kind = PlsScanner.constantKind THEN Ropes.PutString(b, "CONST ")
  ELSE Ropes.PutString(b, "TYPE ")
  END;
  Ropes.PutRope(b, sym.name); Ropes.PutRope(b, mark);
  IF sym.kind = PlsScanner.variableKind THEN Ropes.PutString(b, ": ")
  ELSE Ropes.PutString(b, " = ")
  END;
  Ropes.PutRope(b, sym.detail);
  RETURN Ropes.Built(b)
END Describe;

(* -- what poc's name index says *)

PROCEDURE DocIndex(doc: Document): PlsIndex.Index;
(* _index: doc's name index, if one was made from its text as it is; a
   check waiting for the pause after typing is done now *)
VAR found: PlsIndex.Index; rest: Ropes.PieceList; i: LONGINT; waiting: BOOLEAN;
BEGIN
  IF (project = NIL) OR ~project.hasIndex THEN RETURN NIL END;
  found := PlsPoc.IndexOf(project, doc.path, doc.text);
  IF (found = NIL) & early THEN   (* being checked, or to be: its index comes later (D4.9) *)
    IF (checking # NIL) & Ropes.Equal(checking.uri, doc.uri) THEN project.wanted := TRUE END;
    FOR i := 0 TO pending.n - 1 DO
      IF Ropes.Equal(pending.items[i], doc.uri) THEN project.wanted := TRUE END
    END
  ELSIF found = NIL THEN
    waiting := FALSE; Ropes.ClearList(rest);
    FOR i := 0 TO pending.n - 1 DO
      IF Ropes.Equal(pending.items[i], doc.uri) THEN waiting := TRUE
      ELSE Ropes.AppendPiece(rest, pending.items[i])
      END
    END;
    IF waiting THEN
      pending := rest;
      IF pending.n = 0 THEN hasDeadline := FALSE END;
      IF ~CheckDocument(doc) THEN   (* stopped (E6): done later *)
        Ropes.AppendPiece(pending, doc.uri); hasDeadline := TRUE; deadline := Clocks.Monotonic()
      END;
      found := PlsPoc.IndexOf(project, doc.path, doc.text)
    END
  END;
  RETURN found
END DocIndex;

PROCEDURE EntryOf(doc: Document; params: Json.Value; VAR ix: PlsIndex.Index): PlsIndex.Entry;
(* _entry: the declaration or use whose name is at the position params
   give, in ix, doc's index; NIL if none *)
VAR lines: Ropes.Pieces; line, character: LONGINT;
BEGIN
  ix := NIL;
  IF doc = NIL THEN RETURN NIL END;
  ix := DocIndex(doc);
  IF ix = NIL THEN RETURN NIL END;
  lines := PlsPositions.SplitLines(doc.text);
  PositionOf(params, line, character);
  IF (line < 0) OR (line >= LEN(lines^)) THEN RETURN NIL END;
  RETURN PlsIndex.EntryAt(ix, line, PlsPositions.FromClient(lines[line], character, encoding))
END EntryOf;

PROCEDURE ProjectIndex(path: Rope): PlsIndex.Index;
(* _project_index: the name index of a module of the project, of its
   editor text if it is open, checking it if need be *)
VAR doc: Document; text: Rope;
BEGIN
  doc := DocumentOf(UriOf(path));
  IF (doc # NIL) & Ropes.Equal(doc.path, path) THEN RETURN DocIndex(doc) END;
  text := PlsPoc.TextOf(project, path);
  IF (text # NIL) & (PlsPoc.IndexOf(project, path, text) = NIL) THEN
    IF early THEN project.wanted := TRUE; RETURN NIL END;   (* D4.9 *)
    PlsLog.Log(Cat3("indexing ", path, " for a request"))
  END;
  RETURN PlsPoc.IndexFor(project, path)
END ProjectIndex;

PROCEDURE SymbolNamedAt(text: Rope; span: PlsIndex.Span): PlsScanner.Symbol;
(* _symbol_named_at: the outline's symbol whose name is at span *)

  PROCEDURE Find(sym: PlsScanner.Symbol): PlsScanner.Symbol;
  VAR c, found: PlsScanner.Symbol;
  BEGIN
    IF (sym.nameStart.line = span.line) & (sym.nameStart.col = span.start) THEN RETURN sym END;
    c := sym.children;
    WHILE c # NIL DO
      found := Find(c);
      IF found # NIL THEN RETURN found END;
      c := c.next
    END;
    RETURN NIL
  END Find;

VAR module: PlsScanner.Symbol;
BEGIN
  module := PlsScanner.Outline(PlsScanner.Tokenize(text));
  IF module = NIL THEN RETURN NIL END;
  RETURN Find(module)
END SymbolNamedAt;

PROCEDURE DescribeDecl(ix: PlsIndex.Index; decl: PlsIndex.Decl; module: Rope): Rope;
(* _describe_decl: decl, from the text around it, a record it declares
   written out to its END, with where it is declared when that is in a
   procedure or a record; with module (not NIL), the module that
   declares it, for a name declared in another *)
VAR k, end: LONGINT; tl: PlsScanner.TokenList; text, record: Rope; owner: PlsIndex.Decl;
BEGIN
  k := PlsIndex.TokenAt(ix, decl.span.line, decl.span.start);
  IF k < 0 THEN RETURN NIL END;
  tl := PlsIndex.Tokens(ix);
  text := PlsScanner.DeclarationText(tl, k, decl.kind);
  IF text = NIL THEN RETURN NIL END;
  IF decl.hasEnd & ((decl.kind = "type") OR (decl.kind = "var") OR (decl.kind = "field")) THEN
    end := PlsIndex.TokenAt(ix, decl.endLine, decl.endCol);
    IF end >= 0 THEN text := PlsScanner.WithRecord(text, ix.text, tl, k, end) END
  END;
  owner := NIL;
  IF decl.scope # PlsIndex.none THEN owner := PlsIndex.DeclAt(ix, decl.scope) END;
  IF (decl.kind = "param") & (owner # NIL) THEN
    text := Ropes.Cat(text, Noted("(* a parameter of ", owner.name, " *)"))
  ELSIF decl.kind = "field" THEN
    IF Empty(decl.record) THEN record := S("a record")
    ELSIF module # NIL THEN record := Ropes.Cat(Ropes.AppendChar(module, "."), decl.record)
    ELSE record := decl.record
    END;
    text := Ropes.Cat(text, Noted("(* a field of ", record, " *)"))
  ELSIF owner # NIL THEN
    text := Ropes.Cat(text, Noted("(* in ", owner.name, " *)"))
  ELSIF module # NIL THEN
    text := Ropes.Cat(text, Noted("(* ", module, " *)"))
  END;
  RETURN text
END DescribeDecl;

PROCEDURE ExternalHover(module, name: Rope; doc: Document): Rope;
(* _external_hover: what module declares as name (record.name for a
   member of a record), from its source by its index, poc checking it
   first when the index there is not of its text; NIL for a module with
   no source or a name its index does not have or cannot describe *)
VAR source: Rope; ix: PlsIndex.Index; t: PlsIndex.Target; decl: PlsIndex.Decl;
BEGIN
  IF Ropes.EqualString(module, "SYSTEM") THEN RETURN NIL END;
  source := PlsPoc.SourceOf(project, module, doc.path);
  IF source = NIL THEN RETURN NIL END;
  ix := ProjectIndex(source);
  IF ix = NIL THEN RETURN NIL END;
  PlsIndex.Ext(module, name, t);
  decl := PlsIndex.Declaration(ix, t);
  IF (decl = NIL) OR (decl.span = NIL) THEN RETURN NIL END;
  RETURN DescribeDecl(ix, decl, module)
END ExternalHover;

(* -- hover *)

PROCEDURE Hover(text: Rope; rng: Json.Object): Json.Object;
VAR result, contents: Json.Object; b: Ropes.Builder;
BEGIN
  Ropes.StartBuilder(b);
  Ropes.PutString(b, "```oberon"); Ropes.PutChar(b, 0AX);
  Ropes.PutRope(b, text); Ropes.PutChar(b, 0AX); Ropes.PutString(b, "```");
  contents := Json.NewObject();
  contents.PutStr("kind", "markdown");
  contents.PutRope("value", Ropes.Built(b));
  result := Json.NewObject();
  result.Put("contents", contents); result.Put("range", rng);
  RETURN result
END Hover;

PROCEDURE ModuleHover(module: Rope; doc: Document; rng: Json.Object): Json.Object;
(* _module_hover: a module's interface, summed up when it is long *)
VAR shown: Rope;
BEGIN
  shown := PlsPoc.ShowModule(project, module, doc.path);
  IF Empty(shown) THEN RETURN Hover(Ropes.Cat(S("MODULE "), module), rng) END;
  RETURN Hover(PlsPoc.SummarizeInterface(shown), rng)
END ModuleHover;

PROCEDURE OnHover(params: Json.Value): Json.Value;
(* By poc's name index, else by the scanner *)
VAR doc: Document; lines: Ropes.Pieces; line, k: LONGINT; w: PlsScanner.Word;
    h: PlsScanner.Header; rng: Json.Object; alias, module, shown, decl: Rope;
    sym: PlsScanner.Symbol; ix: PlsIndex.Index; e: PlsIndex.Entry; t: PlsIndex.Target;
    d: PlsIndex.Decl;
BEGIN
  IF ~WordOf(params, doc, lines, line, w) THEN RETURN NIL END;
  e := EntryOf(doc, params, ix);
  IF e # NIL THEN
    decl := NIL; d := NIL;
    IF PlsIndex.TargetOf(ix, e, t) THEN d := PlsIndex.Declaration(ix, t) ELSE t.kind := PlsIndex.noTarget END;
    IF (d # NIL) & (d.span # NIL) THEN
      decl := DescribeDecl(ix, d, NIL);
      IF decl = NIL THEN
        sym := SymbolNamedAt(doc.text, d.span);
        IF sym # NIL THEN decl := Describe(sym) END
      END
    ELSIF (t.kind = PlsIndex.ext) & (d = NIL) THEN
      decl := ExternalHover(t.module, t.name, doc)
    END;
    IF decl # NIL THEN
      RETURN Hover(decl, Range(lines, e.span.line, e.span.start, e.span.line, e.span.end))
    END
  END;
  PlsScanner.ParseHeader(doc.text, h);
  rng := Range(lines, line, w.start, line, w.end);
  IF w.qualifier = NIL THEN
    k := ImportAt(h, line, w);
    IF k >= 0 THEN RETURN ModuleHover(h.imports[k].module, doc, rng) END
  END;
  IF w.onQualifier OR (w.qualifier = NIL) & (ImportNamed(h, w.name) >= 0) THEN
    IF w.onQualifier THEN alias := w.qualifier ELSE alias := w.name END;
    k := ImportNamed(h, alias);
    IF k >= 0 THEN RETURN ModuleHover(h.imports[k].module, doc, rng) END;
    IF w.onQualifier THEN w.name := w.qualifier; w.qualifier := NIL; w.onQualifier := FALSE END
  END;
  IF w.qualifier # NIL THEN
    k := ImportNamed(h, w.qualifier);
    IF k >= 0 THEN
      module := h.imports[k].module;
      shown := PlsPoc.ShowModule(project, module, doc.path);
      decl := NIL;
      IF ~Empty(shown) THEN decl := PlsPoc.DeclarationInInterface(shown, w.name) END;
      IF decl = NIL THEN
        sym := TopLevel(PlsPoc.SourceOf(project, module, doc.path), w.name);
        IF sym # NIL THEN decl := Describe(sym) END
      END;
      IF Empty(decl) THEN RETURN NIL END;
      RETURN Hover(Ropes.Cat(decl, Noted("(* ", module, " *)")), rng)
    END
  ELSE
    sym := InScope(doc.text, w.name, line, w.start);
    IF sym # NIL THEN RETURN Hover(Describe(sym), rng) END
  END;
  RETURN NIL
END OnHover;

(* -- definition *)

PROCEDURE Location(path: Rope; rng: Json.Object): Json.Object;
VAR result: Json.Object;
BEGIN
  result := Json.NewObject();
  result.PutRope("uri", UriOf(path)); result.Put("range", rng);
  RETURN result
END Location;

PROCEDURE TokenLocation(path: Rope; lines: Ropes.Pieces; VAR t: PlsScanner.Token): Json.Object;
BEGIN RETURN Location(path, Range(lines, t.line, t.column, t.line, t.endColumn))
END TokenLocation;

PROCEDURE SpanLocation(path: Rope; span: PlsIndex.Span): Json.Object;
BEGIN RETURN Location(path, Range(LinesOf(path), span.line, span.start, span.line, span.end))
END SpanLocation;

PROCEDURE SymbolLocation(path: Rope; sym: PlsScanner.Symbol): Json.Object;
BEGIN
  RETURN Location(path, Range(LinesOf(path), sym.nameStart.line, sym.nameStart.col,
                              sym.nameEnd.line, sym.nameEnd.col))
END SymbolLocation;

PROCEDURE SplitMember(name: Rope; VAR record, member: Rope);
(* name.rpartition("."): record NIL when there is no record *)
VAR k: LONGINT;
BEGIN
  record := NIL; member := name;
  IF name = NIL THEN RETURN END;
  k := Ropes.RIndexChar(name, ".", Ropes.Length(name));
  IF k > 0 THEN
    record := Ropes.Substring(name, 0, k);
    member := Ropes.Substring(name, k + 1, Ropes.Length(name) - k - 1)
  END
END SplitMember;

PROCEDURE InterfaceLocation(module: Rope; doc: Document; name: Rope): Json.Object;
(* _interface_location: for a module with no source (one from a
   library), name's place in a file holding the module's interface as
   poc -show-module prints it, or the module's own name there when name
   is NIL *)
VAR path, text, record, member: Rope; lines: Ropes.Pieces; tl: PlsScanner.TokenList;
    k, line, column: LONGINT; h: PlsScanner.Header;
BEGIN
  IF ~PlsPoc.InterfaceFile(project, module, doc.path, path, text) THEN RETURN NIL END;
  lines := PlsPositions.SplitLines(text);
  SplitMember(name, record, member);
  IF record # NIL THEN
    tl := PlsScanner.Tokenize(text);
    k := PlsScanner.FindMember(tl, record, member);
    IF k < 0 THEN RETURN NIL END;
    RETURN TokenLocation(path, lines, tl.t[k])
  ELSIF name = NIL THEN
    PlsScanner.ParseHeader(text, h);
    IF h.name = NIL THEN RETURN NIL END;
    RETURN TokenLocation(path, lines, h.nameToken)
  END;
  IF ~PlsPoc.DeclarationPosition(text, name, line, column) THEN RETURN NIL END;
  RETURN Location(path, Range(lines, line, column, line, column + Ropes.Length(name)))
END InterfaceLocation;

PROCEDURE ModuleLocation(module: Rope; doc: Document): Json.Object;
(* _module_location: a module's name in its source, or in its interface *)
VAR source, text: Rope; h: PlsScanner.Header; lines: Ropes.Pieces;
BEGIN
  source := PlsPoc.SourceOf(project, module, doc.path);
  IF source = NIL THEN RETURN InterfaceLocation(module, doc, NIL) END;
  text := PlsPoc.TextOf(project, source);
  PlsScanner.ParseHeader(text, h);
  lines := PlsPositions.SplitLines(text);
  IF h.name # NIL THEN RETURN TokenLocation(source, lines, h.nameToken) END;
  RETURN Location(source, Range(lines, 0, 0, 0, 0))
END ModuleLocation;

PROCEDURE ExternalLocation(module, name: Rope; doc: Document): Json.Object;
(* _external_location: where module declares name (record.name for a
   member of a record): in its source, by its index (poc checks it
   first when the index there is not of its text), else by the scanner;
   or in its interface *)
VAR source, text, record, member: Rope; tl: PlsScanner.TokenList; k: LONGINT;
    sym: PlsScanner.Symbol; ix: PlsIndex.Index; t: PlsIndex.Target; decl: PlsIndex.Decl;
BEGIN
  IF Ropes.EqualString(module, "SYSTEM") THEN RETURN NIL END;
  source := PlsPoc.SourceOf(project, module, doc.path);
  IF source = NIL THEN RETURN InterfaceLocation(module, doc, name) END;
  text := PlsPoc.TextOf(project, source);
  IF text # NIL THEN
    ix := ProjectIndex(source);
    IF ix # NIL THEN
      PlsIndex.Ext(module, name, t);
      decl := PlsIndex.Declaration(ix, t);
      IF (decl # NIL) & (decl.span # NIL) THEN RETURN SpanLocation(source, decl.span) END
    END
  ELSE text := S("")
  END;
  SplitMember(name, record, member);
  IF record # NIL THEN
    tl := PlsScanner.Tokenize(text);
    k := PlsScanner.FindMember(tl, record, member);
    IF k < 0 THEN RETURN NIL END;
    RETURN TokenLocation(source, LinesOf(source), tl.t[k])
  END;
  sym := TopLevel(source, name);
  IF sym = NIL THEN RETURN NIL END;
  RETURN SymbolLocation(source, sym)
END ExternalLocation;

PROCEDURE DeclarationLocation(VAR t: PlsIndex.Target; doc: Document): Json.Object;
(* _declaration_location *)
VAR ix: PlsIndex.Index; decl: PlsIndex.Decl; module: Rope;
BEGIN
  IF t.kind = PlsIndex.local THEN
    ix := PlsPoc.StoredIndex(project, t.path);
    decl := NIL;
    IF ix # NIL THEN decl := PlsIndex.Declaration(ix, t) END;
    IF (decl # NIL) & (decl.kind = "module") THEN
      (* an import: its module, not the IMPORT list *)
      module := decl.module;
      IF Empty(module) THEN module := decl.name END;
      IF Ropes.EqualString(module, "SYSTEM") THEN RETURN NIL END;
      RETURN ModuleLocation(module, doc)
    END;
    IF (decl # NIL) & (decl.span # NIL) THEN RETURN SpanLocation(t.path, decl.span) END;
    RETURN NIL
  END;
  RETURN ExternalLocation(t.module, t.name, doc)
END DeclarationLocation;

PROCEDURE OnDefinition(params: Json.Value): Json.Value;
(* By poc's name index, else by the scanner *)
VAR doc: Document; lines: Ropes.Pieces; line, k: LONGINT; w: PlsScanner.Word;
    h: PlsScanner.Header; name: Rope; sym: PlsScanner.Symbol; where: Json.Object;
    ix: PlsIndex.Index; e: PlsIndex.Entry; t: PlsIndex.Target;
BEGIN
  IF ~WordOf(params, doc, lines, line, w) THEN RETURN NIL END;
  e := EntryOf(doc, params, ix);
  IF (e # NIL) & PlsIndex.TargetOf(ix, e, t) THEN
    where := DeclarationLocation(t, doc);
    IF where # NIL THEN RETURN where END
  END;
  PlsScanner.ParseHeader(doc.text, h);
  IF w.qualifier = NIL THEN
    k := ImportAt(h, line, w);
    IF k >= 0 THEN RETURN ModuleLocation(h.imports[k].module, doc) END;
    k := ImportNamed(h, w.name);
    IF k >= 0 THEN RETURN ModuleLocation(h.imports[k].module, doc) END
  ELSE
    k := ImportNamed(h, w.qualifier);
    IF k >= 0 THEN
      IF w.onQualifier THEN RETURN ModuleLocation(h.imports[k].module, doc) END;
      RETURN ExternalLocation(h.imports[k].module, w.name, doc)
    END
  END;
  IF (w.qualifier = NIL) OR w.onQualifier THEN
    IF w.onQualifier THEN name := w.qualifier ELSE name := w.name END;
    sym := InScope(doc.text, name, line, w.start);
    IF sym # NIL THEN RETURN SymbolLocation(doc.path, sym) END
  END;
  RETURN NIL
END OnDefinition;

(* -- document symbols *)

PROCEDURE ConvertSymbol(s: PlsScanner.Symbol; lines: Ropes.Pieces): Json.Object;
VAR out: Json.Object; children: Json.Array; name: Rope; end: PlsScanner.Pos; c: PlsScanner.Symbol;
BEGIN
  name := s.name;
  IF s.mark # NIL THEN name := Ropes.Cat(name, s.mark)
  ELSIF s.exported THEN name := Ropes.AppendString(name, "*")
  END;
  end := s.end;
  IF PlsScanner.Before(end, s.nameEnd) THEN end := s.nameEnd END;
  out := Json.NewObject();
  out.PutRope("name", name); out.PutInt("kind", s.kind);
  out.Put("range", Range(lines, s.start.line, s.start.col, end.line, end.col));
  out.Put("selectionRange", Range(lines, s.nameStart.line, s.nameStart.col,
                                  s.nameEnd.line, s.nameEnd.col));
  IF ~Empty(s.detail) THEN out.PutRope("detail", s.detail) END;
  IF s.children # NIL THEN
    children := Json.NewArray();
    c := s.children;
    WHILE c # NIL DO children.Append(ConvertSymbol(c, lines)); c := c.next END;
    out.Put("children", children)
  END;
  RETURN out
END ConvertSymbol;

PROCEDURE OnDocumentSymbol(params: Json.Value): Json.Value;
(* The scanner's outline: the module's declarations, and those of each
   procedure under it, the fields of each record under the type,
   variable or field declared with it; with the module's index of its
   text, the fields by the index and the ends of procedures and records,
   else the fields by the scanner (after an edit, until the check, or
   with a poc that has no index). *)
VAR uri: Rope; doc: Document; tl: PlsScanner.TokenList; module: PlsScanner.Symbol;
    result: Json.Array; ix: PlsIndex.Index;
BEGIN
  uri := NeedString(TextDocument(params), "uri");
  IF bad THEN RETURN NIL END;
  doc := DocumentOf(uri);
  IF doc = NIL THEN RETURN NIL END;
  tl := PlsScanner.Tokenize(doc.text);
  module := PlsScanner.Outline(tl);
  result := Json.NewArray();
  IF module # NIL THEN
    ix := NIL;
    IF (project # NIL) & project.hasIndex THEN ix := PlsPoc.IndexOf(project, doc.path, doc.text) END;
    IF ix # NIL THEN PlsSymbols.AddFields(module, ix); PlsSymbols.ApplyEnds(module, ix)
    ELSE PlsScanner.AddFields(module, tl)
    END;
    result.Append(ConvertSymbol(module, PlsPositions.SplitLines(doc.text)))
  END;
  RETURN result
END OnDocumentSymbol;

(* -- the modules a module imports, for PlsMembers *)

PROCEDURE (r: ServerResolver) Load*(module: Rope): PlsMembers.Context;
(* _resolver's load: module's interface, or failing that its source *)
VAR e: RopeTables.Entry; l: Loaded; shown, source: Rope;
BEGIN
  e := RopeTables.Find(r.loaded, module);
  IF e # NIL THEN RETURN e(Loaded).context END;
  NEW(l); l.context := NIL;
  shown := PlsPoc.ShowModule(project, module, r.path);
  IF shown = NIL THEN
    source := PlsPoc.SourceOf(project, module, r.path);
    IF source # NIL THEN shown := PlsPoc.TextOf(project, source) END
  END;
  IF ~Empty(shown) THEN l.context := PlsMembers.NewContext(module, shown, FALSE) END;
  RopeTables.Put(r.loaded, module, l);
  RETURN l.context
END Load;

PROCEDURE NewResolver(path: Rope): ServerResolver;
VAR r: ServerResolver;
BEGIN
  NEW(r); r.path := path; r.loaded := RopeTables.New(NIL);
  RETURN r
END NewResolver;

(* -- completion *)

PROCEDURE Item(label: Rope; kind: LONGINT; detail: Rope; rank: ARRAY OF CHAR): Json.Object;
(* _item; rank "" for none *)
VAR item: Json.Object;
BEGIN
  item := Json.NewObject();
  item.PutRope("label", label); item.PutInt("kind", kind);
  IF ~Empty(detail) THEN item.PutRope("detail", detail) END;
  IF rank[0] # 0X THEN item.PutRope("sortText", Ropes.Cat(S(rank), label)) END;
  RETURN item
END Item;

PROCEDURE CompletionKind(kind: INTEGER): LONGINT;
(* _COMPLETION_KIND: CompletionItemKind for the scanner's SymbolKind *)
BEGIN
  CASE kind OF
    PlsScanner.moduleKind: RETURN 9
  | PlsScanner.classKind: RETURN 7
  | PlsScanner.methodKind: RETURN 2
  | PlsScanner.functionKind: RETURN 3
  | PlsScanner.variableKind: RETURN 6
  | PlsScanner.constantKind: RETURN 21
  | PlsScanner.structKind: RETURN 22
  ELSE RETURN 5
  END
END CompletionKind;

PROCEDURE AddOnce(seen: RopeTables.Table; items: Json.Array; item: Json.Object);
(* items.setdefault(item's label, item) *)
VAR label: Rope; m: Mark;
BEGIN
  label := StringField(item, "label");
  IF RopeTables.Find(seen, label) = NIL THEN
    NEW(m); RopeTables.Put(seen, label, m); items.Append(item)
  END
END AddOnce;

PROCEDURE AddWords(seen: RopeTables.Table; items: Json.Array; words: ARRAY OF CHAR;
                   kind: LONGINT; section: ARRAY OF CHAR; rank: ARRAY OF CHAR);
(* each of words, in order, an item whose detail is "SECTION w (* predeclared *)";
   none if section is "" *)
VAR p: Ropes.Pieces; i: LONGINT; detail: Rope;
BEGIN
  p := Ropes.SplitArray(S(words), " ");
  FOR i := 0 TO LEN(p^) - 1 DO
    IF section = "" THEN detail := NIL
    ELSE detail := Ropes.AppendString(Ropes.Cat(Cat3(section, NIL, " "), p[i]), " (* predeclared *)")
    END;
    AddOnce(seen, items, Item(p[i], kind, detail, rank))
  END
END AddWords;

PROCEDURE NamesInScope(doc: Document; VAR pos: PlsScanner.Pos; items: Json.Array);
(* _names_in_scope: the innermost scope's first, then the imports,
   poc's own names and the keywords *)
VAR seen: RopeTables.Table; module, scope, c: PlsScanner.Symbol; sc: PlsScanner.Scopes;
    depth, i, k: LONGINT; ps: PlsScanner.Params; rank: ARRAY 2 OF CHAR; h: PlsScanner.Header;
    note: Rope;
BEGIN
  seen := RopeTables.New(NIL);
  module := PlsScanner.Outline(PlsScanner.Tokenize(doc.text));
  sc.n := 0;
  IF module # NIL THEN PlsScanner.ScopesAt(module, pos, sc) END;
  FOR depth := 0 TO sc.n - 1 DO
    scope := sc.s[sc.n - 1 - depth];
    IF depth < sc.n - 1 THEN rank := "0" ELSE rank := "1" END;
    c := scope.children;
    WHILE c # NIL DO
      IF c.kind # PlsScanner.methodKind THEN
        AddOnce(seen, items, Item(c.name, CompletionKind(c.kind), Describe(c), rank))
      END;
      c := c.next
    END;
    IF (scope.kind = PlsScanner.functionKind) OR (scope.kind = PlsScanner.methodKind) THEN
      PlsScanner.Parameters(scope.detail, ps);
      note := Noted("(* a parameter of ", scope.name, " *)");
      FOR i := 0 TO ps.n - 1 DO
        AddOnce(seen, items, Item(ps.p[i].name, 6, Ropes.Cat(ps.p[i].decl, note), "0"))
      END
    END
  END;
  PlsScanner.ParseHeader(doc.text, h);
  FOR i := 0 TO h.count - 1 DO
    k := ImportNamed(h, h.imports[i].alias);
    AddOnce(seen, items, Item(h.imports[i].alias, 9, Ropes.Cat(S("MODULE "), h.imports[k].module), "2"))
  END;
  AddWords(seen, items, UniverseTypes, 7, "TYPE", "3");
  AddWords(seen, items, UniverseConstants, 21, "CONST", "3");
  AddWords(seen, items, UniverseProcedures, 3, "PROCEDURE", "3");
  AddWords(seen, items, Keywords, 14, "", "4")
END NamesInScope;

PROCEDURE Less(a, b: Rope): BOOLEAN;
BEGIN RETURN Ropes.Compare(a, b) < 0
END Less;

PROCEDURE ModulesToImport(doc: Document; prefix: Rope; items: Json.Array);
(* _modules_to_import: the modules the module of doc can import, but
   itself and those it imports already (prefix, the name being typed, is
   not one) *)
VAR h: PlsScanner.Header; taken, found: RopeTables.Table; m: Mark; i: LONGINT;
    names: Ropes.PieceList; e: RopeTables.Entry; name, where: Rope; b: Ropes.Builder;
BEGIN
  PlsScanner.ParseHeader(doc.text, h);
  taken := RopeTables.New(NIL);
  FOR i := 0 TO h.count - 1 DO
    IF ~Ropes.Equal(h.imports[i].module, prefix) THEN
      NEW(m); RopeTables.Put(taken, h.imports[i].module, m)
    END
  END;
  IF h.name # NIL THEN NEW(m); RopeTables.Put(taken, h.name, m) END;
  found := PlsPoc.GetImportable(project, PlsPaths.Dirname(doc.path));
  Ropes.ClearList(names);
  e := RopeTables.First(found);
  WHILE e # NIL DO Ropes.AppendPiece(names, e.key); e := RopeTables.Next(e) END;
  IF RopeTables.Find(found, S("SYSTEM")) = NIL THEN Ropes.AppendPiece(names, S("SYSTEM")) END;
  Ropes.SortList(names, Less);
  FOR i := 0 TO names.n - 1 DO
    name := names.items[i];
    IF RopeTables.Find(taken, name) = NIL THEN
      e := RopeTables.Find(found, name);
      IF e # NIL THEN where := e(PlsPoc.Importable).where ELSE where := S("poc") END;
      Ropes.StartBuilder(b);
      Ropes.PutString(b, "MODULE "); Ropes.PutRope(b, name);
      Ropes.PutChar(b, 0AX); Ropes.PutString(b, "(* "); Ropes.PutRope(b, where); Ropes.PutString(b, " *)");
      items.Append(Item(name, 9, Ropes.Built(b), ""))
    END
  END
END ModulesToImport;

PROCEDURE DeclaresRecord(decl: Rope): BOOLEAN;
(* re.search(r"=\s*RECORD\b", decl) *)
VAR i, j, n: LONGINT;
BEGIN
  n := Ropes.Length(decl);
  i := Ropes.IndexChar(decl, "=", 0);
  WHILE i >= 0 DO
    j := i + 1;
    WHILE (j < n) & IsBlank(Ropes.Fetch(decl, j)) DO INC(j) END;
    IF Ropes.MatchAt(decl, j, "RECORD")
       & ((j + 6 >= n) OR ~IsIdentChar(Ropes.Fetch(decl, j + 6))) THEN
      RETURN TRUE
    END;
    i := Ropes.IndexChar(decl, "=", i + 1)
  END;
  RETURN FALSE
END DeclaresRecord;

PROCEDURE NamesExported(module: Rope; doc: Document; items: Json.Array);
(* _names_exported: what module exports, by its interface, else by its source *)
VAR p: Ropes.Pieces; i: LONGINT; kind: LONGINT; shown, section, detail: Rope;
    names, kinds, decls: Ropes.PieceList; outline, c: PlsScanner.Symbol;
BEGIN
  IF Ropes.EqualString(module, "SYSTEM") THEN
    p := Ropes.SplitArray(S(SystemTypes), " ");
    FOR i := 0 TO LEN(p^) - 1 DO
      items.Append(Item(p[i], 7, Ropes.Cat(S("TYPE SYSTEM."), p[i]), ""))
    END;
    p := Ropes.SplitArray(S(SystemProcedures), " ");
    FOR i := 0 TO LEN(p^) - 1 DO
      items.Append(Item(p[i], 3, Ropes.Cat(S("PROCEDURE SYSTEM."), p[i]), ""))
    END;
    RETURN
  END;
  shown := PlsPoc.ShowModule(project, module, doc.path);
  IF ~Empty(shown) THEN
    PlsPoc.InterfaceNames(shown, names, kinds, decls);
    FOR i := 0 TO names.n - 1 DO
      section := kinds.items[i];
      IF Ropes.EqualString(section, "TYPE") THEN
        IF DeclaresRecord(decls.items[i]) THEN kind := 22 ELSE kind := 7 END
      ELSIF Ropes.EqualString(section, "CONST") THEN kind := 21
      ELSIF Ropes.EqualString(section, "VAR") THEN kind := 6
      ELSE kind := 3
      END;
      IF Ropes.EqualString(section, "PROCEDURE") THEN detail := decls.items[i]
      ELSE detail := Ropes.Cat(Ropes.AppendString(section, " "), decls.items[i])
      END;
      items.Append(Item(names.items[i], kind, detail, ""))
    END;
    RETURN
  END;
  outline := OutlineOf(PlsPoc.SourceOf(project, module, doc.path));
  IF outline = NIL THEN RETURN END;
  c := outline.children;
  WHILE c # NIL DO
    IF c.exported & (c.kind # PlsScanner.methodKind) THEN
      items.Append(Item(c.name, CompletionKind(c.kind), Describe(c), ""))
    END;
    c := c.next
  END
END NamesExported;

PROCEDURE MembersOf(doc: Document; text: Rope; VAR pos: PlsScanner.Pos; items: Json.Array);
(* _members: the fields and type-bound procedures of what text, the text
   up to the position, ends with, before its "." *)
VAR d: PlsScanner.Designator; here: PlsMembers.Context; r: ServerResolver;
    record: PlsMembers.Type; ms: PlsMembers.Members; m: PlsMembers.Member; kind: LONGINT;
BEGIN
  IF ~PlsScanner.DesignatorOf(PlsScanner.Tokenize(text), d) THEN RETURN END;
  here := PlsMembers.NewContext(S(""), doc.text, TRUE);
  r := NewResolver(doc.path);
  record := r.Record(r.DesignatorType(d, d.n, here, pos));
  IF record = NIL THEN RETURN END;
  r.GetMembers(record, ms);
  m := ms.first;
  WHILE m # NIL DO
    IF m.isField THEN kind := 5 ELSE kind := 2 END;
    items.Append(Item(m.name, kind, m.detail, ""));
    m := m.next
  END
END MembersOf;

PROCEDURE EndsInDot(text: Rope): BOOLEAN;
(* _ends_in_dot: text ends with a "." (spaces after it), not with "..":
   a selector's *)
VAR n: LONGINT;
BEGIN
  n := Ropes.Length(text);
  WHILE (n > 0) & IsBlank(Ropes.Fetch(text, n - 1)) DO DEC(n) END;
  RETURN (n > 0) & (Ropes.Fetch(text, n - 1) = ".")
         & ~((n > 1) & (Ropes.Fetch(text, n - 2) = "."))
END EndsInDot;

PROCEDURE Matches(query, name: Rope): BOOLEAN;
(* _matches: query's characters in name, in order; both in lower case *)
VAR i, k, n, q: LONGINT;
BEGIN
  n := Ropes.Length(name); q := Ropes.Length(query); k := 0;
  FOR i := 0 TO n - 1 DO
    IF (k < q) & (Ropes.Fetch(name, i) = Ropes.Fetch(query, k)) THEN INC(k) END
  END;
  RETURN k = q
END Matches;

PROCEDURE Completions(params: Json.Value; VAR prefix: Rope; items: Json.Array);
(* _completions: the part of a name written before the position, and
   every completion there *)
VAR doc: Document; lines: Ropes.Pieces; line, char, n, start, j, e, k: LONGINT;
    before, qualifier, upto: Rope; pos: PlsScanner.Pos; h: PlsScanner.Header;
BEGIN
  prefix := S("");
  IF ~DocumentAt(params, doc, lines, line, char) THEN RETURN END;
  before := Ropes.Substring(lines[line], 0, char);
  IF ~PlsScanner.InCode(UpTo(lines, line, before)) THEN RETURN END;
  (* _COMPLETED, searched: an optional qualifier, then the name being
     written, at the end of the text; the qualifier is a word, then
     blanks, a ".", blanks:
     the name being written is the run of word characters at the end,
     the qualifier the word before a "." before it, from its first
     character that is not a digit *)
  n := Ropes.Length(before); start := n;
  WHILE (start > 0) & IsIdentChar(Ropes.Fetch(before, start - 1)) DO DEC(start) END;
  IF (start < n) & IsDigit(Ropes.Fetch(before, start)) THEN RETURN END;
  qualifier := NIL; j := start;
  WHILE (j > 0) & IsBlank(Ropes.Fetch(before, j - 1)) DO DEC(j) END;
  IF (j > 0) & (Ropes.Fetch(before, j - 1) = ".") THEN
    DEC(j);
    WHILE (j > 0) & IsBlank(Ropes.Fetch(before, j - 1)) DO DEC(j) END;
    e := j;
    WHILE (j > 0) & IsIdentChar(Ropes.Fetch(before, j - 1)) DO DEC(j) END;
    WHILE (j < e) & IsDigit(Ropes.Fetch(before, j)) DO INC(j) END;
    IF j < e THEN qualifier := Ropes.Substring(before, j, e - j) END
  END;
  prefix := Ropes.Substring(before, start, n - start);
  upto := UpTo(lines, line, Ropes.Substring(before, 0, start));
  pos.line := line; pos.col := start;
  IF qualifier = NIL THEN
    IF PlsScanner.InImportList(PlsScanner.Tokenize(upto)) THEN
      ModulesToImport(doc, prefix, items)
    ELSIF EndsInDot(Ropes.Substring(before, 0, start)) THEN   (* "a[i].", "\n  ." *)
      MembersOf(doc, upto, pos, items)
    ELSE
      NamesInScope(doc, pos, items)
    END;
    RETURN
  END;
  PlsScanner.ParseHeader(doc.text, h);
  k := ImportNamed(h, qualifier);
  IF ~EndsInDot(Ropes.Substring(before, 0, j)) & (k >= 0) THEN
    NamesExported(h.imports[k].module, doc, items)
  ELSE
    MembersOf(doc, upto, pos, items)
  END
END Completions;

PROCEDURE OnCompletion(params: Json.Value): Json.Value;
(* After "M." the names M exports; after "x." (or "x.f[i]^.") the
   fields and type-bound procedures of the record it is, or points to;
   else the names in scope at the position, the innermost first, then
   the imports, poc's own names and the keywords. Nothing in a comment
   or a string. Only the names that have the letters of the part of the
   name already written, in order, in any case; the list is incomplete
   when names were left out. *)
VAR prefix, query: Rope; items, kept: Json.Array; result, item: Json.Object; i: LONGINT; v: Json.Value;
BEGIN
  items := Json.NewArray();
  Completions(params, prefix, items);
  IF bad THEN RETURN NIL END;
  query := Ropes.LowercaseAscii(prefix);
  kept := Json.NewArray();
  FOR i := 0 TO items.length - 1 DO
    v := items.Item(i); item := v(Json.Object);
    IF Matches(query, Ropes.LowercaseAscii(StringField(item, "label"))) THEN kept.Append(item) END
  END;
  result := Json.NewObject();
  result.PutBool("isIncomplete", kept.length < items.length);
  result.Put("items", kept);
  RETURN result
END OnCompletion;

(* -- signature help *)

PROCEDURE AddHeading(table: RopeTables.Table; name, heading: ARRAY OF CHAR);
VAR e: RopeTables.Entry; h: Headings;
BEGIN
  e := RopeTables.Find(table, S(name));
  IF e = NIL THEN NEW(h); Ropes.ClearList(h.forms); RopeTables.Put(table, S(name), h)
  ELSE h := e(Headings)
  END;
  Ropes.AppendPiece(h.forms, S(heading))
END AddHeading;

PROCEDURE InitHeadings;
(* PREDECLARED_HEADINGS, SYSTEM_HEADINGS: the predeclared procedures'
   headings, the forms of one with optional parameters in order *)
VAR t: RopeTables.Table;
BEGIN
  t := RopeTables.New(NIL); predeclaredHeadings := t;
  AddHeading(t, "ABS", "PROCEDURE ABS(x: numeric type): type of x");
  AddHeading(t, "ASH", "PROCEDURE ASH(x, n: integer type): LONGINT or the type of x, if wider or unsigned");
  AddHeading(t, "CAP", "PROCEDURE CAP(x: CHAR): CHAR");
  AddHeading(t, "CHR", "PROCEDURE CHR(x: integer type): CHAR");
  AddHeading(t, "ENTIER", "PROCEDURE ENTIER(x: real type): LONGINT");
  AddHeading(t, "LEN", "PROCEDURE LEN(v: array): LONGINT");
  AddHeading(t, "LEN", "PROCEDURE LEN(v: array; n: integer constant): LONGINT");
  AddHeading(t, "LONG", "PROCEDURE LONG(x: SHORTINT, INTEGER, REAL, HUGEINT or SYSTEM.INTn): a larger type");
  AddHeading(t, "MAX", "PROCEDURE MAX(T: basic type or SET): T or INTEGER");
  AddHeading(t, "MIN", "PROCEDURE MIN(T: basic type or SET): T or INTEGER");
  AddHeading(t, "ODD", "PROCEDURE ODD(x: integer type): BOOLEAN");
  AddHeading(t, "ORD", "PROCEDURE ORD(x: CHAR or set type): INTEGER, HUGEINT for a SET64");
  AddHeading(t, "SHORT", "PROCEDURE SHORT(x: LONGINT, INTEGER, LONGREAL, HUGEINT or SYSTEM.INTn): a smaller type");
  AddHeading(t, "SIZE", "PROCEDURE SIZE(T: any type): INTEGER");
  AddHeading(t, "VAL", "PROCEDURE VAL(T: integer type; x: integer type): T");
  AddHeading(t, "ASSERT", "PROCEDURE ASSERT(x: BOOLEAN)");
  AddHeading(t, "ASSERT", "PROCEDURE ASSERT(x: BOOLEAN; n: integer constant)");
  AddHeading(t, "COPY", "PROCEDURE COPY(x: character array or string; VAR v: character array)");
  AddHeading(t, "DEC", "PROCEDURE DEC(VAR v: integer type)");
  AddHeading(t, "DEC", "PROCEDURE DEC(VAR v: integer type; n: integer type)");
  AddHeading(t, "EXCL", "PROCEDURE EXCL(VAR v: SET; x: integer type)");
  AddHeading(t, "HALT", "PROCEDURE HALT(n: integer constant)");
  AddHeading(t, "INC", "PROCEDURE INC(VAR v: integer type)");
  AddHeading(t, "INC", "PROCEDURE INC(VAR v: integer type; n: integer type)");
  AddHeading(t, "INCL", "PROCEDURE INCL(VAR v: SET; x: integer type)");
  AddHeading(t, "NEW", "PROCEDURE NEW(VAR v: pointer type)");
  AddHeading(t, "NEW", "PROCEDURE NEW(VAR v: pointer to open array; n0, n1: integer type)");
  t := RopeTables.New(NIL); systemHeadings := t;
  AddHeading(t, "ADR", "PROCEDURE ADR(v: any variable): ADDRESS");
  AddHeading(t, "BIT", "PROCEDURE BIT(a: ADDRESS; n: integer type): BOOLEAN");
  AddHeading(t, "GET", "PROCEDURE GET(a: ADDRESS; VAR v: basic, pointer or procedure type)");
  AddHeading(t, "PUT", "PROCEDURE PUT(a: ADDRESS; x: basic, pointer or procedure type)");
  AddHeading(t, "LSH", "PROCEDURE LSH(x: integer type or SET; n: integer type): type of x");
  AddHeading(t, "ROT", "PROCEDURE ROT(x: integer type or SET; n: integer type): type of x");
  AddHeading(t, "MOVE", "PROCEDURE MOVE(a0, a1: ADDRESS; n: integer type)");
  AddHeading(t, "NEW", "PROCEDURE NEW(VAR v: pointer type; n: integer type)");
  AddHeading(t, "VAL", "PROCEDURE VAL(T: any type; x: any expression): T")
END InitHeadings;

PROCEDURE CopyHeadings(table: RopeTables.Table; name: Rope; VAR labels: Ropes.PieceList);
VAR e: RopeTables.Entry; i: LONGINT;
BEGIN
  e := RopeTables.Find(table, name);
  IF e # NIL THEN
    FOR i := 0 TO e(Headings).forms.n - 1 DO Ropes.AppendPiece(labels, e(Headings).forms.items[i]) END
  END
END CopyHeadings;

PROCEDURE HeadingOf(doc: Document; VAR callee: PlsScanner.Designator; VAR pos: PlsScanner.Pos): Rope;
(* _heading_of: the heading of the procedure callee (a designator)
   names, of one line; for a variable or a field of a procedure type,
   one made from the type: "PROCEDURE h(x: INTEGER)". NIL if none. *)
VAR here: PlsMembers.Context; r: ServerResolver; head, name, module, shown, rest: Rope;
    t, record: PlsMembers.Type; sym: PlsScanner.Symbol; outline: PlsScanner.Symbol;
    names, kinds, decls: Ropes.PieceList; i: LONGINT; member: PlsMembers.Member;
BEGIN
  IF callee.n = 0 THEN RETURN NIL END;
  here := PlsMembers.NewContext(S(""), doc.text, TRUE);
  r := NewResolver(doc.path);
  head := callee.s[0].name;
  IF (callee.s[callee.n - 1].kind # PlsScanner.selName)
     & (callee.s[callee.n - 1].kind # PlsScanner.selField) THEN
    RETURN NIL
  END;
  name := callee.s[callee.n - 1].name;
  IF callee.n = 1 THEN
    outline := PlsScanner.Outline(here.tl);
    IF outline # NIL THEN
      sym := PlsScanner.FindInScope(outline, head, pos);
      IF (sym # NIL) & (sym.kind = PlsScanner.functionKind) THEN RETURN Collapse(sym.detail) END
    END;
    t := PlsMembers.VariableType(here, head, pos)
  ELSIF (callee.n = 2) & (PlsMembers.ImportOf(here, head) # NIL)
        & (PlsMembers.VariableType(here, head, pos) = NIL) THEN
    module := PlsMembers.ImportOf(here, head);
    shown := PlsPoc.ShowModule(project, module, doc.path);
    IF ~Empty(shown) THEN
      PlsPoc.InterfaceNames(shown, names, kinds, decls);
      FOR i := 0 TO names.n - 1 DO
        IF Ropes.Equal(names.items[i], name) & Ropes.EqualString(kinds.items[i], "PROCEDURE") THEN
          RETURN decls.items[i]
        END
      END
    ELSE
      sym := TopLevel(PlsPoc.SourceOf(project, module, doc.path), name);
      IF (sym # NIL) & (sym.kind = PlsScanner.functionKind) & sym.exported THEN
        RETURN Collapse(sym.detail)
      END
    END;
    t := r.Named(here, head, name, FALSE)
  ELSE
    record := r.Record(r.DesignatorType(callee, callee.n - 1, here, pos));
    IF record = NIL THEN RETURN NIL END;
    member := r.Member(record, name);
    IF member = NIL THEN RETURN NIL END;
    IF ~member.isField THEN RETURN Collapse(member.detail) END;
    t := member.type
  END;
  t := r.Resolve(t);
  IF (t = NIL) OR ~PlsMembers.IsProcedure(t) THEN RETURN NIL END;
  rest := PlsScanner.TypeText(t.tl, t.start);
  rest := Ropes.TrimLeft(Ropes.Substring(rest, 9, Ropes.Length(rest) - 9));
  RETURN Ropes.Cat(Cat3("PROCEDURE ", name, ""), rest)
END HeadingOf;

PROCEDURE HeadingsOf(doc: Document; VAR callee: PlsScanner.Designator; VAR pos: PlsScanner.Pos;
                     VAR labels: Ropes.PieceList);
(* _headings_of: the headings of the procedure callee names: its own,
   or a predeclared procedure's forms (INC(v), INC(v, n)) *)
VAR heading, name: Rope; here: PlsMembers.Context; i: LONGINT; module: PlsScanner.Symbol;
BEGIN
  Ropes.ClearList(labels);
  heading := HeadingOf(doc, callee, pos);
  IF heading # NIL THEN Ropes.AppendPiece(labels, heading); RETURN END;
  IF callee.n = 0 THEN RETURN END;
  FOR i := 0 TO callee.n - 1 DO
    IF (callee.s[i].kind # PlsScanner.selName) & (callee.s[i].kind # PlsScanner.selField) THEN RETURN END
  END;
  here := PlsMembers.NewContext(S(""), doc.text, TRUE);
  name := callee.s[callee.n - 1].name;
  IF callee.n = 1 THEN
    module := PlsScanner.Outline(here.tl);
    IF (module # NIL) & (PlsScanner.FindInScope(module, name, pos) = NIL)
       & (PlsMembers.VariableType(here, name, pos) = NIL) THEN
      CopyHeadings(predeclaredHeadings, name, labels)
    END
  ELSIF (callee.n = 2) & Ropes.EqualString(PlsMembers.ImportOf(here, callee.s[0].name), "SYSTEM")
        & (PlsMembers.VariableType(here, callee.s[0].name, pos) = NIL) THEN
    CopyHeadings(systemHeadings, name, labels)
  END
END HeadingsOf;

PROCEDURE OnSignatureHelp(params: Json.Value): Json.Value;
(* The heading of the procedure whose arguments the position is in, its
   parameter there marked: a procedure in scope, M.P, a type-bound
   procedure (x.P, x.P^), or a variable or field of a procedure type *)
VAR doc: Document; lines: Ropes.Pieces; line, char, active, n, i, count, ap, chosen: LONGINT;
    text: Rope; callee: PlsScanner.Designator; pos: PlsScanner.Pos; labels: Ropes.PieceList;
    signatures, parameters, span: Json.Array; sig, parameter, result: Json.Object;
    ps: PlsScanner.Params; actives: Longs;
BEGIN
  IF ~DocumentAt(params, doc, lines, line, char) THEN RETURN NIL END;
  text := UpTo(lines, line, Ropes.Substring(lines[line], 0, char));
  IF ~PlsScanner.InCode(text) THEN RETURN NIL END;
  IF ~PlsScanner.OpenCall(PlsScanner.Tokenize(text), callee, active) THEN RETURN NIL END;
  pos.line := line; pos.col := char;
  HeadingsOf(doc, callee, pos, labels);
  IF labels.n = 0 THEN RETURN NIL END;
  signatures := Json.NewArray(); chosen := -1;
  NEW(actives, labels.n);
  FOR n := 0 TO labels.n - 1 DO
    PlsScanner.Parameters(labels.items[n], ps);
    parameters := Json.NewArray(); count := 0;
    FOR i := 0 TO ps.n - 1 DO
      IF ~ps.p[i].receiver THEN
        span := Json.NewArray(); span.AppendInt(ps.p[i].start); span.AppendInt(ps.p[i].end);
        parameter := Json.NewObject();
        parameter.Put("label", span); parameter.PutRope("documentation", ps.p[i].decl);
        parameters.Append(parameter); INC(count)
      END
    END;
    ap := count - 1;
    IF ap < 0 THEN ap := 0 END;
    IF active < ap THEN ap := active END;
    actives[n] := ap;
    sig := Json.NewObject();
    sig.PutRope("label", labels.items[n]);
    sig.Put("parameters", parameters);
    sig.PutInt("activeParameter", ap);
    signatures.Append(sig);
    IF (chosen < 0) & (active < count) THEN chosen := n END
  END;
  IF chosen < 0 THEN chosen := labels.n - 1 END;
  result := Json.NewObject();
  result.Put("signatures", signatures);
  result.PutInt("activeSignature", chosen);
  result.PutInt("activeParameter", actives[chosen]);
  RETURN result
END OnSignatureHelp;

(* -- references and highlights *)

PROCEDURE DocOfParams(params: Json.Value): Document;
BEGIN RETURN DocumentOf(StringField(TextDocument(params), "uri"))
END DocOfParams;

PROCEDURE OnReferences(params: Json.Value): Json.Value;
VAR doc: Document; ix, other: PlsIndex.Index; e: PlsIndex.Entry; t: PlsIndex.Target;
    withDecl, declared: BOOLEAN; result, out: Json.Array; key: Rope;
    paths: Ropes.PieceList; i, j: LONGINT; o: PlsIndex.Occurrences; where: Json.Object;
    lines: Ropes.Pieces; span: PlsIndex.Span;
BEGIN
  doc := DocOfParams(params);
  e := EntryOf(doc, params, ix);
  IF (e = NIL) OR ~PlsIndex.TargetOf(ix, e, t) THEN RETURN NIL END;
  withDecl := Truthy(Field(ObjectField(AsObject(params), "context"), "includeDeclaration"));
  result := Json.NewArray(); declared := FALSE;
  Ropes.ClearList(paths);
  IF t.kind = PlsIndex.local THEN Ropes.AppendPiece(paths, doc.path)
  ELSE
    IF Ropes.Equal(t.module, ix.module) THEN key := doc.path
    ELSE key := PlsPoc.ModuleKey(project, t.module, doc.path)
    END;
    PlsPoc.UsersOf(project, key, paths)
  END;
  FOR i := 0 TO paths.n - 1 DO
    IF t.kind = PlsIndex.local THEN other := ix ELSE other := ProjectIndex(paths.items[i]) END;
    IF other # NIL THEN
      PlsIndex.OccurrencesOf(other, t, FALSE, o);
      IF o.n > 0 THEN lines := LinesOf(paths.items[i]) END;
      FOR j := 0 TO o.n - 1 DO
        IF o.o[j].isDecl THEN declared := TRUE END;
        IF withDecl OR ~o.o[j].isDecl THEN
          span := o.o[j].span;
          result.Append(Location(paths.items[i], Range(lines, span.line, span.start, span.line, span.end)))
        END
      END
    END
  END;
  IF withDecl & ~declared & (t.kind = PlsIndex.ext) THEN
    where := ExternalLocation(t.module, t.name, doc);
    IF where # NIL THEN
      out := Json.NewArray(); out.Append(where);
      FOR i := 0 TO result.length - 1 DO out.Append(result.Item(i)) END;
      result := out
    END
  END;
  RETURN result
END OnReferences;

PROCEDURE OnDocumentHighlight(params: Json.Value): Json.Value;
VAR doc: Document; ix: PlsIndex.Index; e: PlsIndex.Entry; t: PlsIndex.Target;
    o: PlsIndex.Occurrences; lines: Ropes.Pieces; result: Json.Array; h: Json.Object;
    s: PlsIndex.Span; j: LONGINT;
BEGIN
  doc := DocOfParams(params);
  e := EntryOf(doc, params, ix);
  IF (e = NIL) OR ~PlsIndex.TargetOf(ix, e, t) THEN RETURN NIL END;
  lines := PlsPositions.SplitLines(doc.text);
  PlsIndex.OccurrencesOf(ix, t, TRUE, o);
  result := Json.NewArray();
  FOR j := 0 TO o.n - 1 DO
    s := o.o[j].span;
    h := Json.NewObject();
    h.Put("range", Range(lines, s.line, s.start, s.line, s.end));
    h.PutInt("kind", 1);
    result.Append(h)
  END;
  RETURN result
END OnDocumentHighlight;

(* -- rename *)

PROCEDURE NewPlaces(): Places;
VAR p: Places;
BEGIN
  NEW(p); p.n := 0; NEW(p.line, 8); NEW(p.start, 8); NEW(p.end, 8);
  RETURN p
END NewPlaces;

PROCEDURE AddPlace(p: Places; s: PlsIndex.Span);
(* s among p's places, sorted, once *)
VAR i, j: LONGINT; line, start, end: Longs;
BEGIN
  i := 0;
  WHILE (i < p.n) & ((p.line[i] < s.line) OR (p.line[i] = s.line) & ((p.start[i] < s.start)
      OR (p.start[i] = s.start) & (p.end[i] < s.end))) DO INC(i)
  END;
  IF (i < p.n) & (p.line[i] = s.line) & (p.start[i] = s.start) & (p.end[i] = s.end) THEN RETURN END;
  IF p.n = LEN(p.line^) THEN
    NEW(line, 2 * p.n); NEW(start, 2 * p.n); NEW(end, 2 * p.n);
    FOR j := 0 TO p.n - 1 DO line[j] := p.line[j]; start[j] := p.start[j]; end[j] := p.end[j] END;
    p.line := line; p.start := start; p.end := end
  END;
  FOR j := p.n TO i + 1 BY -1 DO
    p.line[j] := p.line[j - 1]; p.start[j] := p.start[j - 1]; p.end[j] := p.end[j - 1]
  END;
  p.line[i] := s.line; p.start[i] := s.start; p.end[i] := s.end;
  INC(p.n)
END AddPlace;

PROCEDURE AddOccurrences(p: Places; ix: PlsIndex.Index; VAR t: PlsIndex.Target);
VAR o: PlsIndex.Occurrences; j: LONGINT;
BEGIN
  PlsIndex.OccurrencesOf(ix, t, TRUE, o);
  FOR j := 0 TO o.n - 1 DO AddPlace(p, o.o[j].span) END
END AddOccurrences;

PROCEDURE IsRenamableKind(VAR kind: PlsIndex.Kind; method: BOOLEAN): BOOLEAN;
BEGIN
  RETURN (kind = "const") OR (kind = "type") OR (kind = "var") OR (kind = "param")
    OR (kind = "proc") OR (kind = "field") OR method & (kind = "method")
END IsRenamableKind;

PROCEDURE IsMemberKind(VAR kind: PlsIndex.Kind): BOOLEAN;
BEGIN RETURN (kind = "field") OR (kind = "method")
END IsMemberKind;

PROCEDURE CheckParam(ix: PlsIndex.Index; decl: PlsIndex.Decl): BOOLEAN;
(* _check_param: refuses a parameter of a procedure declared forward *)
VAR owner: PlsIndex.Decl; i: LONGINT; u: PlsIndex.Use;
BEGIN
  IF decl.kind = "param" THEN
    owner := NIL;
    IF decl.scope # PlsIndex.none THEN owner := PlsIndex.DeclAt(ix, decl.scope) END;
    IF owner # NIL THEN
      FOR i := 0 TO ix.nu - 1 DO
        u := ix.uses[i];
        IF (u.local = owner.at) & PlsIndex.IsForward(ix, u) THEN
          Fail(Ropes.AppendString(owner.name,
            " has a forward declaration, whose parameters poc's index does not give"));
          RETURN FALSE
        END
      END
    END
  END;
  RETURN TRUE
END CheckParam;

PROCEDURE Renamable(doc: Document; params: Json.Value; VAR ix: PlsIndex.Index; VAR decl: PlsIndex.Decl;
                    VAR e: PlsIndex.Entry; VAR family: PlsIndex.DeclList): BOOLEAN;
(* _renamable: ix, the declaration to rename, the entry at the position,
   the declarations whose names change with it: itself, or for a
   type-bound procedure those it overrides or is overridden by; FALSE,
   having failed saying why, for a name pocls will not rename *)
VAR t: PlsIndex.Target; i: LONGINT; d: PlsIndex.Decl;
BEGIN
  IF doc = NIL THEN Fail(S("pocls does not have this document")); RETURN FALSE END;
  IF ~project.hasIndex THEN
    Fail(S("renaming needs a poc that writes a name index (-index)")); RETURN FALSE
  END;
  IF DocIndex(doc) = NIL THEN Fail(S("poc has no index of this text yet (does it parse?)")); RETURN FALSE END;
  e := EntryOf(doc, params, ix);
  IF e = NIL THEN Fail(S("no name declared in this module here")); RETURN FALSE END;
  IF ix.errors THEN Fail(S("poc finds errors in this module: fix them first")); RETURN FALSE END;
  decl := NIL;
  IF PlsIndex.TargetOf(ix, e, t) THEN decl := PlsIndex.Declaration(ix, t) END;
  IF decl = NIL THEN
    IF e IS PlsIndex.Use THEN Fail(Ropes.AppendString(e(PlsIndex.Use).text, " is declared in another module"))
    ELSE Fail(S("not a name pocls can rename"))
    END;
    RETURN FALSE
  END;
  family.d := NIL; family.n := 0;
  IF decl.kind = "method" THEN
    (* those it overrides and those that override it change with it *)
    IF ix.format < 2 THEN
      Fail(S("renaming a type-bound procedure needs a newer poc, whose index says what each overrides"));
      RETURN FALSE
    END;
    PlsIndex.OverrideFamily(ix, decl, family);
    FOR i := 0 TO family.n - 1 DO
      IF family.d[i].overridesExternal # NIL THEN
        Fail(Ropes.AppendString(decl.name, " overrides a type-bound procedure another module declares"));
        RETURN FALSE
      END
    END
  ELSIF ~IsRenamableKind(decl.kind, FALSE) THEN
    Fail(Cat3("pocls cannot rename an import, ", decl.name, "")); RETURN FALSE
  ELSE PlsIndex.AddDecl(family, decl)
  END;
  FOR i := 0 TO family.n - 1 DO
    d := family.d[i];
    IF d.mark # "." THEN
      Fail(Ropes.AppendString(decl.name,
        " is exported: other modules may use it; rename it across the project instead"));
      RETURN FALSE
    END;
    IF d.span = NIL THEN Fail(Cat3("poc's index does not say where ", d.name, " is")); RETURN FALSE END
  END;
  RETURN CheckParam(ix, decl)
END Renamable;

PROCEDURE RecordOf(ix: PlsIndex.Index; decl: PlsIndex.Decl; path: Rope; VAR resolver: ServerResolver;
                   VAR here: PlsMembers.Context; VAR start: LONGINT): BOOLEAN;
(* _record_of: a resolver, the module as a PlsMembers.Context, and the
   token of the RECORD decl (a field or a type-bound procedure) is
   declared in; FALSE when pocls cannot tell *)
VAR tl: PlsScanner.TokenList; k: LONGINT; h: PlsScanner.Header; name: Rope; record: PlsMembers.Type;
BEGIN
  IF decl.span = NIL THEN RETURN FALSE END;
  k := PlsIndex.TokenAt(ix, decl.span.line, decl.span.start);
  IF k < 0 THEN RETURN FALSE END;
  tl := PlsIndex.Tokens(ix);
  PlsScanner.ParseHeaderOf(tl, h);
  name := h.name;
  IF name = NIL THEN name := S("") END;
  here := PlsMembers.NewContext(name, ix.text, TRUE);
  resolver := NewResolver(path);
  IF decl.kind = "field" THEN start := PlsScanner.EnclosingRecord(here.tl, k)
  ELSE   (* PROCEDURE (r: T) P: T's record *)
    IF (k < 2) OR ~Ropes.EqualString(tl.t[k - 1].text, ")") THEN RETURN FALSE END;
    record := resolver.Record(resolver.Named(here, NIL, tl.t[k - 2].text, TRUE));
    IF record = NIL THEN RETURN FALSE END;
    start := record.start
  END;
  RETURN start >= 0
END RecordOf;

PROCEDURE BaseWith(ix: PlsIndex.Index; decl: PlsIndex.Decl; path, new: Rope): Rope;
(* _base_with: the base type, as written, of the record decl (a field or
   a type-bound procedure) is declared in, whose members (its base
   types' too) include new; NIL when none does or pocls cannot tell *)
VAR resolver: ServerResolver; here: PlsMembers.Context; start, base, next: LONGINT;
    fs: PlsScanner.Fields; record: PlsMembers.Type; qualifier, name: Rope;
BEGIN
  IF ~RecordOf(ix, decl, path, resolver, here, start) THEN RETURN NIL END;
  PlsScanner.RecordFields(here.tl, start, base, fs);
  IF base < 0 THEN RETURN NIL END;
  record := resolver.Record(PlsMembers.NewType(here.tl, base, here));
  IF (record = NIL) OR (resolver.Member(record, new) = NIL) THEN RETURN NIL END;
  qualifier := NIL;
  IF ~PlsScanner.Qualident(here.tl, base, qualifier, name, next) THEN RETURN S("its base type") END;
  IF qualifier = NIL THEN RETURN name END;
  RETURN Ropes.Cat(Ropes.AppendChar(qualifier, "."), name)
END BaseWith;

PROCEDURE CheckBase(ix: PlsIndex.Index; decl: PlsIndex.Decl; path, new: Rope): BOOLEAN;
(* _check_bases, for one declaration: refuses new for a field or
   type-bound procedure when a base type of its record has a member
   named new, read from the interface of the module that declares it:
   one this module never names, which its text does not show *)
VAR base: Rope; b: Ropes.Builder;
BEGIN
  IF IsMemberKind(decl.kind) & (decl.span # NIL) THEN
    base := BaseWith(ix, decl, path, new);
    IF base # NIL THEN
      Ropes.StartBuilder(b);
      Ropes.PutRope(b, new); Ropes.PutString(b, " is already a field or type-bound procedure of ");
      Ropes.PutRope(b, base); Ropes.PutString(b, ", a base type of ");
      Ropes.PutRope(b, decl.name); Ropes.PutString(b, "'s record");
      Fail(Ropes.Built(b));
      RETURN FALSE
    END
  END;
  RETURN TRUE
END CheckBase;

PROCEDURE Extending(idx: PlsIndex.Index; path, new: Rope; VAR recModules, recNames: Ropes.PieceList): Rope;
(* _extending: the name of a field or type-bound procedure named new
   that the module at path declares in an extension of one of the
   records (recModules[i], recNames[i]); NIL when there is none *)
VAR i, j, k, start: LONGINT; d: PlsIndex.Decl; resolver: ServerResolver; here: PlsMembers.Context;
    modules, names: Ropes.PieceList;
BEGIN
  FOR i := 0 TO idx.nd - 1 DO
    d := idx.decls[i];
    IF IsMemberKind(d.kind) & Ropes.Equal(d.name, new) & RecordOf(idx, d, path, resolver, here, start) THEN
      resolver.BaseNames(PlsMembers.NewType(here.tl, start, here), modules, names);
      FOR j := 0 TO modules.n - 1 DO
        FOR k := 0 TO recModules.n - 1 DO
          IF Ropes.Equal(modules.items[j], recModules.items[k])
              & Ropes.Equal(names.items[j], recNames.items[k]) THEN
            IF ~Empty(d.record) THEN RETURN d.record END;
            RETURN d.name
          END
        END
      END
    END
  END;
  RETURN NIL
END Extending;

PROCEDURE InWords(words: ARRAY OF CHAR; w: Rope): BOOLEAN;
VAR p: Ropes.Pieces; i: LONGINT;
BEGIN
  p := Ropes.SplitArray(S(words), " ");
  FOR i := 0 TO LEN(p^) - 1 DO IF Ropes.Equal(p[i], w) THEN RETURN TRUE END END;
  RETURN FALSE
END InWords;

PROCEDURE CheckNewName(new: Rope): BOOLEAN;
VAR i, n: LONGINT; ch: CHAR; ok: BOOLEAN;
BEGIN
  n := Ropes.Length(new); ok := n > 0;
  FOR i := 0 TO n - 1 DO
    ch := Ropes.Fetch(new, i);
    IF ~(IsIdentChar(ch) & ((i > 0) OR ~IsDigit(ch))) THEN ok := FALSE END
  END;
  IF ~ok THEN Fail(Ropes.AppendString(Repr(new), " is not an identifier")); RETURN FALSE END;
  IF InWords(Keywords, new) OR InWords(UniverseTypes, new) OR InWords(UniverseConstants, new)
      OR InWords(UniverseProcedures, new) OR InWords(SystemTypes, new)
      OR InWords(SystemProcedures, new) OR Ropes.EqualString(new, "SYSTEM") THEN
    Fail(Ropes.AppendString(new, " is a keyword or a predeclared name")); RETURN FALSE
  END;
  RETURN TRUE
END CheckNewName;

PROCEDURE OnPrepareRename(params: Json.Value): Json.Value;
VAR doc: Document; ix: PlsIndex.Index; decl: PlsIndex.Decl; e: PlsIndex.Entry;
    family: PlsIndex.DeclList; result: Json.Object; lines: Ropes.Pieces;
BEGIN
  doc := DocOfParams(params);
  IF ~Renamable(doc, params, ix, decl, e, family) THEN RETURN NIL END;
  lines := PlsPositions.SplitLines(doc.text);
  result := Json.NewObject();
  result.Put("range", Range(lines, e.span.line, e.span.start, e.span.line, e.span.end));
  result.PutRope("placeholder", decl.name);
  RETURN result
END OnPrepareRename;

PROCEDURE PlaceEdits(lines: Ropes.Pieces; p: Places; new: Rope; annotate: BOOLEAN): Json.Array;
VAR edits: Json.Array; e: Json.Object; j: LONGINT;
BEGIN
  edits := Json.NewArray();
  FOR j := 0 TO p.n - 1 DO
    e := Json.NewObject();
    e.Put("range", Range(lines, p.line[j], p.start[j], p.line[j], p.end[j]));
    e.PutRope("newText", new);
    IF annotate THEN e.PutStr("annotationId", RenameAcross) END;
    edits.Append(e)
  END;
  RETURN edits
END PlaceEdits;

PROCEDURE OnRename(params: Json.Value): Json.Value;
VAR doc: Document; ix: PlsIndex.Index; decl: PlsIndex.Decl; e: PlsIndex.Entry;
    family: PlsIndex.DeclList; new: Rope; tl: PlsScanner.TokenList; k: LONGINT;
    p: Places; t: PlsIndex.Target; result, changes: Json.Object;
BEGIN
  doc := DocOfParams(params);
  IF ~Renamable(doc, params, ix, decl, e, family) THEN RETURN NIL END;
  new := StringField(AsObject(params), "newName");
  IF new = NIL THEN new := S("") END;
  IF ~CheckNewName(new) THEN RETURN NIL END;
  IF Ropes.Equal(new, decl.name) THEN RETURN NIL END;
  tl := PlsScanner.Tokenize(doc.text);
  FOR k := 0 TO tl.n - 1 DO
    IF (tl.t[k].kind = PlsScanner.ident) & Ropes.Equal(tl.t[k].text, new) THEN
      Fail(Ropes.AppendString(new, " is already a name in this module")); RETURN NIL
    END
  END;
  FOR k := 0 TO family.n - 1 DO
    IF ~CheckBase(ix, family.d[k], doc.path, new) THEN RETURN NIL END
  END;
  p := NewPlaces();
  FOR k := 0 TO family.n - 1 DO
    IF PlsIndex.TargetOf(ix, family.d[k], t) THEN AddOccurrences(p, ix, t) END
  END;
  changes := Json.NewObject();
  changes.Set(doc.uri, PlaceEdits(PlsPositions.SplitLines(doc.text), p, new, FALSE));
  result := Json.NewObject();
  result.Put("changes", changes);
  RETURN result
END OnRename;

(* -- rename across the project (a command of its own) *)

PROCEDURE InFamily(f: FamilyMember; VAR t: PlsIndex.Target): BOOLEAN;
BEGIN
  WHILE f # NIL DO
    IF PlsIndex.SameTarget(f.target, t) THEN RETURN TRUE END;
    f := f.next
  END;
  RETURN FALSE
END InFamily;

PROCEDURE Declared(VAR t: PlsIndex.Target; fromPath: Rope; via: PlsIndex.Decl;
                   VAR path: Rope; VAR idx: PlsIndex.Index; VAR decl: PlsIndex.Decl): BOOLEAN;
(* _declared: the module (path, idx) that declares t, of the project,
   and its declaration there, which pocls can rename; via, the
   type-bound procedure that led to it, if any *)
VAR what, key, where, base: Rope; ix: PlsIndex.Index; b: Ropes.Builder;
BEGIN
  IF t.kind = PlsIndex.ext THEN what := t.name ELSE what := S("this name") END;
  IF t.kind = PlsIndex.local THEN path := t.path
  ELSE
    key := PlsPoc.ModuleKey(project, t.module, fromPath);
    ix := PlsPoc.StoredIndex(project, fromPath);
    IF (ix # NIL) & Ropes.Equal(ix.module, t.module) THEN key := fromPath END;
    IF Ropes.HasPrefix(key, "library:") OR Ropes.HasPrefix(key, "none:") THEN
      IF Ropes.HasPrefix(key, "library:") THEN where := Cat3("the library module ", t.module, "")
      ELSE where := Ropes.AppendString(t.module, ", whose source pocls does not find")
      END;
      Ropes.StartBuilder(b);
      IF via # NIL THEN
        Ropes.PutRope(b, via.name); Ropes.PutString(b, " overrides a type-bound procedure of ");
        Ropes.PutRope(b, where); Ropes.PutString(b, ", outside the project")
      ELSE
        Ropes.PutRope(b, what); Ropes.PutString(b, " is declared in "); Ropes.PutRope(b, where)
      END;
      Fail(Ropes.Built(b));
      RETURN FALSE
    END;
    path := key
  END;
  base := PlsPaths.Basename(path);
  idx := ProjectIndex(path);
  IF idx = NIL THEN Fail(Cat3("poc has no index of ", base, " (does it parse?)")); RETURN FALSE END;
  IF idx.errors THEN Fail(Cat3("poc finds errors in ", base, ": fix them first")); RETURN FALSE END;
  decl := PlsIndex.Declaration(idx, t);
  IF decl = NIL THEN
    Fail(Ropes.Cat(Cat3("poc's index of ", base, " does not declare "), what)); RETURN FALSE
  END;
  IF ~IsRenamableKind(decl.kind, TRUE) THEN
    Fail(Cat3("pocls cannot rename an import, ", decl.name, "")); RETURN FALSE
  END;
  IF decl.span = NIL THEN Fail(Cat3("poc's index does not say where ", decl.name, " is")); RETURN FALSE END;
  RETURN CheckParam(idx, decl)
END Declared;

PROCEDURE FamilyAcross(VAR target: PlsIndex.Target; fromPath: Rope; VAR family: FamilyMember): BOOLEAN;
(* _family_across: target and, for a type-bound procedure, every one of
   the project's that overrides it or that it overrides, directly or
   not, each with the module that declares it, target first *)
TYPE
  Todo = POINTER TO RECORD t: PlsIndex.Target; from: Rope; via: PlsIndex.Decl; next: Todo END;
VAR todo, item: Todo; last, fm: FamilyMember; path, overridden, module, name, oe: Rope;
    idx, other: PlsIndex.Index; decl, d: PlsIndex.Decl; fam: PlsIndex.DeclList;
    i, j, k: LONGINT; t, here: PlsIndex.Target; users: Ropes.PieceList;

  PROCEDURE Push(VAR t: PlsIndex.Target; from: Rope; via: PlsIndex.Decl);
  VAR n: Todo;
  BEGIN NEW(n); n.t := t; n.from := from; n.via := via; n.next := todo; todo := n
  END Push;

BEGIN
  family := NIL; last := NIL; todo := NIL;
  Push(target, fromPath, NIL);
  WHILE todo # NIL DO
    item := todo; todo := todo.next;
    IF ~InFamily(family, item.t) THEN
      IF ~Declared(item.t, item.from, item.via, path, idx, decl) THEN RETURN FALSE END;
      NEW(fm); fm.target := item.t; fm.path := path; fm.index := idx; fm.decl := decl; fm.next := NIL;
      IF last = NIL THEN family := fm ELSE last.next := fm END;
      last := fm;
      IF decl.kind = "method" THEN
        IF idx.format < 2 THEN
          Fail(S("renaming a type-bound procedure needs a newer poc, whose index says what each overrides"));
          RETURN FALSE
        END;
        PlsIndex.OverrideFamily(idx, decl, fam);
        FOR i := 0 TO fam.n - 1 DO
          d := fam.d[i];
          IF PlsIndex.TargetOf(idx, d, t) THEN Push(t, path, decl) END;
          oe := d.overridesExternal;
          IF oe # NIL THEN
            IF Ropes.EqualString(oe, "-") THEN
              Fail(Ropes.AppendString(d.name,
                " overrides a type-bound procedure whose record poc's index does not name"));
              RETURN FALSE
            END;
            k := Ropes.IndexChar(oe, ".", 0);
            IF k < 0 THEN module := oe; name := S("")
            ELSE module := Ropes.Substring(oe, 0, k); name := Ropes.Substring(oe, k + 1, Ropes.Length(oe) - k - 1)
            END;
            PlsIndex.Ext(module, name, t); Push(t, path, decl)
          END
        END;
        IF PlsIndex.TargetOf(idx, decl, here) & (here.kind = PlsIndex.ext) THEN
          overridden := Ropes.Cat(Ropes.AppendChar(here.module, "."), here.name);
          PlsPoc.UsersOf(project, path, users);
          FOR j := 0 TO users.n - 1 DO
            IF ~Ropes.Equal(users.items[j], path) THEN
              other := ProjectIndex(users.items[j]);
              IF other # NIL THEN
                FOR i := 0 TO other.nd - 1 DO
                  d := other.decls[i];
                  IF (d.kind = "method") & (d.overridesExternal # NIL)
                      & Ropes.Equal(d.overridesExternal, overridden)
                      & PlsIndex.TargetOf(other, d, t) THEN
                    Push(t, users.items[j], decl)
                  END
                END
              END
            END
          END
        END
      END
    END
  END;
  RETURN TRUE
END FamilyAcross;

PROCEDURE AddOnceTo(VAR l: Ropes.PieceList; r: Rope);
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO l.n - 1 DO IF Ropes.Equal(l.items[i], r) THEN RETURN END END;
  Ropes.AppendPiece(l, r)
END AddOnceTo;

PROCEDURE InPieces(VAR l: Ropes.PieceList; r: Rope): BOOLEAN;
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO l.n - 1 DO IF Ropes.Equal(l.items[i], r) THEN RETURN TRUE END END;
  RETURN FALSE
END InPieces;

PROCEDURE ProjectRename(doc: Document; args: Json.Object; new: Rope; VAR old: Rope;
                        places: RopeTables.Table): BOOLEAN;
(* _project_rename: old, the name, and in places (path -> Places) every
   place in the project's modules that names what is at the position,
   or a member of its override family; FALSE, having failed saying
   why, when pocls will not rename it *)
VAR ix, idx: PlsIndex.Index; e: PlsIndex.Entry; t: PlsIndex.Target; family, fm: FamilyMember;
    first, d: PlsIndex.Decl; declaring, users, us, recModules, recNames: Ropes.PieceList;
    i, k: LONGINT; members, has, clash: BOOLEAN; h: PlsScanner.Header; path, text, base, where: Rope;
    tl: PlsScanner.TokenList; spans: Places; b: Ropes.Builder; v: Json.Value;
BEGIN
  IF doc = NIL THEN Fail(S("pocls does not have this document")); RETURN FALSE END;
  IF ~project.hasIndex THEN
    Fail(S("renaming needs a poc that writes a name index (-index)")); RETURN FALSE
  END;
  IF DocIndex(doc) = NIL THEN Fail(S("poc has no index of this text yet (does it parse?)")); RETURN FALSE END;
  v := args.Get("position");
  IF (v = NIL) OR ~(v IS Json.Object) THEN Fail(S("no position")); RETURN FALSE END;
  e := EntryOf(doc, args, ix);
  IF e = NIL THEN Fail(S("no name here")); RETURN FALSE END;
  IF ~PlsIndex.TargetOf(ix, e, t) THEN Fail(S("not a name pocls can rename")); RETURN FALSE END;
  IF ~CheckNewName(new) THEN RETURN FALSE END;
  IF ~FamilyAcross(t, doc.path, family) THEN RETURN FALSE END;
  first := family.decl; old := first.name;
  IF Ropes.Equal(new, first.name) THEN RETURN TRUE END;
  (* every module that can name a member of the family, by the modules
     that declare them *)
  Ropes.ClearList(declaring); Ropes.ClearList(users);
  fm := family;
  WHILE fm # NIL DO
    AddOnceTo(declaring, fm.path);
    AddOnceTo(users, fm.path);
    IF fm.target.kind # PlsIndex.local THEN
      PlsPoc.UsersOf(project, fm.path, us);
      FOR i := 0 TO us.n - 1 DO AddOnceTo(users, us.items[i]) END
    END;
    fm := fm.next
  END;
  fm := family;
  WHILE fm # NIL DO
    IF ~CheckBase(fm.index, fm.decl, fm.path, new) THEN RETURN FALSE END;
    fm := fm.next
  END;
  members := IsMemberKind(first.kind);
  (* the records the family's members are declared in, by name *)
  Ropes.ClearList(recModules); Ropes.ClearList(recNames);
  fm := family;
  WHILE fm # NIL DO
    d := fm.decl;
    IF IsMemberKind(d.kind) & ~Empty(d.record) & (Ropes.IndexChar(d.record, ".", 0) < 0) THEN
      PlsScanner.ParseHeaderOf(PlsIndex.Tokens(fm.index), h);
      Ropes.AppendPiece(recModules, h.name); Ropes.AppendPiece(recNames, d.record)
    END;
    fm := fm.next
  END;
  (* A module whose text has neither name can neither name the target
     nor declare a member that would clash: it needs no index, and its
     errors, if any, do not matter here. (A comment is not a token,
     and a string's text has its quotes.) *)
  FOR i := 0 TO users.n - 1 DO
    path := users.items[i];
    text := PlsPoc.TextOf(project, path);
    has := TRUE;
    IF text # NIL THEN
      tl := PlsScanner.Tokenize(text); has := FALSE;
      FOR k := 0 TO tl.n - 1 DO
        IF Ropes.Equal(tl.t[k].text, first.name) OR members & Ropes.Equal(tl.t[k].text, new) THEN
          has := TRUE
        END
      END
    END;
    IF has THEN
      base := PlsPaths.Basename(path);
      idx := ProjectIndex(path);
      IF idx = NIL THEN Fail(Cat3("poc has no index of ", base, " (does it parse?)")); RETURN FALSE END;
      IF idx.errors THEN
        Fail(Ropes.Cat(Cat3("poc finds errors in ", base, ", which may name "),
                       Ropes.AppendString(first.name, ": fix them first")));
        RETURN FALSE
      END;
      spans := NewPlaces();
      fm := family;
      WHILE fm # NIL DO AddOccurrences(spans, idx, fm.target); fm := fm.next END;
      IF InPieces(declaring, path) THEN
        tl := PlsIndex.Tokens(idx);
        FOR k := 0 TO tl.n - 1 DO
          IF (tl.t[k].kind = PlsScanner.ident) & Ropes.Equal(tl.t[k].text, new) THEN
            Fail(Ropes.Cat(Ropes.AppendString(new, " is already a name in "), base)); RETURN FALSE
          END
        END
      ELSIF (spans.n > 0) & members THEN
        (* other modules name it qualified, M.x, but a member as r.x *)
        clash := FALSE;
        FOR k := 0 TO idx.nd - 1 DO
          IF IsMemberKind(idx.decls[k].kind) & Ropes.Equal(idx.decls[k].name, new) THEN clash := TRUE END
        END;
        IF clash THEN
          Fail(Ropes.Cat(Ropes.AppendString(new, " is already a field or type-bound procedure in "), base));
          RETURN FALSE
        END
      ELSIF members THEN
        (* a module that extends the record without naming the target *)
        where := Extending(idx, path, new, recModules, recNames);
        IF where # NIL THEN
          Ropes.StartBuilder(b);
          Ropes.PutRope(b, new); Ropes.PutString(b, " is already a field or type-bound procedure of ");
          Ropes.PutRope(b, where); Ropes.PutString(b, " in "); Ropes.PutRope(b, base);
          Ropes.PutString(b, ", which extends "); Ropes.PutRope(b, first.name);
          Ropes.PutString(b, "'s record");
          Fail(Ropes.Built(b));
          RETURN FALSE
        END
      END;
      IF spans.n > 0 THEN RopeTables.Put(places, path, spans) END
    END
  END;
  RETURN TRUE
END ProjectRename;

PROCEDURE WorkspaceEdit(places: RopeTables.Table; VAR paths: Ropes.PieceList; new, label: Rope): Json.Object;
(* _workspace_edit: the edit putting new at places, as the client takes
   one: each module's edits under its version when it is open, and to
   be confirmed when the client can ask *)
VAR editCaps, changes, edit, td, c, annotations, a: Json.Object; documentChanges, edits: Json.Array;
    withDocumentChanges, annotate: BOOLEAN; i: LONGINT; path, uri: Rope; doc: Document;
    p: RopeTables.Entry;
BEGIN
  editCaps := ObjectField(ObjectField(clientCaps, "workspace"), "workspaceEdit");
  withDocumentChanges := Truthy(Field(editCaps, "documentChanges"));
  annotate := withDocumentChanges & editCaps.Has("changeAnnotationSupport");
  changes := Json.NewObject(); documentChanges := Json.NewArray();
  FOR i := 0 TO paths.n - 1 DO
    path := paths.items[i];
    p := RopeTables.Find(places, path);
    edits := PlaceEdits(LinesOf(path), p(Places), new, annotate);
    uri := UriOf(path);
    doc := DocumentOf(uri);
    changes.Set(uri, edits);
    td := Json.NewObject(); td.PutRope("uri", uri);
    IF doc # NIL THEN td.PutInt("version", doc.version) ELSE td.PutNull("version") END;
    c := Json.NewObject(); c.Put("textDocument", td); c.Put("edits", edits);
    documentChanges.Append(c)
  END;
  edit := Json.NewObject();
  IF ~withDocumentChanges THEN edit.Put("changes", changes); RETURN edit END;
  edit.Put("documentChanges", documentChanges);
  IF annotate THEN
    a := Json.NewObject();
    a.PutRope("label", label); a.PutBool("needsConfirmation", TRUE);
    a.PutStr("description", "every module of the project that names it; code outside the project is not seen");
    annotations := Json.NewObject(); annotations.Put(RenameAcross, a);
    edit.Put("changeAnnotations", annotations)
  END;
  RETURN edit
END WorkspaceEdit;

PROCEDURE RenameAcrossProject(args: Json.Object): Json.Value;
(* _rename_across_project: renames a name in every module of the project
   that names it: with "preview" true, answers what would change, {name,
   newName, modules: [{uri, path, count}], places, edit}, and changes
   nothing; otherwise sends the edit by workspace/applyEdit and answers
   the same, without the edit. "expect", the number of places a preview
   gave, refuses the edit if there are now more or fewer. *)
VAR doc: Document; new, old, path, label: Rope; places: RopeTables.Table; paths: Ropes.PieceList;
    e: RopeTables.Entry; modules: Json.Array; m, summary, edit, p: Json.Object; i, total: LONGINT;
    b: Ropes.Builder; v: Json.Value; expect: LONGREAL;
BEGIN
  doc := DocumentOf(StringField(ObjectField(args, "textDocument"), "uri"));
  new := StringField(args, "newName");
  IF new = NIL THEN new := S("") END;
  places := RopeTables.New(NIL); old := NIL;
  IF ~ProjectRename(doc, args, new, old, places) THEN RETURN NIL END;
  Ropes.ClearList(paths);
  e := RopeTables.First(places);
  WHILE e # NIL DO Ropes.AppendPiece(paths, e.key); e := RopeTables.Next(e) END;
  Ropes.SortList(paths, Less);
  modules := Json.NewArray(); total := 0;
  FOR i := 0 TO paths.n - 1 DO
    path := paths.items[i];
    e := RopeTables.Find(places, path);
    m := Json.NewObject();
    m.PutRope("uri", UriOf(path)); m.PutRope("path", path); m.PutInt("count", e(Places).n);
    INC(total, e(Places).n);
    modules.Append(m)
  END;
  summary := Json.NewObject();
  summary.PutRope("name", old); summary.PutRope("newName", new);
  summary.Put("modules", modules); summary.PutInt("places", total);
  Ropes.StartBuilder(b);
  Ropes.PutString(b, "Rename "); Ropes.PutRope(b, old); Ropes.PutString(b, " to "); Ropes.PutRope(b, new);
  Ropes.PutString(b, ": "); Ropes.PutRope(b, Ropes.FromInt(total)); Ropes.PutString(b, " place");
  IF total # 1 THEN Ropes.PutChar(b, "s") END;
  Ropes.PutString(b, " in "); Ropes.PutRope(b, Ropes.FromInt(paths.n)); Ropes.PutString(b, " module");
  IF paths.n # 1 THEN Ropes.PutChar(b, "s") END;
  label := Ropes.Built(b);
  edit := NIL;
  IF paths.n > 0 THEN edit := WorkspaceEdit(places, paths, new, label) END;
  IF Truthy(args.Get("preview")) THEN summary.Put("edit", edit); RETURN summary END;
  v := args.Get("expect");
  IF (v # NIL) & ~(v IS Json.Null) THEN
    expect := NumberOf(v, -1);
    IF expect # total THEN
      Ropes.StartBuilder(b);
      Ropes.PutString(b, "the project changed: "); Ropes.PutRope(b, old);
      Ropes.PutString(b, " is now named in "); Ropes.PutRope(b, Ropes.FromInt(total));
      Ropes.PutString(b, " places, not "); Ropes.PutRope(b, Ropes.FromInt(ENTIER(expect)));
      Ropes.PutString(b, "; try again");
      Fail(Ropes.Built(b));
      RETURN NIL
    END
  END;
  IF edit # NIL THEN
    IF ~Truthy(Field(ObjectField(clientCaps, "workspace"), "applyEdit")) THEN
      Fail(S("the editor does not take edits from pocls (applyEdit)")); RETURN NIL
    END;
    p := Json.NewObject(); p.PutRope("label", label); p.Put("edit", edit);
    Request("workspace/applyEdit", p)
  END;
  RETURN summary
END RenameAcrossProject;

PROCEDURE OnExecuteCommand(params: Json.Value): Json.Value;
VAR p: Json.Object; command: Rope; v, arg: Json.Value; ok: BOOLEAN;
BEGIN
  p := AsObject(params);
  command := StringField(p, "command");
  IF command = NIL THEN command := S("None") END;
  IF Ropes.EqualString(command, RenameAcross) THEN
    v := Field(p, "arguments"); ok := FALSE; arg := NIL;
    IF (v # NIL) & (v IS Json.Array) & (v(Json.Array).length = 1) THEN
      arg := v(Json.Array).Item(0);
      ok := (arg # NIL) & (arg IS Json.Object)
    END;
    IF ~ok THEN
      Fail(Ropes.AppendString(command, " takes one argument: the document, the position and the new name"));
      RETURN NIL
    END;
    RETURN RenameAcrossProject(arg(Json.Object))
  END;
  Fail(Cat3("no command ", command, ""));
  RETURN NIL
END OnExecuteCommand;

(* -- workspace symbols *)

PROCEDURE ReceiverType(heading: Rope): Rope;
(* _receiver_type: the receiver's type in a type-bound procedure's
   heading as the outline gives it, PROCEDURE (VAR r: T) P..., or
   PROCEDURE (p: P) ...; NIL if none *)
VAR i, n: LONGINT; found: Rope;

  PROCEDURE Blanks(VAR j: LONGINT);
  BEGIN WHILE (j < n) & IsBlank(Ropes.Fetch(heading, j)) DO INC(j) END
  END Blanks;

  PROCEDURE Word(VAR j: LONGINT): BOOLEAN;
  VAR k: LONGINT;
  BEGIN
    k := j;
    WHILE (j < n) & IsIdentChar(Ropes.Fetch(heading, j)) DO INC(j) END;
    RETURN j > k
  END Word;

  PROCEDURE Try(j: LONGINT; skipVar: BOOLEAN): Rope;
  VAR k: LONGINT;
  BEGIN
    Blanks(j);
    IF skipVar THEN
      IF (j + 3 < n) & (Ropes.Fetch(heading, j) = "V") & (Ropes.Fetch(heading, j + 1) = "A")
          & (Ropes.Fetch(heading, j + 2) = "R") & IsBlank(Ropes.Fetch(heading, j + 3)) THEN
        INC(j, 3); Blanks(j)
      ELSE RETURN NIL
      END
    END;
    IF ~Word(j) THEN RETURN NIL END;
    Blanks(j);
    IF (j >= n) OR (Ropes.Fetch(heading, j) # ":") THEN RETURN NIL END;
    INC(j); Blanks(j);
    k := j;
    IF ~Word(j) THEN RETURN NIL END;
    found := Ropes.Substring(heading, k, j - k);
    Blanks(j);
    IF (j >= n) OR (Ropes.Fetch(heading, j) # ")") THEN RETURN NIL END;
    RETURN found
  END Try;

BEGIN
  IF heading = NIL THEN RETURN NIL END;
  n := Ropes.Length(heading);
  FOR i := 0 TO n - 1 DO
    IF Ropes.Fetch(heading, i) = "(" THEN
      found := Try(i + 1, TRUE);
      IF found # NIL THEN RETURN found END;
      found := Try(i + 1, FALSE);
      IF found # NIL THEN RETURN found END
    END
  END;
  RETURN NIL
END ReceiverType;

PROCEDURE Info(o: Outlined; lines: Ropes.Pieces; name: Rope; kind: LONGINT; l1, c1, l2, c2: LONGINT;
               container: Rope);
(* adds to o a SymbolInformation, its columns poclso's *)
VAR more: WsSymbols; i: LONGINT;
BEGIN
  IF o.symbols = NIL THEN NEW(o.symbols, 16)
  ELSIF o.n = LEN(o.symbols^) THEN
    NEW(more, 2 * o.n);
    FOR i := 0 TO o.n - 1 DO more[i] := o.symbols[i] END;
    o.symbols := more
  END;
  o.symbols[o.n].name := name; o.symbols[o.n].kind := kind;
  IF Empty(container) THEN o.symbols[o.n].container := NIL ELSE o.symbols[o.n].container := container END;
  o.symbols[o.n].line1 := l1;
  o.symbols[o.n].char1 := PlsPositions.ToClient(LineOf(lines, l1), c1, encoding);
  o.symbols[o.n].line2 := l2;
  o.symbols[o.n].char2 := PlsPositions.ToClient(LineOf(lines, l2), c2, encoding);
  INC(o.n)
END Info;

PROCEDURE (r: WsReply) WriteTo*(VAR b: Ropes.Builder);
(* the SymbolInformation array, as Info's JSON objects were written:
   name, kind, location (uri, range), containerName *)
VAR k: LONGINT; o: Outlined;

  PROCEDURE Position(line, char: LONGINT);
  BEGIN
    Ropes.PutString(b, '{"line":'); Ropes.PutInt(b, line);
    Ropes.PutString(b, ',"character":'); Ropes.PutInt(b, char); Ropes.PutChar(b, "}")
  END Position;

BEGIN
  Ropes.PutChar(b, "[");
  FOR k := 0 TO r.n - 1 DO
    IF k > 0 THEN Ropes.PutChar(b, ",") END;
    o := r.outlined[k];
    Ropes.PutString(b, '{"name":'); Json.WriteString(o.symbols[r.index[k]].name, b);
    Ropes.PutString(b, ',"kind":'); Ropes.PutInt(b, o.symbols[r.index[k]].kind);
    Ropes.PutString(b, ',"location":{"uri":'); Json.WriteString(o.uri, b);
    Ropes.PutString(b, ',"range":{"start":');
    Position(o.symbols[r.index[k]].line1, o.symbols[r.index[k]].char1);
    Ropes.PutString(b, ',"end":');
    Position(o.symbols[r.index[k]].line2, o.symbols[r.index[k]].char2);
    Ropes.PutString(b, "}}");
    IF o.symbols[r.index[k]].container # NIL THEN
      Ropes.PutString(b, ',"containerName":'); Json.WriteString(o.symbols[r.index[k]].container, b)
    END;
    Ropes.PutChar(b, "}")
  END;
  Ropes.PutChar(b, "]")
END WriteTo;

PROCEDURE AddMatch(r: WsReply; o: Outlined; j: LONGINT);
VAR more: WsMatches; moreIndex: Longs; i: LONGINT;
BEGIN
  IF r.outlined = NIL THEN NEW(r.outlined, 256); NEW(r.index, 256)
  ELSIF r.n = LEN(r.outlined^) THEN
    NEW(more, 2 * r.n); NEW(moreIndex, 2 * r.n);
    FOR i := 0 TO r.n - 1 DO more[i] := r.outlined[i]; moreIndex[i] := r.index[i] END;
    r.outlined := more; r.index := moreIndex
  END;
  r.outlined[r.n] := o; r.index[r.n] := j; INC(r.n)
END AddMatch;

PROCEDURE InnerSymbols(symbol: PlsScanner.Symbol; container: Rope; lines: Ropes.Pieces; o: Outlined);
(* _inner_symbols: each field under symbol in the scanner's outline, and
   each procedure, constant and type declared in a procedure there: what
   InnerDeclarations gives from an index, for a text that has none *)
VAR c: PlsScanner.Symbol; inProcedure: BOOLEAN;
BEGIN
  inProcedure := (symbol.kind = PlsScanner.functionKind) OR (symbol.kind = PlsScanner.methodKind);
  c := symbol.children;
  WHILE c # NIL DO
    IF (c.kind = PlsScanner.fieldKind) OR (c.kind # PlsScanner.variableKind) & inProcedure THEN
      Info(o, lines, c.name, c.kind, c.nameStart.line, c.nameStart.col,
           c.nameEnd.line, c.nameEnd.col, container)
    END;
    InnerSymbols(c, Ropes.Cat(Ropes.AppendChar(container, "."), c.name), lines, o);
    c := c.next
  END
END InnerSymbols;

PROCEDURE OutlineSymbols(path: Rope): Outlined;
(* _outline_symbols: SymbolInformation for the module at path and what it
   declares at its top level, by the scanner; its fields too, and the
   procedures, constants and types declared in procedures, from its
   index when poc has checked this text, else by the scanner. Kept
   while its text, and whether it has an index, are the same; a module
   that is not open is read again only when its file's stamp has
   changed. NIL for a module that cannot be read. *)
VAR e: RopeTables.Entry; kept: Outlined; hasStamp: BOOLEAN; stamp: PlsFiles.Stamp; text, container,
    receiver: Rope; ix: PlsIndex.Index; tl: PlsScanner.TokenList;
    module, s: PlsScanner.Symbol; lines: Ropes.Pieces; inners: PlsSymbols.Inners; k: LONGINT;
    d: PlsIndex.Decl;
BEGIN
  e := RopeTables.Find(outlines, path);
  kept := NIL;
  IF e # NIL THEN kept := e(Outlined) END;
  hasStamp := FALSE;
  IF IsOpen(path) THEN text := PlsPoc.TextOf(project, path)
  ELSE
    hasStamp := PlsFiles.GetStamp(path, stamp);
    IF hasStamp & (kept # NIL) & kept.hasStamp & PlsFiles.SameStamp(kept.stamp, stamp) THEN text := kept.text
    ELSE text := PlsPoc.TextOf(project, path)
    END
  END;
  IF text = NIL THEN RETURN NIL END;
  ix := PlsPoc.IndexOf(project, path, text);
  IF (kept # NIL) & Ropes.Equal(kept.text, text) & (kept.index = ix) THEN
    kept.hasStamp := hasStamp; kept.stamp := stamp;
    RETURN kept
  END;
  (* a new record, not the kept one refilled: a reply being built may
     still hold the kept one *)
  NEW(kept); RopeTables.Put(outlines, path, kept);
  kept.symbols := NIL; kept.n := 0;
  (* Unlike pocls, the index's tokens when there is an index: the same
     text's, made already (E9) *)
  IF ix # NIL THEN tl := PlsIndex.Tokens(ix) ELSE tl := PlsScanner.Tokenize(text) END;
  module := PlsScanner.Outline(tl);
  IF module # NIL THEN
    lines := PlsPositions.SplitLines(text);
    kept.uri := UriOf(path);
    Info(kept, lines, module.name, module.kind, module.nameStart.line, module.nameStart.col,
         module.nameEnd.line, module.nameEnd.col, NIL);
    s := module.children;
    WHILE s # NIL DO
      container := module.name;
      IF s.kind = PlsScanner.methodKind THEN
        receiver := ReceiverType(s.detail);
        IF receiver # NIL THEN container := Ropes.Cat(Ropes.AppendChar(container, "."), receiver) END
      END;
      Info(kept, lines, s.name, s.kind, s.nameStart.line, s.nameStart.col,
           s.nameEnd.line, s.nameEnd.col, container);
      s := s.next
    END;
    IF ix # NIL THEN
      PlsSymbols.InnerDeclarations(ix, module.name, inners);
      FOR k := 0 TO inners.n - 1 DO
        d := inners.i[k].decl;
        Info(kept, lines, d.name, inners.i[k].kind, d.span.line, d.span.start,
             d.span.line, d.span.end, inners.i[k].container)
      END
    ELSE
      PlsScanner.AddFields(module, tl);
      s := module.children;
      WHILE s # NIL DO
        InnerSymbols(s, Ropes.Cat(Ropes.AppendChar(module.name, "."), s.name), lines, kept);
        s := s.next
      END
    END
  END;
  kept.text := text; kept.index := ix;
  kept.hasStamp := hasStamp; kept.stamp := stamp;
  RETURN kept
END OutlineSymbols;

PROCEDURE OnWorkspaceSymbol(params: Json.Value): Json.Value;
(* The declarations of the project's modules at their top level, by the
   scanner, so a query never waits on poc and a module that does not
   parse has them too, with records' fields and what procedures declare
   (OutlineSymbols), those whose name matches the query (its letters in
   order, any case). Unlike pocls, the reply is written straight from
   the kept records, not built as JSON values (E10). *)
VAR reply: WsReply; query: Rope; paths, gone: Ropes.PieceList; i, j: LONGINT;
    o: Outlined; e: RopeTables.Entry; listed: RopeTables.Table; all: BOOLEAN; m: Mark;
BEGIN
  IF project = NIL THEN RETURN Json.NewArray() END;
  NEW(reply); reply.n := 0;
  query := StringField(AsObject(params), "query");
  IF query = NIL THEN query := S("") END;
  query := Ropes.LowercaseAscii(query);
  all := Ropes.Length(query) = 0;   (* every name matches: none lowered (E8) *)
  PlsPoc.Sources(project, paths);
  listed := RopeTables.New(NIL);
  FOR i := 0 TO paths.n - 1 DO
    NEW(m); RopeTables.Put(listed, paths.items[i], m);
    o := OutlineSymbols(paths.items[i]);
    IF o # NIL THEN
      FOR j := 0 TO o.n - 1 DO
        IF all OR Matches(query, Ropes.LowercaseAscii(o.symbols[j].name)) THEN AddMatch(reply, o, j) END
      END
    END
  END;
  Ropes.ClearList(gone);
  e := RopeTables.First(outlines);
  WHILE e # NIL DO
    IF RopeTables.Find(listed, e.key) = NIL THEN Ropes.AppendPiece(gone, e.key) END;
    e := RopeTables.Next(e)
  END;
  FOR i := 0 TO gone.n - 1 DO IF RopeTables.Delete(outlines, gone.items[i]) THEN END END;
  RETURN reply
END OnWorkspaceSymbol;

(* -- indexing while idle, and files changed on disk *)

PROCEDURE Warming(): BOOLEAN;
(* _warming: whether there is indexing to do while idle *)
BEGIN
  RETURN backgroundIndex & initialized & ~shutdownRequested & (project # NIL) & project.hasIndex
    & (warmNeeded OR (warmQueue.n > 0))
END Warming;

PROCEDURE WarmStep;
(* warm_step: one step of indexing while idle: listing the project's
   modules not open whose index is not of their text, or indexing one of
   them, one check; a message is read between steps *)
VAR all, rest: Ropes.PieceList; i: LONGINT; text, path: Rope; started: HUGEINT; found: PlsIndex.Index;
    b: Ropes.Builder;
BEGIN
  IF warmNeeded THEN
    warmNeeded := FALSE;
    PlsPoc.Sources(project, all);
    Ropes.ClearList(warmQueue);
    FOR i := 0 TO all.n - 1 DO
      IF ~IsOpen(all.items[i]) THEN   (* checked as the documents are, even with no index *)
        text := PlsPoc.TextOf(project, all.items[i]);
        IF (text # NIL) & (PlsPoc.IndexOf(project, all.items[i], text) = NIL) THEN
          Ropes.AppendPiece(warmQueue, all.items[i])
        END
      END
    END;
    IF warmQueue.n > 0 THEN
      Ropes.StartBuilder(b);
      Ropes.PutString(b, "indexing "); Ropes.PutRope(b, Ropes.FromInt(warmQueue.n));
      Ropes.PutString(b, " module(s) while idle");
      PlsLog.Log(Ropes.Built(b))
    END;
    RETURN
  END;
  (* A module opened since was taken off: opening one lists them again. *)
  path := warmQueue.items[0];
  Ropes.ClearList(rest);
  FOR i := 1 TO warmQueue.n - 1 DO Ropes.AppendPiece(rest, warmQueue.items[i]) END;
  warmQueue := rest;
  started := Clocks.Monotonic();
  found := PlsPoc.IndexFor(project, path);
  IF PlsStop.Requested() THEN RETURN END;
  Ropes.StartBuilder(b);
  Ropes.PutString(b, "indexed "); Ropes.PutRope(b, path); Ropes.PutString(b, " while idle in ");
  Ropes.PutRope(b, PlsLog.Seconds(Clocks.Monotonic() - started)); Ropes.PutString(b, " s");
  IF found = NIL THEN Ropes.PutString(b, " (no index)") END;
  PlsLog.Log(Ropes.Built(b))
END WarmStep;

PROCEDURE OnDidChangeWatchedFiles(params: Json.Value): Json.Value;
(* A source changed on disk: one that is not open is indexed again while
   idle, and the open modules are checked again, as they may import it. *)
VAR v: Json.Value; changes: Json.Array; i: LONGINT; uri, path: Rope; changed: BOOLEAN;
BEGIN
  IF project = NIL THEN RETURN NIL END;
  v := Field(AsObject(params), "changes");
  changed := FALSE;
  IF (v # NIL) & (v IS Json.Array) THEN
    changes := v(Json.Array);
    FOR i := 0 TO changes.length - 1 DO
      uri := StringField(AsObject(changes.Item(i)), "uri");
      IF (uri # NIL) & PlsUris.ToPath(uri, path) & PlsPoc.IsSource(path) & ~IsOpen(path) THEN
        PlsPoc.ForgetIndex(project, path);   (* never of the new text (or none): memory *)
        changed := TRUE
      END
    END
  END;
  IF changed THEN warmNeeded := TRUE; Schedule(NIL, FALSE, FALSE) END;
  RETURN NIL
END OnDidChangeWatchedFiles;

PROCEDURE On(method: ARRAY OF CHAR; h: Handler);
VAR e: HandlerEntry;
BEGIN NEW(e); e.handler := h; RopeTables.Put(handlers, Ropes.FromString(method), e)
END On;

(* -- the loop *)

PROCEDURE Dispatch(m: Json.Object);
VAR method: Rope; id, params, result: Json.Value; isRequest: BOOLEAN; e: RopeTables.Entry;
    b: Ropes.Builder; answer: Json.Object;
BEGIN
  method := StringField(m, "method");
  isRequest := m.Has("id");
  id := m.Get("id");
  IF method = NIL THEN   (* an answer to a request of ours *)
    answer := AsObject(m.Get("result"));
    IF m.Has("error") OR (answer # NIL) & answer.Has("applied") & ~Truthy(answer.Get("applied")) THEN
      Ropes.StartBuilder(b); Ropes.PutString(b, "request ");
      Ropes.PutRope(b, Json.ToRope(id)); Ropes.PutString(b, ": ");
      IF m.Has("error") THEN Ropes.PutRope(b, Json.ToRope(m.Get("error")))
      ELSE Ropes.PutRope(b, Json.ToRope(answer))
      END;
      PlsLog.Log(Ropes.Built(b))
    END;
    RETURN
  END;
  params := m.Get("params");
  IF isRequest & ~initialized & ~Ropes.EqualString(method, "initialize") THEN
    SendError(id, NotInitialized, Ropes.FromString("not initialized")); RETURN
  END;
  IF isRequest & shutdownRequested THEN
    SendError(id, InvalidRequest, Ropes.FromString("shut down")); RETURN
  END;
  e := RopeTables.Find(handlers, method);
  IF (e = NIL) OR (~initialized & ~Ropes.EqualString(method, "initialize")) THEN
    IF isRequest THEN
      SendError(id, MethodNotFound, Ropes.Cat(Ropes.FromString("no "), method))
    END;
    RETURN
  END;
  bad := FALSE; badMessage := NIL; failed := FALSE; failMessage := NIL;
  result := e(HandlerEntry).handler(params);
  IF early & project.wanted THEN RETURN END;   (* answered later (D4.9) *)
  IF bad THEN
    IF isRequest THEN SendError(id, InvalidParams, badMessage)
    ELSE PlsLog.Log(Ropes.Cat(Ropes.AppendString(method, ": "), badMessage))
    END
  ELSIF failed THEN
    IF isRequest THEN SendError(id, RequestFailed, failMessage) END
  ELSIF isRequest THEN
    answer := Json.NewObject(); answer.Put("id", id);
    IF result = NIL THEN result := Json.NewNull() END;
    answer.Put("result", result);
    Send(answer)
  END
END Dispatch;

(* -- answering while poc runs (D4.9) *)

PROCEDURE Answerable(v: Json.Value): BOOLEAN;
(* whether v is a request that may be answered while poc runs: one that
   reads what is kept, and runs poc only when nothing is kept to answer
   it from, and then waits *)
VAR m: Json.Object; method: Rope;
BEGIN
  IF ~(v IS Json.Object) OR ~initialized OR shutdownRequested OR (project = NIL) THEN RETURN FALSE END;
  m := v(Json.Object);
  method := StringField(m, "method");
  RETURN m.Has("id") & (method # NIL)
    & (Ropes.EqualString(method, "textDocument/documentSymbol")
       OR Ropes.EqualString(method, "textDocument/hover")
       OR Ropes.EqualString(method, "textDocument/definition")
       OR Ropes.EqualString(method, "textDocument/completion"))
END Answerable;

PROCEDURE AnswerEarly;
(* answers the requests at the head of the queue that can be answered
   without poc, until one that cannot be, or a message of another kind:
   an edit before a request changes what it is asked of, so it waits *)
VAR v: Json.Value; wasBad, wasFailed: BOOLEAN; wasBadMessage, wasFailMessage: Rope;
BEGIN
  WHILE (PlsRpc.queued > 0) & (PlsRpc.queue[0] # deferred) & Answerable(PlsRpc.queue[0]) DO
    (* the message being handled, if any, keeps its own *)
    wasBad := bad; wasBadMessage := badMessage; wasFailed := failed; wasFailMessage := failMessage;
    early := TRUE; project.readOnly := TRUE; project.wanted := FALSE;
    Dispatch(PlsRpc.queue[0](Json.Object));
    early := FALSE; project.readOnly := FALSE;
    bad := wasBad; badMessage := wasBadMessage; failed := wasFailed; failMessage := wasFailMessage;
    IF project.wanted THEN
      project.wanted := FALSE; deferred := PlsRpc.queue[0]; RETURN
    END;
    IF PlsRpc.Read(0, v) = PlsRpc.message THEN END   (* answered: taken off the queue *)
  END
END AnswerEarly;

PROCEDURE Probe(): BOOLEAN;
(* the project's cancel, asked while poc runs whenever a message comes
   in: answers what can be answered, and says whether a message waiting
   makes the check running useless (E6) *)
VAR i: LONGINT;
BEGIN
  IF early THEN RETURN FALSE END;
  PlsRpc.Poll;
  AnswerEarly;
  IF checking # NIL THEN
    FOR i := 0 TO PlsRpc.queued - 1 DO
      IF MakesUseless(PlsRpc.queue[i]) THEN RETURN TRUE END
    END
  END;
  RETURN FALSE
END Probe;

PROCEDURE Run*(): INTEGER;
(* serves until the input ends, exit or a stop request; the exit status *)
VAR wait: HUGEINT; outcome: INTEGER; v: Json.Value; m: Json.Object; method: Rope;
BEGIN
  LOOP
    IF PlsStop.Requested() THEN RETURN 0 END;
    IF hasDeadline THEN
      wait := (deadline - Clocks.Monotonic()) DIV 1000000;
      IF wait < 0 THEN wait := 0 END;
      IF wait > Slice THEN wait := Slice END
    ELSIF Warming() THEN wait := 0   (* a message first, if one is waiting *)
    ELSE wait := Slice
    END;
    outcome := PlsRpc.Read(SHORT(wait), v);
    IF outcome = PlsRpc.eof THEN
      IF shutdownRequested THEN RETURN 0 END;
      RETURN 1
    END;
    IF (outcome = PlsRpc.message) & (v IS Json.Object) THEN
      m := v(Json.Object);
      method := StringField(m, "method");
      IF (method # NIL) & Ropes.EqualString(method, "exit") THEN
        IF shutdownRequested THEN RETURN 0 END;
        RETURN 1
      END;
      Dispatch(m)
    END;
    (* Check only once no message is waiting, so a burst (an editor
       opening many files) gets one round of checks; but not later than
       MaxDelay after the deadline, should the client never pause. *)
    IF hasDeadline & ((outcome # PlsRpc.message) OR (Clocks.Monotonic() >= deadline + MaxDelay))
        & (Clocks.Monotonic() >= deadline) THEN
      RunChecks
    ELSIF ~hasDeadline & (outcome # PlsRpc.message) & Warming() THEN
      WarmStep
    END
  END
END Run;

PROCEDURE Close*;
(* removes the scratch directory *)
BEGIN IF project # NIL THEN PlsPoc.Close(project) END
END Close;

BEGIN
  handlers := RopeTables.New(NIL);
  On("initialize", OnInitialize);
  On("initialized", OnInitialized);
  On("shutdown", OnShutdown);
  On("workspace/didChangeConfiguration", OnDidChangeConfiguration);
  On("workspace/didChangeWorkspaceFolders", OnDidChangeWorkspaceFolders);
  On("textDocument/didOpen", OnDidOpen);
  On("textDocument/didChange", OnDidChange);
  On("textDocument/didSave", OnDidSave);
  On("textDocument/didClose", OnDidClose);
  On("textDocument/documentSymbol", OnDocumentSymbol);
  On("textDocument/hover", OnHover);
  On("textDocument/definition", OnDefinition);
  On("textDocument/completion", OnCompletion);
  On("textDocument/signatureHelp", OnSignatureHelp);
  On("textDocument/references", OnReferences);
  On("textDocument/documentHighlight", OnDocumentHighlight);
  On("textDocument/prepareRename", OnPrepareRename);
  On("textDocument/rename", OnRename);
  On("workspace/executeCommand", OnExecuteCommand);
  On("workspace/symbol", OnWorkspaceSymbol);
  On("workspace/didChangeWatchedFiles", OnDidChangeWatchedFiles);
  InitHeadings;
  documents := NIL; encoding := PlsPositions.utf16; root := NIL; Ropes.ClearList(folders);
  initOptions := NIL; clientSettings := NIL; debounceMs := 300; cacheRoot := NIL;
  project := NIL; initialized := FALSE; shutdownRequested := FALSE;
  Ropes.ClearList(pending); hasDeadline := FALSE;
  published := RopeTables.New(NIL); warned := RopeTables.New(NIL);
  bad := FALSE;
  failed := FALSE; failMessage := NIL; clientCaps := NIL; requestsSent := 0;
  outlines := RopeTables.New(NIL);
  backgroundIndex := TRUE; warmNeeded := FALSE; Ropes.ClearList(warmQueue); watching := NIL;
  early := FALSE; deferred := NIL
END PlsServer.
