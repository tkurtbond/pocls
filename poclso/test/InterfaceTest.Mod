MODULE InterfaceTest; (* PlsPoc's reading of poc -show-module's text *)

(* With file names as arguments, each holding poc -show-module's text,
   it prints for each what PlsPoc makes of it, for
   test/interface-compare.py to compare with what poc.py makes of it;
   alone, it checks a short interface. Ported from poc.py's functions at
   8b9110c. *)

IMPORT Args, Out, Ropes, PlsFiles, PlsPoc, Check;

TYPE Rope = Ropes.Rope;

PROCEDURE S(s: ARRAY OF CHAR): Rope;
(* s with "~" a newline *)
VAR b: Ropes.Builder; i: LONGINT;
BEGIN
  Ropes.StartBuilder(b); i := 0;
  WHILE (i < LEN(s)) & (s[i] # 0X) DO
    IF s[i] = "~" THEN Ropes.PutChar(b, 0AX) ELSE Ropes.PutChar(b, s[i]) END;
    INC(i)
  END;
  RETURN Ropes.Built(b)
END S;

PROCEDURE Eq(got: Rope; want, label: ARRAY OF CHAR);
BEGIN
  Check.Check(Ropes.Equal(got, S(want)), label);
  IF ~Ropes.Equal(got, S(want)) THEN
    Out.String("  got:  "); Ropes.Write(got); Out.Ln;
    Out.String("  want: "); Out.String(want); Out.Ln
  END
END Eq;

PROCEDURE Dump(text: Rope);
(* the lines interface-compare.py writes for poc.py's functions *)
VAR names, kinds, decls: Ropes.PieceList; i, line, col: LONGINT; d: Rope;
BEGIN
  Out.String("COUNT "); Ropes.Write(PlsPoc.CountInterface(text)); Out.Ln;
  PlsPoc.InterfaceNames(text, names, kinds, decls);
  FOR i := 0 TO names.n - 1 DO
    Out.String("NAME "); Ropes.Write(names.items[i]); Out.Char(09X); Ropes.Write(kinds.items[i]);
    Out.Char(09X); Ropes.Write(decls.items[i]); Out.Ln
  END;
  Ropes.AppendPiece(names, Ropes.FromString("NoSuchName"));
  FOR i := 0 TO names.n - 1 DO
    Out.String("DECL "); Ropes.Write(names.items[i]); Out.Char(09X);
    d := PlsPoc.DeclarationInInterface(text, names.items[i]);
    IF d = NIL THEN Out.String("None") ELSE Ropes.Write(d) END;
    Out.Char(09X);
    IF PlsPoc.DeclarationPosition(text, names.items[i], line, col) THEN
      Out.Int(line, 0); Out.Char(" "); Out.Int(col, 0)
    ELSE Out.String("None")
    END;
    Out.Ln
  END;
  Out.String("SUMMARY"); Out.Ln;
  Ropes.Write(PlsPoc.SummarizeInterface(text)); Out.Ln;
  Out.String("END-SUMMARY"); Out.Ln
END Dump;

PROCEDURE Files;
VAR i: INTEGER; name: ARRAY 4096 OF CHAR; text: Rope;
BEGIN
  FOR i := 1 TO Args.argc - 1 DO
    Args.Get(i, name);
    Out.String("FILE "); Out.String(name); Out.Ln;
    IF PlsFiles.Read(Ropes.FromString(name), text) THEN Dump(text)
    ELSE Out.String("cannot read"); Out.Ln
    END
  END
END Files;

PROCEDURE Short;
VAR text: Rope; line, col: LONGINT;
BEGIN
  text := S("MODULE M;~  CONST~    max* = 10;~  TYPE~    T* = RECORD x*: INTEGER END;~  PROCEDURE (t: T) Do*(n: INTEGER);~  PROCEDURE P*(x: INTEGER): INTEGER;~END M.~");
  Eq(PlsPoc.CountInterface(text), "1 constant, 1 type, 2 procedures", "count");
  Eq(PlsPoc.SummarizeInterface(text),
    "MODULE M;  (* 1 constant, 1 type, 2 procedures *)~  CONST~    max* = 10;~  TYPE~    T* = RECORD x*: INTEGER END;~  PROCEDURE (t: T) Do*(n: INTEGER);~  PROCEDURE P*(x: INTEGER): INTEGER;~END M.",
    "a short interface is shown whole");
  Eq(PlsPoc.DeclarationInInterface(text, Ropes.FromString("max")), "CONST max* = 10;", "a constant");
  Eq(PlsPoc.DeclarationInInterface(text, Ropes.FromString("Do")), "PROCEDURE (t: T) Do*(n: INTEGER);",
    "a type-bound procedure");
  Check.Check(PlsPoc.DeclarationPosition(text, Ropes.FromString("P"), line, col) & (line = 6) & (col = 12),
    "the position of P");
  Check.Check(PlsPoc.DeclarationInInterface(text, Ropes.FromString("Q")) = NIL, "no Q");
  Check.Summary
END Short;

BEGIN
  IF Args.argc > 1 THEN Files ELSE Short END
END InterfaceTest.
