MODULE PlsServer; (* The LSP server: the loop, the lifecycle, the documents, the diagnostics *)

(* Ported from pocls/server.py at fdb3ce5: Server's loop, dispatch,
   settings, lifecycle, the document notifications, the checks and
   their diagnostics (D4.4).
   From server.py at 8b9110c (D4.6): hover, definition, documentSymbol,
   completion and signatureHelp, by the scanner and poc -show-module.
   Not yet: the file watchers, indexing while idle, poc's name index for
   those requests and the others about names (references, rename, ...),
   which come in D4.7 and after. Columns inside are bytes, as in
   PlsScanner. *)

IMPORT Ropes, RopeTables, Json, Clocks, StopRequests,
  PlsLog, PlsRpc, PlsPoc, PlsPaths, PlsUris, PlsFiles, PlsPositions, PlsScanner, PlsMembers;

CONST
  Version* = "0.1.0";

  MethodNotFound = -32601;
  InvalidParams = -32602;
  NotInitialized = -32002;
  InvalidRequest = -32600;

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

VAR
  handlers: RopeTables.Table;
  documents: Document;              (* in the order opened *)
  encoding: INTEGER;
  root: Rope;                       (* NIL if none *)
  initOptions, clientSettings: Json.Object;
  settings: PlsPoc.Settings;
  debounceMs: LONGINT;
  cacheRoot: Rope;
  project-: PlsPoc.Project;
  initialized, shutdownRequested: BOOLEAN;
  pending: Ropes.PieceList;         (* URIs to check, in order *)
  hasDeadline: BOOLEAN;
  deadline: HUGEINT;                (* Clocks.Monotonic's ns *)
  published, warned: RopeTables.Table;
  (* bad params of the message being handled *)
  bad: BOOLEAN;
  badMessage: Rope;
  predeclaredHeadings, systemHeadings: RopeTables.Table;   (* name -> Headings *)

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

PROCEDURE SameSettings(VAR a, b: PlsPoc.Settings): BOOLEAN;
BEGIN
  RETURN Ropes.Equal(a.poc, b.poc) & SameList(a.importPath, b.importPath)
    & SameList(a.arguments, b.arguments) & (a.timeoutMs = b.timeoutMs) & (a.strict = b.strict)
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
  IF (project = NIL) OR ~Ropes.Equal(newCache, cacheRoot) THEN
    IF project # NIL THEN PlsPoc.Close(project) END;
    cacheRoot := newCache;
    project := PlsPoc.NewProject(root, cacheRoot, settings)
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

PROCEDURE CheckDocument(doc: Document);
VAR started: HUGEINT; r: PlsPoc.Result; b: Ropes.Builder; i: LONGINT;
    mine, theirs: Json.Array; f: PlsPoc.FileDiagnostics; d: PlsPoc.Diagnostic;
BEGIN
  IF Ropes.HasPrefix(doc.text, PlsPoc.Mark) THEN RETURN END;   (* an interface pocls wrote *)
  started := Clocks.Monotonic();
  PlsPoc.Check(project, doc.path, r);
  IF StopRequests.Latest() # StopRequests.none THEN RETURN END;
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
  IF r.failure # NIL THEN Show(r.failure); RETURN END;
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
  IF ~r.unchanged THEN Publish(doc.uri, mine) END   (* else what was published stands *)
END CheckDocument;

PROCEDURE RunChecks;
VAR todo: Ropes.PieceList; i: LONGINT; doc: Document;
BEGIN
  hasDeadline := FALSE;
  todo := pending; Ropes.ClearList(pending);
  FOR i := 0 TO todo.n - 1 DO
    doc := DocumentOf(todo.items[i]);
    IF (doc # NIL) & (StopRequests.Latest() = StopRequests.none) THEN CheckDocument(doc) END
  END
END RunChecks;

(* -- the handlers *)

PROCEDURE OnInitialize(params: Json.Value): Json.Value;
VAR p, caps, general, options, result, sync, save, info: Json.Object; v: Json.Value;
    offered, folders, trigger: Json.Array; i: LONGINT; s, rootUri, path: Rope;
BEGIN
  p := AsObject(params);
  caps := ObjectField(p, "capabilities");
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
  rootUri := StringField(p, "rootUri");
  IF (rootUri = NIL) OR (Ropes.Length(rootUri) = 0) THEN
    rootUri := NIL;
    v := Field(p, "workspaceFolders");
    IF (v # NIL) & (v IS Json.Array) & (v(Json.Array).length > 0) THEN
      folders := v(Json.Array);
      rootUri := StringField(AsObject(folders.Item(0)), "uri")
    END
  END;
  IF (rootUri # NIL) & (Ropes.Length(rootUri) > 0) THEN
    IF PlsUris.ToPath(rootUri, path) THEN root := path END
  ELSE
    s := StringField(p, "rootPath");
    IF (s # NIL) & (Ropes.Length(s) > 0) THEN root := PlsPaths.Abspath(s) END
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
  result.Put("capabilities", caps);
  info := Json.NewObject(); info.PutStr("name", "poclso"); info.PutStr("version", Version);
  result.Put("serverInfo", info);
  RETURN result
END OnInitialize;

PROCEDURE OnInitialized(params: Json.Value): Json.Value;
BEGIN RETURN NIL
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
    IF ApplySettings() THEN Schedule(NIL, FALSE, FALSE) END
  END;
  RETURN NIL
END OnDidChangeConfiguration;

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
  Ropes.ClearList(rest);
  FOR i := 0 TO pending.n - 1 DO
    IF ~Ropes.Equal(pending.items[i], uri) THEN Ropes.AppendPiece(rest, pending.items[i]) END
  END;
  pending := rest;
  Publish(uri, Json.NewArray());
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
(* By the scanner; not yet (D4.7) by poc's name index *)
VAR doc: Document; lines: Ropes.Pieces; line, k: LONGINT; w: PlsScanner.Word;
    h: PlsScanner.Header; rng: Json.Object; alias, module, shown, decl: Rope;
    sym: PlsScanner.Symbol;
BEGIN
  IF ~WordOf(params, doc, lines, line, w) THEN RETURN NIL END;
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
   member of a record): in its source by the scanner, or in its
   interface. Not yet (D4.7): by its index. *)
VAR source, text, record, member: Rope; tl: PlsScanner.TokenList; k: LONGINT;
    sym: PlsScanner.Symbol;
BEGIN
  IF Ropes.EqualString(module, "SYSTEM") THEN RETURN NIL END;
  source := PlsPoc.SourceOf(project, module, doc.path);
  IF source = NIL THEN RETURN InterfaceLocation(module, doc, name) END;
  SplitMember(name, record, member);
  IF record # NIL THEN
    text := PlsPoc.TextOf(project, source);
    tl := PlsScanner.Tokenize(text);
    k := PlsScanner.FindMember(tl, record, member);
    IF k < 0 THEN RETURN NIL END;
    RETURN TokenLocation(source, LinesOf(source), tl.t[k])
  END;
  sym := TopLevel(source, name);
  IF sym = NIL THEN RETURN NIL END;
  RETURN SymbolLocation(source, sym)
END ExternalLocation;

PROCEDURE OnDefinition(params: Json.Value): Json.Value;
(* By the scanner; not yet (D4.7) by poc's name index *)
VAR doc: Document; lines: Ropes.Pieces; line, k: LONGINT; w: PlsScanner.Word;
    h: PlsScanner.Header; name: Rope; sym: PlsScanner.Symbol;
BEGIN
  IF ~WordOf(params, doc, lines, line, w) THEN RETURN NIL END;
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
   variable or field declared with it, by the scanner. Not yet (D4.7):
   the fields and the ends by poc's index. *)
VAR uri: Rope; doc: Document; tl: PlsScanner.TokenList; module: PlsScanner.Symbol;
    result: Json.Array;
BEGIN
  uri := NeedString(TextDocument(params), "uri");
  IF bad THEN RETURN NIL END;
  doc := DocumentOf(uri);
  IF doc = NIL THEN RETURN NIL END;
  tl := PlsScanner.Tokenize(doc.text);
  module := PlsScanner.Outline(tl);
  result := Json.NewArray();
  IF module # NIL THEN
    PlsScanner.AddFields(module, tl);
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
    IF m.Has("error") THEN
      Ropes.StartBuilder(b); Ropes.PutString(b, "request ");
      Ropes.PutRope(b, Json.ToRope(id)); Ropes.PutString(b, ": ");
      Ropes.PutRope(b, Json.ToRope(m.Get("error")));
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
  bad := FALSE; badMessage := NIL;
  result := e(HandlerEntry).handler(params);
  IF bad THEN
    IF isRequest THEN SendError(id, InvalidParams, badMessage)
    ELSE PlsLog.Log(Ropes.Cat(Ropes.AppendString(method, ": "), badMessage))
    END
  ELSIF isRequest THEN
    answer := Json.NewObject(); answer.Put("id", id);
    IF result = NIL THEN result := Json.NewNull() END;
    answer.Put("result", result);
    Send(answer)
  END
END Dispatch;

PROCEDURE Run*(): INTEGER;
(* serves until the input ends, exit or a stop request; the exit status *)
VAR wait: HUGEINT; outcome: INTEGER; v: Json.Value; m: Json.Object; method: Rope;
BEGIN
  LOOP
    IF StopRequests.Latest() # StopRequests.none THEN RETURN 0 END;
    IF hasDeadline THEN
      wait := (deadline - Clocks.Monotonic()) DIV 1000000;
      IF wait < 0 THEN wait := 0 END;
      IF wait > Slice THEN wait := Slice END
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
  On("textDocument/didOpen", OnDidOpen);
  On("textDocument/didChange", OnDidChange);
  On("textDocument/didSave", OnDidSave);
  On("textDocument/didClose", OnDidClose);
  On("textDocument/documentSymbol", OnDocumentSymbol);
  On("textDocument/hover", OnHover);
  On("textDocument/definition", OnDefinition);
  On("textDocument/completion", OnCompletion);
  On("textDocument/signatureHelp", OnSignatureHelp);
  InitHeadings;
  documents := NIL; encoding := PlsPositions.utf16; root := NIL;
  initOptions := NIL; clientSettings := NIL; debounceMs := 300; cacheRoot := NIL;
  project := NIL; initialized := FALSE; shutdownRequested := FALSE;
  Ropes.ClearList(pending); hasDeadline := FALSE;
  published := RopeTables.New(NIL); warned := RopeTables.New(NIL);
  bad := FALSE
END PlsServer.
