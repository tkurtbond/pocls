MODULE ScannerTest; (* PlsScanner against tests/test_oberon.py's cases *)

IMPORT Ropes, PlsScanner, Check;

TYPE Rope = Ropes.Rope;

VAR text: Rope;

PROCEDURE Show(VAR h: PlsScanner.Header): Rope;
(* "name|alias=module,..." with "-" for no name *)
VAR r: Rope; i: LONGINT;
BEGIN
  IF h.name = NIL THEN r := Ropes.FromString("-") ELSE r := h.name END;
  r := Ropes.AppendString(r, "|");
  FOR i := 0 TO h.count - 1 DO
    IF i > 0 THEN r := Ropes.AppendString(r, ",") END;
    r := Ropes.Cat(r, h.imports[i].alias);
    r := Ropes.AppendString(r, "=");
    r := Ropes.Cat(r, h.imports[i].module)
  END;
  RETURN r
END Show;

PROCEDURE Header(t, expected: ARRAY OF CHAR);
VAR h: PlsScanner.Header;
BEGIN
  PlsScanner.ParseHeader(Ropes.FromString(t), h);
  Check.Check(Ropes.EqualString(Show(h), expected), t)
END Header;

PROCEDURE Line(s: ARRAY OF CHAR);
BEGIN
  text := Ropes.AppendString(text, s); text := Ropes.AppendChar(text, 0AX)
END Line;

PROCEDURE Index(line: Rope; s: ARRAY OF CHAR): LONGINT;
BEGIN RETURN Ropes.Find(line, s, 0)
END Index;

PROCEDURE Words;
VAR line: Rope; w: PlsScanner.Word; ok: BOOLEAN;
BEGIN
  line := Ropes.FromString("  WHILE n > 0 DO DEC(n); k := L.P(k) END;");
  ok := PlsScanner.WordAt(line, Index(line, "P("), w);
  Check.Check(ok & (w.qualifier # NIL) & Ropes.EqualString(w.qualifier, "L")
    & Ropes.EqualString(w.name, "P") & ~w.onQualifier, "word_at P(");
  ok := PlsScanner.WordAt(line, Index(line, "L."), w);
  Check.Check(ok & (w.qualifier # NIL) & Ropes.EqualString(w.qualifier, "L")
    & Ropes.EqualString(w.name, "P") & w.onQualifier, "word_at L.");
  ok := PlsScanner.WordAt(line, Index(line, "DEC") + 1, w);
  Check.Check(ok & (w.qualifier = NIL) & Ropes.EqualString(w.name, "DEC"), "word_at DEC");
  Check.Check(~PlsScanner.WordAt(Ropes.FromString("x := 12"), 6, w), "word_at number");
  Check.Check(PlsScanner.QualifiedRest(Ropes.FromString("Lib.P(x)"), 3) = 5, "qualified_rest")
END Words;

PROCEDURE Tokens;
VAR s: PlsScanner.Scanner; t: PlsScanner.Token; nested, hex, range: BOOLEAN;
    prev: Rope;
BEGIN
  PlsScanner.Start(s, text); nested := FALSE; hex := FALSE; range := FALSE; prev := NIL;
  WHILE PlsScanner.Next(s, t) DO
    IF Ropes.EqualString(t.text, "nested") THEN nested := TRUE END;
    IF Ropes.EqualString(t.text, "0FFH") & (t.kind = PlsScanner.number) THEN hex := TRUE END;
    IF Ropes.EqualString(t.text, "..") & (prev # NIL) & Ropes.EqualString(prev, "1") THEN range := TRUE END;
    prev := t.text
  END;
  Check.Check(~nested, "nested comment skipped");
  Check.Check(hex, "0FFH is one number");
  Check.Check(range, "1..5 scans as 1 ..")
END Tokens;

PROCEDURE Positions;
VAR h: PlsScanner.Header;
BEGIN
  PlsScanner.ParseHeader(text, h);
  Check.Check((h.count = 2) & (h.imports[1].aliasToken.line = 1)
    & (h.imports[1].aliasToken.column = 12)
    & (h.imports[1].moduleToken.column = 17), "import token places")
END Positions;

BEGIN
  text := NIL;
  Line("MODULE Demo;  (* a (* nested *) comment *)");
  Line("IMPORT Out, L := Lib;");
  Line("CONST max* = 10; r = 1..5;");
  Line("BEGIN x := 0FFH; y := 1");
  Line("END Demo.");
  Header("", "-|");
  Header("MODULE", "-|");
  Header("MODULE M", "M|");
  Header("MODULE M;", "M|");
  Header("MODULE M; IMPORT", "M|");
  Header("MODULE M; IMPORT A, B := C", "M|A=A,B=C");
  Header("MODULE M IMPORT A; VAR x: INTEGER;", "M|A=A");
  Header("MODULE M; VAR x: INTEGER; IMPORT A;", "M|");
  Header("MODULE M;; IMPORT A, (* B, *) C END", "M|A=A,C=C");
  Header("IMPORT A; MODULE M;", "-|A=A");
  Tokens; Positions; Words;
  Check.Summary
END ScannerTest.
