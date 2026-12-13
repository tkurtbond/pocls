MODULE OutlineTest; (* PlsScanner's outline and contexts: tests/test_oberon.py *)

(* Ported from tests/test_oberon.py at 8b9110c, with its expected
   values. Texts are written with "~" for a newline and "`" for a tab,
   since Oberon's strings have no escapes; trees are compared as
   strings: "name*:detail(children)" for fields, "name line
   endline.endcol(children)" for where symbols end. test_word_at and
   test_tokens are ScannerTest's. *)

IMPORT Out, Ropes, RopeTables, PlsScanner, Check;

TYPE Rope = Ropes.Rope; TokenList = PlsScanner.TokenList;

VAR source: Rope; tokens: TokenList; module: PlsScanner.Symbol;

PROCEDURE S(s: ARRAY OF CHAR): Rope;
(* s with "~" a newline and "`" a tab *)
VAR b: Ropes.Builder; i: LONGINT;
BEGIN
  Ropes.StartBuilder(b); i := 0;
  WHILE (i < LEN(s)) & (s[i] # 0X) DO
    IF s[i] = "~" THEN Ropes.PutChar(b, 0AX)
    ELSIF s[i] = "`" THEN Ropes.PutChar(b, 09X)
    ELSE Ropes.PutChar(b, s[i])
    END;
    INC(i)
  END;
  RETURN Ropes.Built(b)
END S;

PROCEDURE Show(r: Rope);
VAR buf: ARRAY 4096 OF CHAR;
BEGIN
  IF r = NIL THEN Out.String("NIL")
  ELSE Ropes.ToString(r, buf); Out.Char('"'); Out.String(buf); Out.Char('"')
  END
END Show;

PROCEDURE EqR(got, want: Rope; label: ARRAY OF CHAR);
BEGIN
  Check.Check(Ropes.Equal(got, want), label);
  IF ~Ropes.Equal(got, want) THEN
    Out.String("  got:  "); Show(got); Out.Ln;
    Out.String("  want: "); Show(want); Out.Ln
  END
END EqR;

PROCEDURE Eq(got: Rope; want, label: ARRAY OF CHAR);
BEGIN EqR(got, S(want), label)
END Eq;

PROCEDURE EqI(got, want: LONGINT; label: ARRAY OF CHAR);
BEGIN
  Check.Check(got = want, label);
  IF got # want THEN
    Out.String("  got:  "); Out.Int(got, 0); Out.String(", want: "); Out.Int(want, 0); Out.Ln
  END
END EqI;

PROCEDURE Int(n: LONGINT): Rope;
BEGIN RETURN Ropes.FromInt(n)
END Int;

PROCEDURE Lines(text: Rope): Ropes.Pieces;
VAR nl: ARRAY 2 OF CHAR;
BEGIN nl[0] := 0AX; nl[1] := 0X; RETURN Ropes.SplitArray(text, nl)
END Lines;

PROCEDURE LineIndex(text: Rope; line: ARRAY OF CHAR): LONGINT;
(* lines.index(line) *)
VAR p: Ropes.Pieces; i: LONGINT;
BEGIN
  p := Lines(text);
  FOR i := 0 TO LEN(p^) - 1 DO
    IF Ropes.EqualString(p[i], line) THEN RETURN i END
  END;
  RETURN -1
END LineIndex;

PROCEDURE Col(text: Rope; line: LONGINT; s: ARRAY OF CHAR): LONGINT;
(* text.splitlines()[line].index(s) *)
VAR p: Ropes.Pieces;
BEGIN p := Lines(text); RETURN Ropes.Find(p[line], s, 0)
END Col;

PROCEDURE Nth(tl: TokenList; s: ARRAY OF CHAR; nth: LONGINT): LONGINT;
(* the index of the nth token whose text is s *)
VAR k: LONGINT;
BEGIN
  FOR k := 0 TO tl.n - 1 DO
    IF Ropes.EqualString(tl.t[k].text, s) THEN
      IF nth = 0 THEN RETURN k END;
      DEC(nth)
    END
  END;
  RETURN -1
END Nth;

PROCEDURE Last(tl: TokenList; s: ARRAY OF CHAR): LONGINT;
(* {t.text: k}[s]: the last token whose text is s *)
VAR k, r: LONGINT;
BEGIN
  r := -1;
  FOR k := 0 TO tl.n - 1 DO
    IF Ropes.EqualString(tl.t[k].text, s) THEN r := k END
  END;
  RETURN r
END Last;

PROCEDURE ShowHeader(VAR h: PlsScanner.Header): Rope;
VAR r: Rope; i: LONGINT;
BEGIN
  IF h.name = NIL THEN r := Ropes.FromString("-") ELSE r := h.name END;
  r := Ropes.AppendString(r, "|");
  FOR i := 0 TO h.count - 1 DO
    IF i > 0 THEN r := Ropes.AppendString(r, ",") END;
    r := Ropes.Cat(r, h.imports[i].alias);
    r := Ropes.AppendString(r, "=");
    r := Ropes.Cat(r, h.imports[i].module);
    r := Ropes.AppendString(r, "@");
    r := Ropes.Cat(r, Int(h.imports[i].aliasToken.column))
  END;
  IF h.name # NIL THEN
    r := Ropes.AppendString(r, "@"); r := Ropes.Cat(r, Int(h.nameToken.column))
  END;
  RETURN r
END ShowHeader;

PROCEDURE FieldTree(s: PlsScanner.Symbol): Rope;
VAR r: Rope; c: PlsScanner.Symbol;
BEGIN
  r := Ropes.Cat(Ropes.Cat(s.name, s.mark), Ropes.FromString(":"));
  r := Ropes.AppendChar(Ropes.Cat(r, s.detail), "(");
  c := s.children;
  WHILE c # NIL DO
    r := Ropes.Cat(r, FieldTree(c));
    IF c.next # NIL THEN r := Ropes.AppendChar(r, ",") END;
    c := c.next
  END;
  RETURN Ropes.AppendChar(r, ")")
END FieldTree;

PROCEDURE Fields(text: Rope): Rope;
(* fields(text) *)
VAR tl: TokenList; m, c: PlsScanner.Symbol; r: Rope;
BEGIN
  tl := PlsScanner.Tokenize(text); m := PlsScanner.Outline(tl);
  IF m = NIL THEN RETURN NIL END;
  PlsScanner.AddFields(m, tl);
  r := NIL; c := m.children;
  WHILE c # NIL DO
    r := Ropes.Cat(r, FieldTree(c));
    IF c.next # NIL THEN r := Ropes.AppendChar(r, ",") END;
    c := c.next
  END;
  RETURN r
END Fields;

PROCEDURE EndTree(s: PlsScanner.Symbol): Rope;
VAR r: Rope; c: PlsScanner.Symbol;
BEGIN
  r := Ropes.Cat(Ropes.AppendChar(s.name, " "), Int(s.start.line));
  r := Ropes.Cat(Ropes.AppendChar(r, " "), Int(s.end.line));
  r := Ropes.Cat(Ropes.AppendChar(r, "."), Int(s.end.col));
  r := Ropes.AppendChar(r, "(");
  c := s.children;
  WHILE c # NIL DO
    r := Ropes.Cat(r, EndTree(c));
    IF c.next # NIL THEN r := Ropes.AppendChar(r, ",") END;
    c := c.next
  END;
  RETURN Ropes.AppendChar(r, ")")
END EndTree;

PROCEDURE Ends(text: Rope): Rope;
VAR m: PlsScanner.Symbol;
BEGIN
  m := PlsScanner.Outline(PlsScanner.Tokenize(text));
  IF m = NIL THEN RETURN NIL END;
  RETURN EndTree(m)
END Ends;

PROCEDURE Header;
VAR h1, h2: PlsScanner.Header;

  PROCEDURE Alone(t: ARRAY OF CHAR);
  VAR text: Rope;
  BEGIN
    text := S(t);
    PlsScanner.ParseHeader(text, h1); PlsScanner.ParseHeaderOf(PlsScanner.Tokenize(text), h2);
    EqR(ShowHeader(h1), ShowHeader(h2), "header alone")
  END Alone;

BEGIN
  PlsScanner.ParseHeaderOf(tokens, h1);
  Check.Check(Ropes.EqualString(h1.name, "Demo"), "header name");
  Check.Check((h1.count = 2) & Ropes.EqualString(h1.imports[0].alias, "Out")
    & Ropes.EqualString(h1.imports[0].module, "Out") & Ropes.EqualString(h1.imports[1].alias, "L")
    & Ropes.EqualString(h1.imports[1].module, "Lib"), "header imports");
  PlsScanner.ParseHeader(source, h1); PlsScanner.ParseHeaderOf(tokens, h2);
  EqR(ShowHeader(h1), ShowHeader(h2), "header alone SOURCE");
  Alone(""); Alone("MODULE"); Alone("MODULE M"); Alone("MODULE M;"); Alone("MODULE M; IMPORT");
  Alone("MODULE M; IMPORT A, B := C"); Alone("MODULE M IMPORT A; VAR x: INTEGER;");
  Alone("MODULE M; VAR x: INTEGER; IMPORT A;"); Alone("MODULE M;; IMPORT A, (* B, *) C END");
  Alone("IMPORT A; MODULE M;")
END Header;

PROCEDURE FindMember;
VAR text: Rope; tl: TokenList;

  PROCEDURE At(record, name: ARRAY OF CHAR; line: LONGINT; col: ARRAY OF CHAR);
  (* find_member is at line, where col is; line -1 for None *)
  VAR k: LONGINT; label: ARRAY 64 OF CHAR;
  BEGIN
    k := PlsScanner.FindMember(tl, Ropes.FromString(record), Ropes.FromString(name));
    COPY("find_member ", label);
    IF line < 0 THEN EqI(k, -1, label)
    ELSE
      Check.Check((k >= 0) & (tl.t[k].line = line) & (tl.t[k].column = Col(text, line, col)), label)
    END
  END At;

BEGIN
  text := S("MODULE M;~CONST n = 2;~TYPE Item* = INTEGER; Base = RECORD END;~  List* = RECORD (Base) first*: Item; Item*, n-: INTEGER;~    a: ARRAY n OF CHAR; h: PROCEDURE (x, y: INTEGER);~    sub: RECORD g, y: CHAR END END;~  P = POINTER TO RECORD x: INTEGER END;~PROCEDURE (VAR l: List) Put*; END Put;~END M.~");
  tl := PlsScanner.Tokenize(text);
  At("List", "first", 3, "first"); At("List", "Item", 3, "Item*"); At("List", "n", 3, "n-");
  At("List", "y", -1, ""); At("List", "a", 4, "a:"); At("List.sub", "y", 5, "y:");
  At("List.sub", "g", 5, "g,"); At("P.base", "x", 6, "x:"); At("List", "Put", 7, "Put");
  At("List", "Base", -1, "")
END FindMember;

PROCEDURE AddFields;
VAR text, half: Rope; tl: TokenList; m, r: PlsScanner.Symbol; cut: LONGINT; i: INTEGER;
BEGIN
  Eq(Fields(S("MODULE M;~TYPE R* = RECORD (B) a*, b-: INTEGER;; s: RECORD c: CHAR END;~    p: PROCEDURE (x: INTEGER; y: CHAR): R; q: ARRAY 2 OF RECORD d: SET END;~    e, f: RECORD g: SET END END;~  P = POINTER TO RECORD n: P END;~VAR u, v: RECORD w: SET END; i: INTEGER;~PROCEDURE Q(x: INTEGER);~  VAR l: RECORD m: CHAR END;~END Q;~END M.~")),
    "R*:RECORD(a*:INTEGER(),b-:INTEGER(),s:RECORD(c:CHAR()),p:PROCEDURE (x: INTEGER; y: CHAR): R(),q:ARRAY 2 OF RECORD(d:SET()),e:RECORD(),f:RECORD(g:SET())),P:POINTER TO RECORD(n:P()),u:RECORD(),v:RECORD(w:SET()),i:INTEGER(),Q:PROCEDURE Q(x: INTEGER)(l:RECORD(m:CHAR()))",
    "add_fields");
  text := S("MODULE M; TYPE R = RECORD s: RECORD c: CHAR END END; END M.");
  tl := PlsScanner.Tokenize(text); m := PlsScanner.Outline(tl);
  PlsScanner.AddFields(m, tl);
  r := m.children;
  Check.Check((r.end.line = 0) & (r.end.col = Ropes.Find(text, "END END", 0) + 7), "add_fields record end");
  Check.Check((r.children.end.line = 0) & (r.children.end.col = Ropes.Find(text, "END END", 0) + 3),
    "add_fields field's record end");
  FOR i := 0 TO 1 DO
    IF i = 0 THEN half := S("MODULE M; VAR r: RECORD a: RECORD b: INTEGER~BEGIN END M.")
    ELSE half := S("MODULE M; VAR r: RECORD a: INTEGER;~BEGIN END M.")
    END;
    tl := PlsScanner.Tokenize(half); m := PlsScanner.Outline(tl);
    PlsScanner.AddFields(m, tl);
    r := m.children;
    Check.Check((r.end.line = 0) & (r.end.col = 15) & (r.children.end.line = 0)
      & (r.children.end.col = 25), "add_fields half-typed");
  END;
  Eq(Fields(S("MODULE M; VAR r: RECORD a: RECORD b: INTEGER~BEGIN END M.")),
    "r:RECORD(a:RECORD(b:INTEGER()))", "add_fields half-typed fields");
  Eq(Fields(S("MODULE M; TYPE R = RECORD POINTER x: INTEGER; 1 +; y: CHAR END; END M.")),
    "R:RECORD(x:INTEGER(),y:CHAR())", "add_fields not a field");
  Eq(Fields(S("MODULE M; TYPE R = RECORD x")), "R:RECORD()", "add_fields record begun");
  FOR cut := 0 TO Ropes.Length(text) - 1 DO
    half := Fields(Ropes.Substring(text, 0, cut))
  END;
  Check.Check(TRUE, "add_fields never fails")
END AddFields;

PROCEDURE WithRecord;
VAR text, decl: Rope; tl: TokenList; r, v, y, e0, e1, e2: LONGINT;

  PROCEDURE At(line, column: LONGINT): LONGINT;
  VAR k: LONGINT;
  BEGIN
    FOR k := 0 TO tl.n - 1 DO
      IF (tl.t[k].line = line) & (tl.t[k].column = column) THEN RETURN k END
    END;
    RETURN -1
  END At;

BEGIN
  text := S("MODULE M;~TYPE R = RECORD (B)  ~``x: INTEGER;  (* x *)~~``y: RECORD z: CHAR END~`END;~VAR v: RECORD w: SET END; n: INTEGER;~END M.~");
  tl := PlsScanner.Tokenize(text);
  r := At(1, 5); v := At(6, 4); y := At(4, 2);
  e0 := Nth(tl, "END", 0); e1 := Nth(tl, "END", 1); e2 := Nth(tl, "END", 2);
  decl := PlsScanner.DeclarationText(tl, r, "type");
  Eq(decl, "TYPE R = RECORD", "with_record declaration");
  Eq(PlsScanner.WithRecord(decl, text, tl, r, e1),
    "TYPE R = RECORD (B)~`x: INTEGER;  (* x *)~~`y: RECORD z: CHAR END~END", "with_record type");
  Eq(PlsScanner.WithRecord(S("y: RECORD"), text, tl, y, e0), "y: RECORD z: CHAR END", "with_record field");
  Eq(PlsScanner.WithRecord(S("VAR v: RECORD"), text, tl, v, e2), "VAR v: RECORD w: SET END",
    "with_record variable");
  EqR(PlsScanner.WithRecord(decl, text, tl, r, e1 + 1), decl, "with_record not an END");
  Eq(PlsScanner.WithRecord(S("VAR n: INTEGER"), text, tl, v + 8, e2), "VAR n: INTEGER",
    "with_record not a RECORD");
  EqR(PlsScanner.WithRecord(decl, text, tl, e1, e0), decl, "with_record END before");
  Eq(PlsScanner.WithRecord(S("VAR v: SET"), text, tl, v, e2), "VAR v: SET", "with_record SET")
END WithRecord;

PROCEDURE LongRecord;
(* with_record cuts a long record short: RECORD_LINES *)
VAR b: Ropes.Builder; text, got: Rope; tl: TokenList; i: LONGINT; p: Ropes.Pieces;
BEGIN
  Ropes.StartBuilder(b); Ropes.PutString(b, "MODULE M; TYPE R = RECORD");
  FOR i := 1 TO 50 DO
    Ropes.PutChar(b, 0AX); Ropes.PutString(b, "  f"); Ropes.PutRope(b, Int(i)); Ropes.PutString(b, ": INTEGER;")
  END;
  Ropes.PutChar(b, 0AX); Ropes.PutString(b, "END; END M.");
  text := Ropes.Built(b); tl := PlsScanner.Tokenize(text);
  got := PlsScanner.WithRecord(S("TYPE R = RECORD"), text, tl, Nth(tl, "R", 0), Nth(tl, "END", 0));
  p := Lines(got);
  Check.Check((LEN(p^) = 1 + PlsScanner.recordLines) & Ropes.EqualString(p[1], "  f1: INTEGER;")
    & Ropes.EqualString(p[38], "  f38: INTEGER;") & Ropes.EqualString(p[39], "  ...")
    & Ropes.EqualString(p[40], "END"), "with_record long record")
END LongRecord;

PROCEDURE Marks;
VAR m, c: PlsScanner.Symbol; r: Rope;
BEGIN
  m := PlsScanner.Outline(PlsScanner.Tokenize(S(
    "MODULE M; CONST c* = 1; VAR r-: INTEGER; v: CHAR;~PROCEDURE P*; END P; PROCEDURE Q; END Q; END M.")));
  r := NIL; c := m.children;
  WHILE c # NIL DO
    r := Ropes.Cat(Ropes.Cat(Ropes.Cat(r, c.name), c.mark), Ropes.FromString("/"));
    IF c.exported THEN r := Ropes.AppendString(r, "T ") ELSE r := Ropes.AppendString(r, "F ") END;
    c := c.next
  END;
  Eq(r, "c*/T r-/T v/F P*/T Q/F ", "marks")
END Marks;

PROCEDURE Outline;
VAR c, outer: PlsScanner.Symbol; r: Rope; lines: Ropes.Pieces;
BEGIN
  r := NIL; c := module.children;
  WHILE c # NIL DO
    r := Ropes.Cat(Ropes.AppendChar(Ropes.Cat(r, c.name), " "), Int(c.kind));
    r := Ropes.AppendChar(r, ","); c := c.next
  END;
  Eq(r, "max 14,r 14,T 23,P 5,x 13,y 13,s 13,Later 12,Show 6,Outer 12,Later 12,", "outline");
  outer := PlsScanner.Child(module, 9);
  Check.Check(outer.exported, "outline exported");
  Eq(outer.detail, "PROCEDURE Outer*(n: INTEGER): INTEGER", "outline detail");
  Check.Check((outer.count = 2) & Ropes.EqualString(outer.children.name, "k")
    & Ropes.EqualString(outer.children.next.name, "Inner"), "outline children");
  EqI(outer.end.line, LineIndex(source, "END Outer;"), "outline procedure end");
  c := PlsScanner.Child(module, 4); Eq(c.detail, "INTEGER", "outline variable detail");
  lines := Lines(source);
  EqI(module.end.line, LEN(lines^) - 2, "outline module end")  (* the text ends with a newline *)
END Outline;

PROCEDURE Scope;
VAR p: PlsScanner.Pos; s: PlsScanner.Symbol; outerLine: LONGINT;
BEGIN
  p.line := LineIndex(source, "  BEGIN RETURN 1"); p.col := 5;
  s := PlsScanner.FindInScope(module, Ropes.FromString("k"), p);
  Check.Check((s # NIL) & Ropes.EqualString(s.detail, "CHAR"), "scope inner");
  outerLine := LineIndex(source, "  WHILE n > 0 DO DEC(n); k := L.P(k) END;");
  p.line := outerLine;
  s := PlsScanner.FindInScope(module, Ropes.FromString("k"), p);
  Check.Check((s # NIL) & Ropes.EqualString(s.detail, "INTEGER"), "scope outer");
  s := PlsScanner.FindInScope(module, Ropes.FromString("x"), p);
  Check.Check((s # NIL) & (s.kind = PlsScanner.variableKind), "scope module")
END Scope;

PROCEDURE Unfinished;
VAR m: PlsScanner.Symbol; tl: TokenList;
BEGIN
  m := PlsScanner.Outline(PlsScanner.Tokenize(S("MODULE M;~PROCEDURE P(x: INTEGER);~BEGIN~  IF x")));
  Check.Check((m.count = 1) & Ropes.EqualString(m.children.name, "P"), "unfinished");
  Check.Check(PlsScanner.Outline(PlsScanner.Tokenize(NIL)) = NIL, "unfinished empty");
  tl := PlsScanner.Tokenize(S('MODULE M; VAR s: ARRAY 4 OF CHAR; BEGIN s := "abc~ END M.'));
  Check.Check(tl.n > 0, "unfinished string")
END Unfinished;

PROCEDURE EndByName;
VAR text, r: Rope; cut: LONGINT;
BEGIN
  Eq(Ends(S("MODULE M;~PROCEDURE P(x: INTEGER);~BEGIN~  IF x > 0 THEN~END P;~PROCEDURE Q;~BEGIN END Q;~END M.")),
    "M 0 7.5(P 1 4.5(),Q 5 6.11())", "end_by_name IF open");
  Eq(Ends(S("MODULE M;~PROCEDURE P(x: INTEGER);~BEGIN~  x := 1 END;~  x := 2~END P;~PROCEDURE Q;~BEGIN END Q;~END M.")),
    "M 0 8.5(P 1 5.5(),Q 6 7.11())", "end_by_name END too many");
  Eq(Ends(S("MODULE M;~PROCEDURE P;~  PROCEDURE In; BEGIN WHILE TRUE DO END In;~  PROCEDURE Open;~  BEGIN x := 1~END P;~PROCEDURE Q;~BEGIN END Q;~END M.")),
    "M 0 8.5(P 1 5.5(In 2 2.42(),Open 3 4.14()),Q 6 7.11())", "end_by_name nested");
  Eq(Ends(S("MODULE M;~PROCEDURE New;~BEGIN~  x := 1~PROCEDURE Q;~BEGIN END Q;~END M.")),
    "M 0 6.5(New 1 3.8(),Q 4 5.11())", "end_by_name being written");
  Eq(Ends(S("MODULE M;~PROCEDURE P;~  PROCEDURE In; BEGIN END In;~BEGIN x := 1~PROCEDURE Q;~BEGIN END Q;~END M.")),
    "M 0 6.5(P 1 3.12(In 2 2.28()),Q 4 5.11())", "end_by_name inner ended");
  Eq(Ends(S("MODULE M;~CONST FOR$_X* = 1;~END M.")), "M 0 2.5()", "end_by_name FOR$_X");
  text := S("MODULE M;~PROCEDURE P;~BEGIN IF TRUE THEN END; WHILE FALSE DO END~END P;~PROCEDURE Q;~BEGIN END Q;~END M.");
  Eq(Ends(text), "M 0 6.5(P 1 3.5(),Q 4 5.11())", "end_by_name parses");
  FOR cut := 0 TO Ropes.Length(text) - 1 DO r := Ends(Ropes.Substring(text, 0, cut)) END;
  Check.Check(TRUE, "end_by_name never fails")
END EndByName;

PROCEDURE DeclarationText;
VAR text: Rope; tl: TokenList;

  PROCEDURE D(name, kind: ARRAY OF CHAR; nth: LONGINT; want: ARRAY OF CHAR);
  VAR got: Rope; label: ARRAY 64 OF CHAR;
  BEGIN
    got := PlsScanner.DeclarationText(tl, Nth(tl, name, nth), kind);
    COPY("declaration_text ", label);
    IF want = "" THEN Check.Check(got = NIL, label) ELSE Eq(got, want, label) END
  END D;

BEGIN
  text := S("MODULE M;~TYPE R* = RECORD a, b*: INTEGER; s: RECORD x: CHAR END; p: PROCEDURE (x: INTEGER): BOOLEAN END;~  P = POINTER TO RECORD (R) c: SET END;~CONST k* = 3 * 4;~PROCEDURE (VAR r: R) Do*(x, y: INTEGER; VAR z: ARRAY OF CHAR): BOOLEAN;~  VAR i, j: LONGINT; q: P;~BEGIN RETURN TRUE END Do;~PROCEDURE ^ F(a: INTEGER);~END M.");
  tl := PlsScanner.Tokenize(text);
  D("a", "field", 0, "a: INTEGER"); D("b", "field", 0, "b*: INTEGER");
  D("s", "field", 0, "s: RECORD"); D("x", "field", 0, "x: CHAR");
  D("p", "field", 0, "p: PROCEDURE (x: INTEGER): BOOLEAN"); D("c", "field", 0, "c: SET");
  D("R", "type", 0, "TYPE R* = RECORD"); D("P", "type", 0, "TYPE P = POINTER TO RECORD");
  D("k", "const", 0, "CONST k* = 3 * 4"); D("r", "param", 0, "VAR r: R");
  D("x", "param", 2, "x: INTEGER"); D("y", "param", 0, "y: INTEGER");
  D("z", "param", 0, "VAR z: ARRAY OF CHAR"); D("j", "var", 0, "VAR j: LONGINT");
  D("q", "var", 0, "VAR q: P");
  D("Do", "method", 0, "PROCEDURE (VAR r: R) Do*(x, y: INTEGER; VAR z: ARRAY OF CHAR): BOOLEAN");
  D("F", "proc", 0, "PROCEDURE ^ F(a: INTEGER)");
  D("TRUE", "var", 0, ""); D("k", "var", 0, "")
END DeclarationText;

PROCEDURE ShowParams(VAR ps: PlsScanner.Params; formal: BOOLEAN): Rope;
VAR r: Rope; i: LONGINT;
BEGIN
  r := NIL;
  FOR i := 0 TO ps.n - 1 DO
    IF ~(formal & ps.p[i].receiver) THEN
      r := Ropes.Cat(Ropes.AppendChar(Ropes.Cat(r, ps.p[i].name), "="), ps.p[i].decl);
      r := Ropes.AppendChar(r, ";")
    END
  END;
  RETURN r
END ShowParams;

PROCEDURE Parameters;
VAR ps: PlsScanner.Params; heading: Rope; i: LONGINT; ok: BOOLEAN;

  PROCEDURE P(h, want: ARRAY OF CHAR);
  BEGIN
    PlsScanner.Parameters(S(h), ps);
    Eq(ShowParams(ps, FALSE), want, "parameters")
  END P;

BEGIN
  ps.p := NIL;
  P("PROCEDURE (VAR b: Box) Draw*(VAR x, y: INTEGER; s: ARRAY OF CHAR; f: PROCEDURE (a: INTEGER)): INTEGER",
    "b=VAR b: Box;x=VAR x: INTEGER;y=VAR y: INTEGER;s=s: ARRAY OF CHAR;f=f: PROCEDURE (a: INTEGER);");
  P("PROCEDURE P", ""); P("PROCEDURE P()", ""); P("PROCEDURE P(a: INT", "");
  heading := S("PROCEDURE (b: Box) Put*(VAR x, y: INTEGER; s: ARRAY OF CHAR)");
  PlsScanner.Parameters(heading, ps);
  Eq(ShowParams(ps, TRUE), "x=VAR x: INTEGER;y=VAR y: INTEGER;s=s: ARRAY OF CHAR;", "formal_parameters");
  ok := TRUE;
  FOR i := 0 TO ps.n - 1 DO
    IF ~Ropes.Equal(Ropes.Substring(heading, ps.p[i].start, ps.p[i].end - ps.p[i].start), ps.p[i].name) THEN
      ok := FALSE
    END
  END;
  Check.Check(ok, "formal_parameters columns")
END Parameters;

PROCEDURE ShowDesignator(VAR d: PlsScanner.Designator): Rope;
VAR r: Rope; i: LONGINT;
BEGIN
  r := NIL;
  FOR i := 0 TO d.n - 1 DO
    CASE d.s[i].kind OF
      PlsScanner.selName: r := Ropes.Cat(r, d.s[i].name)
    | PlsScanner.selField: r := Ropes.Cat(Ropes.AppendChar(r, "."), d.s[i].name)
    | PlsScanner.selIndex: r := Ropes.AppendChar(Ropes.Cat(Ropes.AppendChar(r, "["), Int(d.s[i].count)), "]")
    | PlsScanner.selDeref: r := Ropes.AppendChar(r, "^")
    | PlsScanner.selGuard:
      r := Ropes.AppendChar(r, "(");
      IF d.s[i].qualifier # NIL THEN r := Ropes.AppendChar(Ropes.Cat(r, d.s[i].qualifier), ".") END;
      r := Ropes.AppendChar(Ropes.Cat(r, d.s[i].name), ")")
    END
  END;
  RETURN r
END ShowDesignator;

PROCEDURE OpenCall;

  PROCEDURE C(text, want: ARRAY OF CHAR);
  (* want "callee commas", "" for None *)
  VAR d: PlsScanner.Designator; commas: LONGINT; got: Rope;
  BEGIN
    d.s := NIL;
    IF PlsScanner.OpenCall(PlsScanner.Tokenize(S(text)), d, commas) THEN
      got := Ropes.Cat(Ropes.AppendChar(ShowDesignator(d), " "), Int(commas))
    ELSE got := NIL
    END;
    Eq(got, want, "open_call")
  END C;

BEGIN
  C("P(", "P 0"); C("x := M.P(a, f(b, c), ", "M.P 2"); C("r.Put(a[i, j", "r.Put 0");
  C("b.Draw^(x, {1, 2} ", "b.Draw 1"); C("IF P(x DIV 2", "P 0");
  C("P(a); x := 1", ""); C("P(a) THEN y", ""); C("x := (a + ", "");
  C("x := r~  .Put(a,~  b", "r.Put 1"); C("M.~  P(a", "P 0"); C("b.Draw^(x", "b.Draw 0");
  C("x := P~  (a", ""); C("x := b.Draw^~  (a", ""); C("x :=~  (a + ", "")
END OpenCall;

PROCEDURE Designators;
(* designator(): not in test_oberon.py, but members.py's *)

  PROCEDURE D(text, want: ARRAY OF CHAR);
  VAR d: PlsScanner.Designator; got: Rope;
  BEGIN
    d.s := NIL;
    IF PlsScanner.DesignatorOf(PlsScanner.Tokenize(S(text)), d) THEN got := ShowDesignator(d)
    ELSE got := NIL
    END;
    Eq(got, want, "designator")
  END D;

BEGIN
  D("x := a.b[i, j]^(M.T).", "a.b[2]^(M.T)"); D("p(T).", "p(T)"); D("x.", "x");
  D("a.~b.", "b"); D("x := 1 + .", ""); D("x", ""); D("(a).", "")
END Designators;

PROCEDURE EnclosingRecord;
VAR tl, half: TokenList;
BEGIN
  tl := PlsScanner.Tokenize(S("TYPE R = RECORD (B) a: RECORD b: INTEGER END;~  h: PROCEDURE (x: INTEGER); c: INTEGER END;~VAR v: INTEGER;"));
  EqI(PlsScanner.EnclosingRecord(tl, Last(tl, "a")), Nth(tl, "RECORD", 0), "enclosing_record a");
  EqI(PlsScanner.EnclosingRecord(tl, Last(tl, "b")), Nth(tl, "RECORD", 1), "enclosing_record b");
  EqI(PlsScanner.EnclosingRecord(tl, Last(tl, "c")), Nth(tl, "RECORD", 0), "enclosing_record c");
  EqI(PlsScanner.EnclosingRecord(tl, Last(tl, "v")), -1, "enclosing_record v");
  half := PlsScanner.Tokenize(S("TYPE R = RECORD a: INTEGER~VAR v: INTEGER;"));
  EqI(PlsScanner.EnclosingRecord(half, 8), -1, "enclosing_record half")
END EnclosingRecord;

PROCEDURE WithGuard;
VAR tl: TokenList;

  PROCEDURE G(word, name, want: ARRAY OF CHAR);
  VAR j: LONGINT; got: Rope;
  BEGIN
    j := PlsScanner.WithGuard(tl, Last(tl, word), Ropes.FromString(name));
    IF j < 0 THEN got := NIL
    ELSE
      got := tl.t[j].text;
      IF PlsScanner.Is(tl, j + 1, ".") THEN got := Ropes.Cat(Ropes.AppendChar(got, "."), tl.t[j + 2].text) END
    END;
    Eq(got, want, "with_guard")
  END G;

BEGIN
  tl := PlsScanner.Tokenize(S("PROCEDURE P(x: T);~BEGIN~  WITH x: M.A DO a1~    IF c THEN WHILE d DO END; a2 END~  | x: B DO b1;~    WITH y: C DO c1 END; b2~  | y: D DO d1~  ELSE e1~  END;~  f1~END P~"));
  G("a1", "x", "M.A"); G("a2", "x", "M.A"); G("b1", "x", "B"); G("c1", "x", "B");
  G("c1", "y", "C"); G("b2", "x", "B"); G("b2", "y", ""); G("d1", "x", "");
  G("d1", "y", "D"); G("e1", "x", ""); G("e1", "y", ""); G("f1", "x", "")
END WithGuard;

PROCEDURE InImportList;

  PROCEDURE I(text: ARRAY OF CHAR; want: BOOLEAN);
  BEGIN Check.Check(PlsScanner.InImportList(PlsScanner.Tokenize(S(text))) = want, "in_import_list")
  END I;

BEGIN
  I("MODULE M; IMPORT ", TRUE); I("MODULE M; IMPORT A, ", TRUE);
  I("MODULE M;~IMPORT A,~  S := ", TRUE); I("MODULE M; IMPORT A ", FALSE);
  I("MODULE M; IMPORT A; VAR x, ", FALSE); I("MODULE M; VAR x := ", FALSE)
END InImportList;

PROCEDURE InCode;

  PROCEDURE C(text: ARRAY OF CHAR; want: BOOLEAN);
  BEGIN Check.Check(PlsScanner.InCode(S(text)) = want, "in_code")
  END C;

BEGIN
  C("x := y", TRUE); C("x (* c *) ", TRUE); C('s := "a"; x', TRUE);
  C("x := (* c", FALSE); C("x := (* (* c *) d", FALSE); C('x := "ab', FALSE)
END InCode;

PROCEDURE Types;
(* declared, record_fields, type_bound, array_dimensions: members.py's *)
VAR tl: TokenList; t, receivers: RopeTables.Table; e: RopeTables.Entry; r: Rope; base, j, dims, element: LONGINT;
    fs: PlsScanner.Fields; bs: PlsScanner.Bounds; i: LONGINT;
BEGIN
  tl := PlsScanner.Tokenize(S("MODULE M;~TYPE T* = RECORD (B) a, b*: INTEGER; s: RECORD c: CHAR END;~    h: PROCEDURE (x: INTEGER) END;~  A = ARRAY 3, 4 OF T;~VAR v*, w: T; p: POINTER TO T;~PROCEDURE (VAR t: T) Put*(x: INTEGER); VAR k: INTEGER; END Put;~PROCEDURE ^ (t: T) Get(): INTEGER;~PROCEDURE (t: T) Get(): INTEGER; BEGIN RETURN 0 END Get;~PROCEDURE (t: T) Put(x: CHAR); END Put;~END M."));
  t := PlsScanner.DeclaredIn(tl);
  r := NIL; e := RopeTables.First(t);
  WHILE e # NIL DO
    r := Ropes.Cat(r, e.key);
    IF e(PlsScanner.Declared).isType THEN r := Ropes.AppendString(r, " TYPE ")
    ELSE r := Ropes.AppendString(r, " VAR ")
    END;
    r := Ropes.AppendChar(Ropes.Cat(r, tl.t[e(PlsScanner.Declared).at].text), ";");
    e := RopeTables.Next(e)
  END;
  Eq(r, "T TYPE RECORD;A TYPE ARRAY;v VAR T;w VAR T;p VAR POINTER;k VAR INTEGER;", "declared");
  j := Nth(tl, "RECORD", 0);
  fs.f := NIL; PlsScanner.RecordFields(tl, j, base, fs);
  r := NIL;
  FOR i := 0 TO fs.n - 1 DO r := Ropes.AppendChar(Ropes.Cat(r, fs.f[i].text), ";") END;
  Eq(r, "a: INTEGER;b*: INTEGER;s: RECORD;h: PROCEDURE (x: INTEGER);", "record_fields");
  Check.Check(Ropes.EqualString(tl.t[base].text, "B") & fs.f[1].exported & ~fs.f[0].exported
    & Ropes.EqualString(tl.t[fs.f[2].typeStart].text, "RECORD"), "record_fields base");
  receivers := RopeTables.New(NIL); NEW(e); RopeTables.Put(receivers, Ropes.FromString("T"), e);
  bs.b := NIL; PlsScanner.TypeBound(tl, receivers, bs);
  r := NIL;
  FOR i := 0 TO bs.n - 1 DO r := Ropes.AppendChar(Ropes.Cat(r, bs.b[i].heading), ";") END;
  Eq(r, "PROCEDURE (VAR t: T) Put*(x: INTEGER);PROCEDURE ^ (t: T) Get(): INTEGER;", "type_bound");
  Check.Check(PlsScanner.ArrayDimensions(tl, Nth(tl, "ARRAY", 0), dims, element) & (dims = 2)
    & Ropes.EqualString(tl.t[element].text, "T"), "array_dimensions");
  EqI(PlsScanner.TypeStart(tl, Nth(tl, "v", 0)), Nth(tl, "T", 2), "type_start")
END Types;

BEGIN
  source := S('MODULE Demo;  (* a (* nested *) comment *)~IMPORT Out, L := Lib;~CONST max* = 10; r = 1..5;~TYPE~  T* = RECORD a, b: INTEGER END;~  P = POINTER TO RECORD (T) c: CHAR END;~VAR x*, y: INTEGER; s: ARRAY 8 OF CHAR;~~PROCEDURE^ Later(n: INTEGER);~~PROCEDURE (t: P) Show*;~BEGIN~  IF t.c = "x" THEN Out.Char(t.c) END~END Show;~~PROCEDURE Outer*(n: INTEGER): INTEGER;~  VAR k: INTEGER;~  PROCEDURE Inner(): INTEGER;~    VAR k: CHAR;~  BEGIN RETURN 1~  END Inner;~BEGIN~  WHILE n > 0 DO DEC(n); k := L.P(k) END;~  CASE n OF 1: x := 1 | 2: y := 2 ELSE END;~  RETURN k~END Outer;~~PROCEDURE Later(n: INTEGER);~BEGIN~END Later;~~BEGIN x := 0FFH; y := 1~END Demo.~');
  tokens := PlsScanner.Tokenize(source);
  module := PlsScanner.Outline(tokens);
  Header; FindMember; AddFields; WithRecord; LongRecord; Marks; Outline; Scope;
  Unfinished; EndByName; DeclarationText; Parameters; OpenCall; Designators;
  EnclosingRecord; WithGuard; InImportList; InCode; Types;
  Check.Summary
END OutlineTest.
