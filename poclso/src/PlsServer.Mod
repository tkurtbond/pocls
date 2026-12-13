MODULE PlsServer; (* The LSP server: the loop, the lifecycle, the documents, the diagnostics *)

(* Ported from pocls/server.py at fdb3ce5: Server's loop, dispatch,
   settings, lifecycle, the document notifications, the checks and
   their diagnostics (D4.4). Not yet: the file watchers, indexing while
   idle, and every request about names (hover, definition, symbols,
   completion, references, rename, ...), which come in D4.5 and after.
   A documentSymbol request is answered with null, not advertised,
   until then. Columns inside are bytes, as in PlsScanner. *)

IMPORT Ropes, RopeTables, Json, Clocks, StopRequests,
  PlsLog, PlsRpc, PlsPoc, PlsPaths, PlsUris, PlsFiles, PlsPositions, PlsScanner;

CONST
  Version* = "0.1.0";

  MethodNotFound = -32601;
  InvalidParams = -32602;
  NotInitialized = -32002;
  InvalidRequest = -32600;

  MaxDelay = 2000000000;    (* ns: checks wait for a pause in messages no longer than this *)
  Slice = 200;              (* ms: the longest wait, so a stop request is seen *)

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
    offered, folders: Json.Array; i: LONGINT; s, rootUri, path: Rope;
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

PROCEDURE OnDocumentSymbol(params: Json.Value): Json.Value;
(* not yet (D4.6): null, for clients that ask anyway *)
BEGIN RETURN NIL
END OnDocumentSymbol;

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
  documents := NIL; encoding := PlsPositions.utf16; root := NIL;
  initOptions := NIL; clientSettings := NIL; debounceMs := 300; cacheRoot := NIL;
  project := NIL; initialized := FALSE; shutdownRequested := FALSE;
  Ropes.ClearList(pending); hasDeadline := FALSE;
  published := RopeTables.New(NIL); warned := RopeTables.New(NIL);
  bad := FALSE
END PlsServer.
