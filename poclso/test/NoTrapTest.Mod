MODULE NoTrapTest; (* D4.6b: PlsScanner never traps *)

(* The scanner must never fail on half-typed text. This feeds it
   prefixes of real modules, and those modules with a line deleted, and
   asks of each text what the server asks: the header, the outline with
   its fields, the word at positions in its lines, the contexts of
   completion and signature help at its end, and the types by text.
   Passing is getting to the end: a trap stops the program, after the
   name of the module it was on.

   The modules are the files listed, one to a line, in the file that
   POCLSO_SCAN_FILES names (the GNUmakefile lists Peaseblossom's src);
   without it the test is skipped. Every prefix of every module would
   be quadratic in the worst way, so it takes about `samples` of them,
   at token boundaries an even stride apart, and as many one character
   into a token; and deletes about `samples` lines, an even stride
   apart: `most` of each, fewer in a module so long that they would
   come to more than `budget` bytes. POCLSO_SCAN_SAMPLES sets `most`
   (40 by default; 120 takes about a minute on Peaseblossom's src). *)

IMPORT Out, Platform, Ropes, RopeTables, PlsScanner, PlsFiles, Check;

CONST
  defaultMost = 40;    (* samples of each kind in a module, at most *)
  bytesPerSample = 66667;  (* budget is most of these *)

VAR samples, most, budget: LONGINT;

TYPE Rope = Ropes.Rope; TokenList = PlsScanner.TokenList;

VAR texts: LONGINT;  (* how many texts were tried *)


PROCEDURE Words(text: Rope);
(* word_at at the start, the middle, the end and past the end of each
   line, and at each "." *)
VAR lines: Ropes.Pieces; i, n, j: LONGINT; w: PlsScanner.Word; ok: BOOLEAN; nl: ARRAY 2 OF CHAR;
BEGIN
  nl[0] := 0AX; nl[1] := 0X;
  lines := Ropes.SplitArray(text, nl);
  FOR i := 0 TO LEN(lines^) - 1 DO
    n := Ropes.Length(lines[i]);
    ok := PlsScanner.WordAt(lines[i], 0, w); ok := PlsScanner.WordAt(lines[i], n DIV 2, w);
    ok := PlsScanner.WordAt(lines[i], n, w); ok := PlsScanner.WordAt(lines[i], n + 3, w);
    j := Ropes.IndexChar(lines[i], ".", 0);
    WHILE j >= 0 DO
      ok := PlsScanner.WordAt(lines[i], j, w); ok := PlsScanner.WordAt(lines[i], j + 1, w);
      n := PlsScanner.QualifiedRest(lines[i], j);
      j := Ropes.IndexChar(lines[i], ".", j + 1)
    END
  END
END Words;

PROCEDURE Symbols(s: PlsScanner.Symbol; tl: TokenList; module: PlsScanner.Symbol);
(* each procedure's parameters, and the names in scope at each symbol *)
VAR c, f: PlsScanner.Symbol; ps: PlsScanner.Params;
BEGIN
  ps.p := NIL; c := s.children;
  WHILE c # NIL DO
    IF (c.kind = PlsScanner.functionKind) OR (c.kind = PlsScanner.methodKind) THEN
      PlsScanner.Parameters(c.detail, ps)
    END;
    f := PlsScanner.FindInScope(module, c.name, c.end);
    Symbols(c, tl, module);
    c := c.next
  END
END Symbols;

PROCEDURE AtEnd(text: Rope; tl: TokenList);
(* what completion and signature help ask at the end of text *)
VAR d: PlsScanner.Designator; commas, k: LONGINT; b: BOOLEAN; x: Rope;
BEGIN
  d.s := NIL; x := Ropes.FromString("x");
  b := PlsScanner.DesignatorOf(tl, d);
  b := PlsScanner.OpenCall(tl, d, commas);
  b := PlsScanner.InImportList(tl);
  k := PlsScanner.WithGuard(tl, tl.n, x);
  IF d.n > 0 THEN k := PlsScanner.WithGuard(tl, tl.n, d.s[0].name) END;
  k := PlsScanner.EnclosingRecord(tl, tl.n);
  b := PlsScanner.InCode(text)
END AtEnd;

PROCEDURE Types(text: Rope; tl: TokenList);
(* the types by text, and the declarations shown in hovers, at a
   sample of the tokens *)
VAR declared: RopeTables.Table; e: RopeTables.Entry; stride, k, j, base, dims, element, end: LONGINT;
    fs: PlsScanner.Fields; bs: PlsScanner.Bounds; r, decl: Rope;
BEGIN
  declared := PlsScanner.DeclaredIn(tl);
  bs.b := NIL; PlsScanner.TypeBound(tl, declared, bs);
  fs.f := NIL;
  e := RopeTables.First(declared);
  WHILE e # NIL DO
    j := e(PlsScanner.Declared).at;
    IF PlsScanner.Is(tl, j, "RECORD") THEN PlsScanner.RecordFields(tl, j, base, fs) END;
    IF PlsScanner.Is(tl, j, "ARRAY") & PlsScanner.ArrayDimensions(tl, j, dims, element) THEN END;
    r := PlsScanner.TypeText(tl, j);
    IF fs.n > 0 THEN k := PlsScanner.FindMember(tl, e.key, fs.f[0].name) END;
    e := RopeTables.Next(e)
  END;
  stride := tl.n DIV samples + 1; k := 0;
  WHILE k < tl.n DO
    IF PlsScanner.Nm(tl, k) THEN
      j := PlsScanner.TypeStart(tl, k);
      j := PlsScanner.EnclosingRecord(tl, k);
      decl := PlsScanner.DeclarationText(tl, k, "var");
      decl := PlsScanner.DeclarationText(tl, k, "param");
      decl := PlsScanner.DeclarationText(tl, k, "field");
      decl := PlsScanner.DeclarationText(tl, k, "const");
      decl := PlsScanner.DeclarationText(tl, k, "proc");
      decl := PlsScanner.DeclarationText(tl, k, "type");
      IF decl # NIL THEN
        end := k;
        WHILE (end < tl.n) & ~PlsScanner.Is(tl, end, "END") DO INC(end) END;
        r := PlsScanner.WithRecord(decl, text, tl, k, end);
        r := PlsScanner.WithRecord(Ropes.FromString("x: RECORD"), text, tl, k, end)
      END
    END;
    INC(k, stride)
  END
END Types;

PROCEDURE Try(text: Rope; whole: BOOLEAN);
(* all of it, of text: a prefix (whole FALSE) or a module with a line
   deleted *)
VAR tl: TokenList; h: PlsScanner.Header; m: PlsScanner.Symbol;
BEGIN
  INC(texts);
  tl := PlsScanner.Tokenize(text);
  PlsScanner.ParseHeader(text, h);
  m := PlsScanner.Outline(tl);
  IF m # NIL THEN PlsScanner.AddFields(m, tl); Symbols(m, tl, m) END;
  AtEnd(text, tl);
  IF whole THEN Types(text, tl); Words(text) END
END Try;

PROCEDURE Module(path: Rope);
VAR text, before, after: Rope; tl: TokenList; stride, k, cut, n, line, at, next: LONGINT;
    starts: POINTER TO ARRAY OF LONGINT;
    buf: ARRAY 1024 OF CHAR;
BEGIN
  Ropes.ToString(path, buf); Out.String("  "); Out.String(buf); Out.Ln;
  IF ~PlsFiles.Read(path, text) THEN Check.Check(FALSE, "read a module"); RETURN END;
  samples := most;
  IF Ropes.Length(text) * most > budget THEN samples := budget DIV Ropes.Length(text) + 1 END;
  Try(text, TRUE);
  tl := PlsScanner.Tokenize(text);
  (* prefixes: at the end of a token, and one character into it *)
  n := 1; at := Ropes.IndexChar(text, 0AX, 0);
  WHILE at >= 0 DO INC(n); at := Ropes.IndexChar(text, 0AX, at + 1) END;
  NEW(starts, n); starts[0] := 0; line := 1; at := Ropes.IndexChar(text, 0AX, 0);
  WHILE at >= 0 DO starts[line] := at + 1; INC(line); at := Ropes.IndexChar(text, 0AX, at + 1) END;
  Try(NIL, FALSE);
  stride := tl.n DIV samples + 1; k := 0;
  WHILE k < tl.n DO
    cut := starts[tl.t[k].endLine] + tl.t[k].endColumn;
    Try(Ropes.Substring(text, 0, cut), FALSE);
    cut := starts[tl.t[k].line] + tl.t[k].column + 1;
    Try(Ropes.Substring(text, 0, cut), FALSE);
    k := k + stride
  END;
  (* lines deleted *)
  n := 0; at := 0;
  WHILE at >= 0 DO INC(n); at := Ropes.IndexChar(text, 0AX, at); IF at >= 0 THEN INC(at) END END;
  stride := n DIV samples + 1; line := 0; at := 0;
  WHILE at >= 0 DO
    next := Ropes.IndexChar(text, 0AX, at);
    IF line MOD stride = 0 THEN
      before := Ropes.Substring(text, 0, at);
      IF next < 0 THEN after := NIL ELSE after := Ropes.Substring(text, next + 1, Ropes.Length(text)) END;
      Try(Ropes.Cat(before, after), TRUE)
    END;
    IF next < 0 THEN at := -1 ELSE at := next + 1 END;
    INC(line)
  END
END Module;

PROCEDURE Most;
(* most and budget, from POCLSO_SCAN_SAMPLES or by default *)
VAR v: ARRAY 32 OF CHAR; i: LONGINT;
BEGIN
  most := 0;
  IF Platform.getEnv("POCLSO_SCAN_SAMPLES", v) THEN
    i := 0;
    WHILE (v[i] >= "0") & (v[i] <= "9") & (most < 100000) DO most := most * 10 + ORD(v[i]) - ORD("0"); INC(i) END
  END;
  IF most <= 0 THEN most := defaultMost END;
  budget := most * bytesPerSample
END Most;

PROCEDURE Run;
VAR list: ARRAY 1024 OF CHAR; text: Rope; files: Ropes.Pieces; i, modules: LONGINT; nl: ARRAY 2 OF CHAR;
BEGIN
  IF ~Platform.getEnv("POCLSO_SCAN_FILES", list) OR (list = "") THEN
    Out.String("skipped: POCLSO_SCAN_FILES names no list of modules"); Out.Ln; RETURN
  END;
  IF ~PlsFiles.Read(Ropes.FromString(list), text) THEN
    Check.Check(FALSE, "read the list of modules"); RETURN
  END;
  nl[0] := 0AX; nl[1] := 0X;
  files := Ropes.SplitArray(text, nl); modules := 0;
  FOR i := 0 TO LEN(files^) - 1 DO
    IF Ropes.Length(files[i]) > 0 THEN Module(files[i]); INC(modules) END
  END;
  Out.Int(modules, 0); Out.String(" modules, "); Out.Int(texts, 0); Out.String(" texts"); Out.Ln;
  Check.Check(modules > 0, "the scanner never traps")
END Run;

BEGIN
  texts := 0; Most; Run; Check.Summary
END NoTrapTest.
