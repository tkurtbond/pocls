MODULE MembersTest; (* PlsMembers: tests/test_members.py *)

(* Ported from tests/test_members.py at 8b9110c, with its expected
   values. Texts are written with "~" for a newline, since Oberon's
   strings have no escapes; a list of member names is compared as its
   sorted names joined by ",", NIL when there is no record.
   test_designator is OutlineTest's. *)

IMPORT Out, Ropes, PlsScanner, PlsMembers, Check;

TYPE
  Rope = Ropes.Rope;
  Resolver = POINTER TO RECORD (PlsMembers.ResolverDesc) shapes: PlsMembers.Context END;

VAR shapes, fill: Rope; r: Resolver; here: PlsMembers.Context;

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

PROCEDURE (r: Resolver) Load*(module: Rope): PlsMembers.Context;
BEGIN
  IF Ropes.EqualString(module, "Shapes") THEN RETURN r.shapes END;
  RETURN NIL
END Load;

PROCEDURE Less(a, b: Rope): BOOLEAN;
BEGIN RETURN Ropes.Compare(a, b) < 0
END Less;

PROCEDURE Names(record: PlsMembers.Type): Rope;
(* sorted(m.name for m in resolver.members(record)), or NIL *)
VAR ms: PlsMembers.Members; m: PlsMembers.Member; l: Ropes.PieceList;
BEGIN
  IF record = NIL THEN RETURN Ropes.FromString("None") END;
  r.GetMembers(record, ms); m := ms.first;
  Ropes.ClearList(l);
  WHILE m # NIL DO Ropes.AppendPiece(l, m.name); m := m.next END;
  Ropes.SortList(l, Less);
  RETURN Ropes.JoinList(l, ",")
END Names;

PROCEDURE Show(x: Rope);
VAR buf: ARRAY 1024 OF CHAR;
BEGIN Ropes.ToString(x, buf); Out.String(buf)
END Show;

PROCEDURE Eq(got: Rope; want, label: ARRAY OF CHAR);
BEGIN
  Check.Check(Ropes.EqualString(got, want), label);
  IF ~Ropes.EqualString(got, want) THEN
    Out.String("  got:  "); Show(got); Out.Ln;
    Out.String("  want: "); Out.String(want); Out.Ln
  END
END Eq;

PROCEDURE MembersAt(prefix: ARRAY OF CHAR; line, col: LONGINT): Rope;
(* members_of(prefix, pos) *)
VAR d: PlsScanner.Designator; pos: PlsScanner.Pos;
BEGIN
  IF ~PlsScanner.DesignatorOf(PlsScanner.Tokenize(S(prefix)), d) THEN RETURN Ropes.FromString("None") END;
  pos.line := line; pos.col := col;
  RETURN Names(r.Record(r.DesignatorType(d, d.n, here, pos)))
END MembersAt;

PROCEDURE MembersOf(prefix: ARRAY OF CHAR): Rope;
BEGIN RETURN MembersAt(prefix, 15, 0)
END MembersOf;

PROCEDURE TestMembers;
CONST b = "Area,Draw,inner,w,x,y"; list = "Len,box,next"; shape = "Draw,x,y";
BEGIN
  here := PlsMembers.NewContext(Ropes.FromString("Fill"), fill, TRUE);
  Eq(MembersOf("b."), b, "b.");
  Eq(MembersOf("b.inner."), "a,b", "b.inner.");
  Eq(MembersOf("g[1, 2]."), b, "g[1, 2].");
  Eq(MembersOf("rows[1][2]."), b, "rows[1][2].");
  Eq(MembersOf("rows[1, 2]."), b, "rows[1, 2].");
  Eq(MembersOf("g[1]."), "None", "g[1]. is still an array");
  Eq(MembersOf("l.next.next^."), list, "l.next.next^.");
  Eq(MembersOf("l.box."), b, "l.box.");
  Eq(MembersOf("p[0]."), b, "p[0].");
  Eq(MembersOf("s."), shape, "s.");
  Eq(MembersOf("s(Box)."), b, "s(Box).");
  Eq(MembersOf("S.origin."), shape, "S.origin.");
  Eq(MembersOf("q."), list, "a parameter");
  Eq(MembersOf("r."), shape, "an imported type's parameter");
  Eq(MembersOf("local."), b, "a local");
  Eq(MembersAt("local.", 10, 0), "None", "a local outside P");
  Eq(MembersOf("b.w."), "None", "an INTEGER");
  Eq(MembersOf("nothing."), "None", "nothing")
END TestMembers;

PROCEDURE TestWith;
(* In a WITH clause a variable has the clause's type. *)
VAR text: Rope; d: PlsScanner.Designator;

  PROCEDURE At(line: LONGINT): Rope;
  VAR p: Ropes.Pieces; pos: PlsScanner.Pos; nl: ARRAY 2 OF CHAR;
  BEGIN
    nl[0] := 0AX; nl[1] := 0X; p := Ropes.SplitArray(text, nl);
    pos.line := line; pos.col := Ropes.RFind(p[line], "s.", Ropes.Length(p[line])) + 2;
    RETURN Names(r.Record(r.DesignatorType(d, 1, here, pos)))
  END At;

BEGIN
  text := S("MODULE W;~IMPORT S := Shapes;~TYPE B = POINTER TO RECORD (S.ShapeDesc) w: INTEGER END;~PROCEDURE P(s: S.Shape);~BEGIN~  WITH s: S.Shape DO s.~  | s: B DO s.~  END; s.~END P;~END W.~");
  here := PlsMembers.NewContext(Ropes.FromString("W"), text, TRUE);
  NEW(d.s, 1); d.n := 1; d.s[0].kind := PlsScanner.selName; d.s[0].name := Ropes.FromString("s");
  Eq(At(5), "Draw,x,y", "WITH s: S.Shape");
  Eq(At(6), "Draw,w,x,y", "| s: B");
  Eq(At(7), "Draw,x,y", "after the WITH")
END TestWith;

PROCEDURE TestCycle;
VAR d: PlsScanner.Designator; pos: PlsScanner.Pos; saved: PlsMembers.Context;
BEGIN
  here := PlsMembers.NewContext(Ropes.FromString("C"),
    S("MODULE C;~TYPE A = B; B = A;~  R = POINTER TO RD; RD = RECORD (R) f: INTEGER END;~VAR a: A; r: R;~END C.~"), TRUE);
  saved := r.shapes; r.shapes := NIL;
  NEW(d.s, 1); d.n := 1; d.s[0].kind := PlsScanner.selName;
  pos.line := 4; pos.col := 0;
  d.s[0].name := Ropes.FromString("a");
  Check.Check(r.Record(r.DesignatorType(d, 1, here, pos)) = NIL, "A = B; B = A");
  d.s[0].name := Ropes.FromString("r");
  Eq(Names(r.Record(r.DesignatorType(d, 1, here, pos))), "f", "a record its own base");
  r.shapes := saved
END TestCycle;

BEGIN
  shapes := S("MODULE Shapes;~  TYPE~    Shape* = POINTER TO ShapeDesc;~    ShapeDesc* = RECORD x*: INTEGER; y-: INTEGER END;~  VAR~    origin*: ShapeDesc;~  PROCEDURE (self: Shape) Draw*(): INTEGER;~END Shapes.~");
  fill := S("MODULE Fill;~IMPORT S := Shapes;~TYPE~  Proc = PROCEDURE (x: INTEGER);~  Box* = POINTER TO RECORD (S.ShapeDesc) w*: INTEGER; inner: RECORD a, b: CHAR END END;~  Grid = ARRAY 3, 4 OF Box;~  Rows = ARRAY 3 OF ARRAY 4 OF Box;~  List = POINTER TO ListDesc;~  ListDesc = RECORD next: List; box: Box END;~VAR b: Box; g: Grid; rows: Rows; l: List; s: S.Shape; p: POINTER TO ARRAY OF Box;~PROCEDURE (b: Box) Area*(): INTEGER; BEGIN RETURN b.w END Area;~PROCEDURE (l: List) Len(): INTEGER; BEGIN RETURN 0 END Len;~PROCEDURE P(VAR q: ListDesc; r: S.Shape);~  VAR local: Box;~BEGIN~END P;~END Fill.~");
  NEW(r); r.shapes := PlsMembers.NewContext(Ropes.FromString("Shapes"), shapes, FALSE);
  TestMembers; TestWith; TestCycle;
  Check.Summary
END MembersTest.
