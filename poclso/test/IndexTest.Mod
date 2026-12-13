MODULE IndexTest; (* PlsIndex: tests/test_index.py *)

(* Ported from tests/test_index.py at 8b9110c, with its fixtures: what
   poc printed for Peaseblossom's test/conformance/poc-index/Index.mod
   and Members.mod. Targets are compared as strings, "ext M name" or
   "local path line col", and occurrences as "line.start" with "!" for
   a declaration. *)

IMPORT Out, Ropes, PlsIndex, PlsPositions, Check;

TYPE Rope = Ropes.Rope;

VAR ix: PlsIndex.Index; lines: Ropes.Pieces;

PROCEDURE L(VAR b: Ropes.Builder; s: ARRAY OF CHAR);
BEGIN Ropes.PutString(b, s); Ropes.PutChar(b, 0AX)
END L;

PROCEDURE Source(): Rope;
VAR b: Ropes.Builder;
BEGIN
  Ropes.StartBuilder(b);
  L(b, 'MODULE Index;');
  L(b, '  IMPORT L := Lib, SYSTEM;');
  L(b, '  CONST Max* = 10;');
  L(b, '  TYPE');
  L(b, '    Shape* = POINTER TO ShapeDesc;');
  L(b, '    ShapeDesc* = RECORD x-: INTEGER END;');
  L(b, '    Circle = POINTER TO CircleDesc;');
  L(b, '    CircleDesc = RECORD (ShapeDesc) r: INTEGER END;');
  L(b, '  VAR total-: INTEGER; s: Shape; n: L.Node;');
  L(b, '');
  L(b, '  PROCEDURE ^ Later(k: INTEGER);');
  L(b, '  PROCEDURE ^ (sh: Shape) Area*(): INTEGER;');
  L(b, '');
  L(b, '  PROCEDURE (sh: Shape) Area*(): INTEGER;');
  L(b, '  BEGIN RETURN 0');
  L(b, '  END Area;');
  L(b, '');
  L(b, '  PROCEDURE Twice(n: INTEGER; VAR out: INTEGER);');
  L(b, '    VAR k: INTEGER;');
  L(b, '    PROCEDURE Inner(): INTEGER;');
  L(b, '    BEGIN RETURN n');
  L(b, '    END Inner;');
  L(b, '  BEGIN');
  L(b, '    k := Inner(); out := 2 * k + Max');
  L(b, '  END Twice;');
  L(b, '');
  L(b, '  PROCEDURE Show(sh: Shape): INTEGER;');
  L(b, '  BEGIN');
  L(b, '    WITH sh: Circle DO RETURN sh.r');
  L(b, '    ELSE RETURN sh.x');
  L(b, '    END');
  L(b, '  END Show;');
  L(b, '');
  L(b, '  PROCEDURE Later(k: INTEGER);');
  L(b, '  BEGIN total := k + L.count');
  L(b, '  END Later;');
  L(b, '');
  L(b, 'BEGIN');
  L(b, '  Twice(total, total); Later(Show(s)); L.Add(n);');
  L(b, '  IF SYSTEM.ADR(total) # 0 THEN INC(total) END');
  L(b, 'END Index.');
  RETURN Ropes.Built(b)
END Source;

PROCEDURE Output(): Rope;
VAR b: Ropes.Builder;
BEGIN
  Ropes.StartBuilder(b);
  L(b, 'poc-index 1');
  L(b, 'decl 2 10 module L . - Lib');
  L(b, 'decl 2 20 module SYSTEM . - SYSTEM');
  L(b, 'decl 3 9 const Max * -');
  L(b, 'decl 5 5 type Shape * -');
  L(b, 'use 5 25 ShapeDesc @6:5');
  L(b, 'decl 6 5 type ShapeDesc * -');
  L(b, 'decl 6 25 field x - - ShapeDesc');
  L(b, 'decl 7 5 type Circle . -');
  L(b, 'use 7 25 CircleDesc @8:5');
  L(b, 'decl 8 5 type CircleDesc . -');
  L(b, 'use 8 18 ShapeDesc @6:5');
  L(b, 'decl 8 37 field r . - CircleDesc');
  L(b, 'decl 9 7 var total - -');
  L(b, 'decl 9 24 var s . -');
  L(b, 'use 9 27 Shape @5:5');
  L(b, 'decl 9 34 var n . -');
  L(b, 'use 9 37 L.Node Lib.Node');
  L(b, 'use 11 15 Later @34:13');
  L(b, 'use 12 15 Shape @5:5');
  L(b, 'use 12 27 Area @14:25');
  L(b, 'decl 14 13 param sh . @14:25');
  L(b, 'use 14 13 Shape @5:5');
  L(b, 'decl 14 25 method Area * - ShapeDesc');
  L(b, 'decl 18 13 proc Twice . -');
  L(b, 'decl 18 19 param n . @18:13');
  L(b, 'decl 18 35 param out . @18:13');
  L(b, 'decl 19 9 var k . @18:13');
  L(b, 'decl 20 15 proc Inner . @18:13');
  L(b, 'use 21 18 n @18:19');
  L(b, 'use 24 5 k @19:9');
  L(b, 'use 24 10 Inner @20:15');
  L(b, 'use 24 19 out @18:35');
  L(b, 'use 24 30 k @19:9');
  L(b, 'use 24 34 Max @3:9');
  L(b, 'decl 27 13 proc Show . -');
  L(b, 'decl 27 18 param sh . @27:13');
  L(b, 'use 27 22 Shape @5:5');
  L(b, 'use 29 5 sh @27:18');
  L(b, 'use 29 5 Circle @7:5');
  L(b, 'use 29 31 sh @27:18');
  L(b, 'use 29 33 r @8:37');
  L(b, 'use 30 17 sh @27:18');
  L(b, 'use 30 19 x @6:25');
  L(b, 'decl 34 13 proc Later . -');
  L(b, 'decl 34 19 param k . @34:13');
  L(b, 'use 35 9 total @9:7');
  L(b, 'use 35 18 k @34:19');
  L(b, 'use 35 22 L.count Lib.count');
  L(b, 'use 39 3 Twice @18:13');
  L(b, 'use 39 9 total @9:7');
  L(b, 'use 39 16 total @9:7');
  L(b, 'use 39 24 Later @34:13');
  L(b, 'use 39 30 Show @27:13');
  L(b, 'use 39 35 s @9:24');
  L(b, 'use 39 40 L.Add Lib.Add');
  L(b, 'use 39 46 n @9:34');
  L(b, 'use 40 6 SYSTEM.ADR SYSTEM.ADR');
  L(b, 'use 40 17 total @9:7');
  L(b, 'use 40 37 total @9:7');
  L(b, 'range 14 25 16 3');
  L(b, 'range 18 13 25 3');
  L(b, 'range 20 15 22 5');
  L(b, 'range 27 13 32 3');
  L(b, 'range 34 13 36 3');
  RETURN Ropes.Built(b)
END Output;

PROCEDURE Members(): Rope;
VAR b: Ropes.Builder;
BEGIN
  Ropes.StartBuilder(b);
  L(b, 'MODULE Members;');
  L(b, '  IMPORT Lib;');
  L(b, '  TYPE');
  L(b, '    Node = POINTER TO NodeDesc;');
  L(b, '    NodeDesc = RECORD (Lib.NodeDesc) next: Node; pos: RECORD x, y: INTEGER END END;');
  L(b, '    List* = POINTER TO RECORD head-: Node END;');
  L(b, '    Pt = RECORD x, y: INTEGER END;');
  L(b, '  CONST origin = Pt{x := 0, y := 1};');
  L(b, '  VAR n: Node; l: List; v: Lib.Node; p: Pt;');
  L(b, '');
  L(b, '  PROCEDURE ^ (m: Node) Size(): INTEGER;');
  L(b, '');
  L(b, '  PROCEDURE (m: Node) Size(): INTEGER;');
  L(b, '  BEGIN');
  L(b, '    IF m.next = NIL THEN RETURN 1 ELSE RETURN 1 + m.next.Size() END');
  L(b, '  END Size;');
  L(b, '');
  L(b, '  PROCEDURE (m: Node) Show*;');
  L(b, '  BEGIN m.Show^; m.pos.x := m.value');
  L(b, '  END Show;');
  L(b, '');
  L(b, '  PROCEDURE Local;');
  L(b, '    TYPE R = RECORD a: INTEGER END;');
  L(b, '    VAR r: R;');
  L(b, '  BEGIN r.a := 1');
  L(b, '  END Local;');
  L(b, '');
  L(b, '  PROCEDURE Leaves;');
  L(b, '    TYPE Leaf = POINTER TO RECORD (NodeDesc) END;');
  L(b, '    PROCEDURE (m: Leaf) Size(): INTEGER;');
  L(b, '    BEGIN RETURN 0');
  L(b, '    END Size;');
  L(b, '    PROCEDURE (m: Leaf) Show*;');
  L(b, '    END Show;');
  L(b, '  END Leaves;');
  L(b, '');
  L(b, 'BEGIN');
  L(b, '  NEW(n); n.value := n.Size(); l.head := n; v.Show; Lib.global.f := 2; p := origin');
  L(b, 'END Members.');
  RETURN Ropes.Built(b)
END Members;

PROCEDURE MembersOutput(): Rope;
VAR b: Ropes.Builder;
BEGIN
  Ropes.StartBuilder(b);
  L(b, 'poc-index 2');
  L(b, 'decl 2 10 module Lib . - Lib');
  L(b, 'decl 4 5 type Node . -');
  L(b, 'use 4 23 NodeDesc @5:5');
  L(b, 'decl 5 5 type NodeDesc . -');
  L(b, 'use 5 16 Lib.NodeDesc Lib.NodeDesc');
  L(b, 'decl 5 38 field next . - NodeDesc');
  L(b, 'use 5 44 Node @4:5');
  L(b, 'decl 5 50 field pos . - NodeDesc');
  L(b, 'decl 5 62 field x . - NodeDesc.pos');
  L(b, 'decl 5 65 field y . - NodeDesc.pos');
  L(b, 'decl 6 5 type List * -');
  L(b, 'decl 6 31 field head - - List.base');
  L(b, 'use 6 38 Node @4:5');
  L(b, 'decl 7 5 type Pt . -');
  L(b, 'decl 7 17 field x . - Pt');
  L(b, 'decl 7 20 field y . - Pt');
  L(b, 'decl 8 9 const origin . -');
  L(b, 'use 8 18 Pt @7:5');
  L(b, 'use 8 21 x @7:17');
  L(b, 'use 8 29 y @7:20');
  L(b, 'decl 9 7 var n . -');
  L(b, 'use 9 10 Node @4:5');
  L(b, 'decl 9 16 var l . -');
  L(b, 'use 9 19 List @6:5');
  L(b, 'decl 9 25 var v . -');
  L(b, 'use 9 28 Lib.Node Lib.Node');
  L(b, 'decl 9 38 var p . -');
  L(b, 'use 9 41 Pt @7:5');
  L(b, 'use 11 15 Node @4:5');
  L(b, 'use 11 25 Size @13:23');
  L(b, 'decl 13 13 param m . @13:23');
  L(b, 'use 13 13 Node @4:5');
  L(b, 'decl 13 23 method Size . - NodeDesc');
  L(b, 'use 15 8 m @13:13');
  L(b, 'use 15 9 next @5:38');
  L(b, 'use 15 51 m @13:13');
  L(b, 'use 15 52 next @5:38');
  L(b, 'use 15 57 Size @13:23');
  L(b, 'decl 18 13 param m . @18:23');
  L(b, 'use 18 13 Node @4:5');
  L(b, 'decl 18 23 method Show * - NodeDesc overrides Lib.NodeDesc.Show');
  L(b, 'use 19 9 m @18:13');
  L(b, 'use 19 10 Show Lib.NodeDesc.Show');
  L(b, 'use 19 18 m @18:13');
  L(b, 'use 19 19 pos @5:50');
  L(b, 'use 19 23 x @5:62');
  L(b, 'use 19 29 m @18:13');
  L(b, 'use 19 30 value Lib.NodeDesc.value');
  L(b, 'decl 22 13 proc Local . -');
  L(b, 'decl 23 10 type R . @22:13');
  L(b, 'decl 23 21 field a . @22:13 -');
  L(b, 'decl 24 9 var r . @22:13');
  L(b, 'use 24 12 R @23:10');
  L(b, 'use 25 9 r @24:9');
  L(b, 'use 25 10 a @23:21');
  L(b, 'decl 28 13 proc Leaves . -');
  L(b, 'decl 29 10 type Leaf . @28:13');
  L(b, 'use 29 28 NodeDesc @5:5');
  L(b, 'decl 30 15 param m . @30:25');
  L(b, 'use 30 15 Leaf @29:10');
  L(b, 'decl 30 25 method Size . - - overrides @13:23');
  L(b, 'decl 33 15 param m . @33:25');
  L(b, 'use 33 15 Leaf @29:10');
  L(b, 'decl 33 25 method Show * - - overrides @18:23');
  L(b, 'use 38 7 n @9:7');
  L(b, 'use 38 11 n @9:7');
  L(b, 'use 38 12 value Lib.NodeDesc.value');
  L(b, 'use 38 22 n @9:7');
  L(b, 'use 38 23 Size @13:23');
  L(b, 'use 38 32 l @9:16');
  L(b, 'use 38 33 head @6:31');
  L(b, 'use 38 42 n @9:7');
  L(b, 'use 38 45 v @9:25');
  L(b, 'use 38 46 Show Lib.NodeDesc.Show');
  L(b, 'use 38 53 Lib.global Lib.global');
  L(b, 'use 38 72 p @9:38');
  L(b, 'use 38 77 origin @8:9');
  L(b, 'range 1 1 39 1');
  L(b, 'range 13 23 16 3');
  L(b, 'range 18 23 20 3');
  L(b, 'range 22 13 26 3');
  L(b, 'range 28 13 35 3');
  L(b, 'range 30 25 32 5');
  L(b, 'range 33 25 34 5');
  L(b, 'range 5 5 5 80');
  L(b, 'range 5 50 5 76');
  L(b, 'range 6 5 6 43');
  L(b, 'range 7 5 7 31');
  L(b, 'range 23 10 23 32');
  L(b, 'range 29 10 29 46');
  RETURN Ropes.Built(b)
END MembersOutput;

PROCEDURE S(s: ARRAY OF CHAR): Rope;
BEGIN RETURN Ropes.FromString(s)
END S;

PROCEDURE Show(r: Rope);
VAR buf: ARRAY 4096 OF CHAR;
BEGIN
  IF r = NIL THEN Out.String("NIL")
  ELSE Ropes.ToString(r, buf); Out.Char('"'); Out.String(buf); Out.Char('"')
  END
END Show;

PROCEDURE Eq(got: Rope; want, label: ARRAY OF CHAR);
VAR ok: BOOLEAN;
BEGIN
  ok := (got # NIL) & Ropes.EqualString(got, want);
  Check.Check(ok, label);
  IF ~ok THEN
    Out.String("  got:  "); Show(got); Out.Ln;
    Out.String("  want: "); Out.String(want); Out.Ln
  END
END Eq;

PROCEDURE Text(s: PlsIndex.Span): Rope;
BEGIN
  IF s = NIL THEN RETURN S("<no span>") END;
  RETURN Ropes.Substring(lines[s.line], s.start, s.end - s.start)
END Text;

PROCEDURE Lines(s: ARRAY OF CHAR): Rope;
(* s with "|" a newline *)
VAR b: Ropes.Builder; i: LONGINT;
BEGIN
  Ropes.StartBuilder(b); i := 0;
  WHILE (i < LEN(s)) & (s[i] # 0X) DO
    IF s[i] = "|" THEN Ropes.PutChar(b, 0AX) ELSE Ropes.PutChar(b, s[i]) END;
    INC(i)
  END;
  RETURN Ropes.Built(b)
END Lines;

PROCEDURE D(line, column: LONGINT): PlsIndex.Decl;
BEGIN RETURN PlsIndex.DeclAt(ix, PlsIndex.Key(line, column))
END D;

PROCEDURE KeyText(key: LONGINT): Rope;
BEGIN
  IF key = PlsIndex.none THEN RETURN S("None") END;
  RETURN Ropes.Cat(Ropes.AppendChar(Ropes.FromInt(PlsIndex.LineOf(key)), ":"),
                   Ropes.FromInt(PlsIndex.ColumnOf(key)))
END KeyText;

PROCEDURE TargetText(VAR t: PlsIndex.Target): Rope;
VAR b: Ropes.Builder;
BEGIN
  Ropes.StartBuilder(b);
  IF t.kind = PlsIndex.ext THEN
    Ropes.PutString(b, "ext "); Ropes.PutRope(b, t.module); Ropes.PutChar(b, " "); Ropes.PutRope(b, t.name)
  ELSIF t.kind = PlsIndex.local THEN
    Ropes.PutString(b, "local "); Ropes.PutRope(b, t.path); Ropes.PutChar(b, " ");
    Ropes.PutRope(b, KeyText(t.at))
  ELSE Ropes.PutString(b, "None")
  END;
  RETURN Ropes.Built(b)
END TargetText;

PROCEDURE TargetOf(e: PlsIndex.Entry): Rope;
VAR t: PlsIndex.Target;
BEGIN
  IF ~PlsIndex.TargetOf(ix, e, t) THEN RETURN S("None") END;
  RETURN TargetText(t)
END TargetOf;

PROCEDURE OccurrencesOf(VAR t: PlsIndex.Target; decls: BOOLEAN): Rope;
VAR o: PlsIndex.Occurrences; b: Ropes.Builder; i: LONGINT;
BEGIN
  PlsIndex.OccurrencesOf(ix, t, TRUE, o);
  Ropes.StartBuilder(b);
  FOR i := 0 TO o.n - 1 DO
    IF i > 0 THEN Ropes.PutChar(b, " ") END;
    Ropes.PutRope(b, Ropes.FromInt(o.o[i].span.line)); Ropes.PutChar(b, ".");
    Ropes.PutRope(b, Ropes.FromInt(o.o[i].span.start));
    IF decls & o.o[i].isDecl THEN Ropes.PutChar(b, "!") END
  END;
  RETURN Ropes.Built(b)
END OccurrencesOf;

PROCEDURE Ext(module, name: ARRAY OF CHAR; VAR t: PlsIndex.Target);
BEGIN PlsIndex.Ext(S(module), S(name), t)
END Ext;

PROCEDURE UseNamed(text: ARRAY OF CHAR; n: LONGINT): PlsIndex.Use;
(* the nth use written text *)
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO ix.nu - 1 DO
    IF Ropes.EqualString(ix.uses[i].text, text) THEN
      IF n = 0 THEN RETURN ix.uses[i] END;
      DEC(n)
    END
  END;
  RETURN NIL
END UseNamed;

PROCEDURE NamesFound(label: ARRAY OF CHAR);
VAR i: LONGINT; ok: BOOLEAN;
BEGIN
  ok := TRUE;
  FOR i := 0 TO ix.nd - 1 DO
    IF ~Ropes.Equal(Text(ix.decls[i].span), ix.decls[i].name) THEN
      ok := FALSE; Out.String("  decl "); Show(ix.decls[i].name); Out.Ln
    END
  END;
  FOR i := 0 TO ix.nu - 1 DO
    IF ~Ropes.Equal(Text(ix.uses[i].span), PlsIndex.NameOf(ix.uses[i])) THEN
      ok := FALSE; Out.String("  use "); Show(ix.uses[i].text); Out.Ln
    END
  END;
  Check.Check(ok, label)
END NamesFound;

PROCEDURE ReadingTests;
VAR d: PlsIndex.Decl; u: PlsIndex.Use; t: PlsIndex.Target; e: PlsIndex.Entry; r: Rope;
BEGIN
  ix := PlsIndex.Parse(Output(), Source(), S("/p/Index.mod"));
  lines := PlsPositions.SplitLines(Source());
  NamesFound("names_found");
  (* a receiver's "(" and a WITH guard's WITH come before their names *)
  d := D(14, 13);
  Check.Check((d.kind = "param") & (d.span.line = 13) & (d.span.start = 13), "names_found receiver");
  u := UseNamed("Circle", 0);
  Check.Check((u.at = PlsIndex.Key(29, 5)) & (u.span.start = 13), "names_found guard");
  u := UseNamed("L.Node", 0); Eq(Text(u.qualifier), "L", "names_found qualifier");

  d := D(14, 25);
  Check.Check((d.kind = "method") & Ropes.EqualString(d.record, "ShapeDesc")
    & Ropes.EqualString(d.name, "Area") & (d.mark = "*"), "declarations method");
  d := D(6, 25);
  Check.Check((d.kind = "field") & Ropes.EqualString(d.record, "ShapeDesc")
    & Ropes.EqualString(d.name, "x") & (d.mark = "-") & (d.scope = PlsIndex.none), "declarations field");
  d := D(14, 25);
  Check.Check(d.hasEnd & (d.endLine = 15) & (d.endCol = 2), "declarations end");
  d := D(2, 10);
  Check.Check((d.kind = "module") & Ropes.EqualString(d.name, "L") & Ropes.EqualString(d.module, "Lib"),
    "declarations module");
  d := D(19, 9); Eq(KeyText(d.scope), "18:13", "declarations scope");

  Eq(TargetOf(PlsIndex.EntryAt(ix, 23, 4)), "local /p/Index.mod 19:9", "targets local");
  Eq(TargetOf(PlsIndex.EntryAt(ix, 34, 9)), "ext Index total", "targets ext");
  Eq(TargetOf(PlsIndex.EntryAt(ix, 8, 39)), "ext Lib Node", "targets imported");
  Check.Check(PlsIndex.EntryAt(ix, 8, 37) = NIL, "targets qualifier");
  Ext("Index", "total", t);
  Eq(OccurrencesOf(t, TRUE), "8.6! 34.8 38.8 38.15 39.16 39.36", "targets occurrences");
  Ext("Lib", "Node", t);
  Check.Check(PlsIndex.Declaration(ix, t) = NIL, "targets no declaration");

  Check.Check(PlsIndex.IsForward(ix, UseNamed("Later", 0)) & ~PlsIndex.IsForward(ix, UseNamed("Later", 1)),
    "forward");
  Check.Check(PlsIndex.IsForward(ix, UseNamed("Area", 0)) & (UseNamed("Area", 1) = NIL), "forward method");

  (* sh.x: the use is at the ".", the name after it *)
  e := PlsIndex.EntryAt(ix, 29, 19);
  Check.Check((e.at = PlsIndex.Key(30, 19)) & Ropes.EqualString(e(PlsIndex.Use).text, "x")
    & (e.span.start = 19), "members use");
  Eq(TargetOf(e), "ext Index ShapeDesc.x", "members target");
  IF PlsIndex.TargetOf(ix, e, t) THEN END;
  Check.Check(PlsIndex.Declaration(ix, t) = D(6, 25), "members declaration");
  Eq(OccurrencesOf(t, TRUE), "5.24! 29.19", "members occurrences");
  Eq(TargetOf(PlsIndex.EntryAt(ix, 28, 33)), "ext Index CircleDesc.r", "members r");
  (* the receiver's type, in the forward declaration and the body *)
  Ext("Index", "Shape", t);
  r := OccurrencesOf(t, FALSE);
  Check.Check((Ropes.Find(r, "11.19", 0) >= 0) & (Ropes.Find(r, "13.17", 0) >= 0), "members receiver");

  Check.Check(PlsIndex.Parse(S(""), Source(), S("")) = NIL, "no_index");
  Check.Check(PlsIndex.Parse(S("decl 1 1 var a . -"), Source(), S("")) = NIL, "no_index no version");

  ix := PlsIndex.Parse(Lines("poc-index 1|something new 1 2|decl x y|decl 3 9 const Max * -|"), Source(), S(""));
  Check.Check((ix.nd = 1) & (ix.decls[0].at = PlsIndex.Key(3, 9)) & (ix.decls[0].span.start = 8),
    "unknown_lines");
  (* a name not where poc said, as in a text other than the one checked,
     gets no place *)
  ix := PlsIndex.Parse(Lines("poc-index 1|decl 3 9 const Nowhere * -|"), Source(), S(""));
  d := D(3, 9); Check.Check(d.span = NIL, "moved_text")
END ReadingTests;

PROCEDURE MembersTests;
VAR d, size, show, leafSize, leafShow: PlsIndex.Decl; t: PlsIndex.Target; i: LONGINT; ok: BOOLEAN;
    family: PlsIndex.DeclList; old: PlsIndex.Index; o: Rope;
BEGIN
  ix := PlsIndex.Parse(MembersOutput(), Members(), S("/p/Members.mod"));
  lines := PlsPositions.SplitLines(Members());
  NamesFound("members names_found");

  ok := TRUE;
  FOR i := 0 TO ix.nu - 1 DO
    IF Ropes.EqualString(ix.uses[i].text, "value") & ~Ropes.EqualString(TargetOf(ix.uses[i]), "ext Lib NodeDesc.value") THEN
      ok := FALSE
    END
  END;
  Check.Check(ok & (UseNamed("value", 1) # NIL), "imported_members");
  (* m.Show^ calls the base type's Show *)
  Eq(TargetOf(PlsIndex.EntryAt(ix, 18, 12)), "ext Lib NodeDesc.Show", "imported_members super");
  Ext("Lib", "NodeDesc.Show", t);
  Check.Check(PlsIndex.Declaration(ix, t) = NIL, "imported_members no declaration");

  Eq(TargetOf(D(6, 31)), "ext Members List.base.head", "record_paths base");
  Eq(TargetOf(D(5, 62)), "ext Members NodeDesc.pos.x", "record_paths field");
  (* the literal's x is Pt's, not pos's *)
  Eq(TargetOf(PlsIndex.EntryAt(ix, 7, 20)), "ext Members Pt.x", "record_paths literal");
  (* a procedure's own record: no path, local to this module *)
  d := D(23, 21);
  Check.Check(d.record = NIL, "record_paths local record");
  Eq(TargetOf(d), "local /p/Members.mod 23:21", "record_paths local");
  IF PlsIndex.TargetOf(ix, d, t) THEN END;
  Eq(OccurrencesOf(t, FALSE), "22.20 24.10", "record_paths local occurrences");

  size := D(13, 23);
  Eq(TargetOf(size), "ext Members NodeDesc.Size", "methods");
  IF PlsIndex.TargetOf(ix, size, t) THEN END;
  Eq(OccurrencesOf(t, TRUE), "10.24 12.22! 14.57 15.6 37.23", "methods occurrences");

  Check.Check(ix.format = 2, "overrides format");
  show := D(18, 23); leafSize := D(30, 25); leafShow := D(33, 25);
  Check.Check((size.overrides = PlsIndex.none) & (size.overridesExternal = NIL), "overrides none");
  Check.Check((show.overrides = PlsIndex.none) & Ropes.EqualString(show.overridesExternal, "Lib.NodeDesc.Show"),
    "overrides external");
  Check.Check((leafSize.overrides = size.at) & (leafShow.overrides = show.at), "overrides local");
  PlsIndex.OverrideFamily(ix, size, family);
  Check.Check((family.n = 2) & (family.d[0] = size) & (family.d[1] = leafSize), "override_family");
  PlsIndex.OverrideFamily(ix, leafSize, family);
  Check.Check((family.n = 2) & (family.d[0] = size) & (family.d[1] = leafSize), "override_family up");
  PlsIndex.OverrideFamily(ix, leafShow, family);
  Check.Check((family.n = 2) & (family.d[0] = show) & (family.d[1] = leafShow), "override_family show");
  (* format 1 does not say: a method there overrides nothing *)
  o := MembersOutput();
  old := PlsIndex.Parse(Ropes.Replace(o, Ropes.Find(o, "poc-index 2", 0), 11, S("poc-index 1")), Members(), S(""));
  Check.Check(old.format = 1, "overrides format 1")
END MembersTests;

BEGIN
  ReadingTests; MembersTests;
  Check.Summary
END IndexTest.
