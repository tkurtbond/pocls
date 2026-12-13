MODULE SymbolsTest; (* PlsSymbols: tests/test_internals.py's InnerDeclarations *)

(* Ported from tests/test_internals.py at 8b9110c: InnerDeclarations. *)

IMPORT Ropes, PlsIndex, PlsSymbols, PlsScanner, Check;

PROCEDURE Field(at, name: ARRAY OF CHAR; col: LONGINT; span: PlsIndex.Span): PlsIndex.Decl;
VAR d: PlsIndex.Decl;
BEGIN
  NEW(d); d.at := PlsIndex.Key(1, col); d.span := span;
  COPY("field", d.kind); d.name := Ropes.FromString(name); d.mark := ".";
  d.scope := PlsIndex.none; d.record := Ropes.FromString("T"); d.hasEnd := FALSE;
  d.overrides := PlsIndex.none;
  RETURN d
END Field;

PROCEDURE NoSpan;
(* A declaration whose name the scanner did not find is left out. *)
VAR ix: PlsIndex.Index; r: PlsSymbols.Inners;
BEGIN
  NEW(ix); ix.text := Ropes.FromString(""); ix.module := Ropes.FromString("M");
  NEW(ix.decls, 2); ix.nd := 2;
  ix.decls[0] := Field("", "f", 1, PlsIndex.NewSpan(0, 5, 6));
  ix.decls[1] := Field("", "g", 9, NIL);
  PlsSymbols.InnerDeclarations(ix, Ropes.FromString("M"), r);
  Check.Check((r.n = 1) & Ropes.EqualString(r.i[0].decl.name, "f")
              & (r.i[0].kind = PlsScanner.fieldKind) & Ropes.EqualString(r.i[0].container, "M"),
              "inner declarations: no span")
END NoSpan;

BEGIN
  NoSpan;
  Check.Summary
END SymbolsTest.
