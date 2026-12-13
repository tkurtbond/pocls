MODULE PlsMembers; (* The members of what is before a ".", by text *)

(* Ported from pocls/members.py at 8b9110c.

   The members of what is before a ".": the fields and type-bound
   procedures of the record a designator's type is, or points to, found
   by text (PlsScanner), for completion and signature help. A guess: the
   text being written has not been checked, so poc's index does not
   have it.

   A type is found where it is written: in a module's text, the one
   being edited or the interface (poc -show-module) of one it imports,
   each a Context. Names in it are looked up in that module, qualified
   ones in the module its import names. Columns are bytes, as in
   PlsScanner. *)

IMPORT Ropes, RopeTables, PlsScanner;

CONST
  maxSteps* = 40;   (* type names, or base types, followed at once: a cycle ends there *)

TYPE
  Rope = Ropes.Rope;
  TokenList = PlsScanner.TokenList;

  (* an import: alias -> module *)
  Alias* = POINTER TO RECORD (RopeTables.EntryDesc) module*: Rope END;

  (* a module's text, as tokens, and what its names mean *)
  Context* = POINTER TO ContextDesc;
  ContextDesc* = RECORD
    module*: Rope;
    tl*: TokenList;
    imports*: RopeTables.Table;     (* alias -> Alias *)
    own*: BOOLEAN;                  (* the module being edited: all its fields are visible *)
    declared: RopeTables.Table      (* PlsScanner.DeclaredIn's, made when first asked *)
  END;

  (* a type as written: tl.t[start] is its first token, its names are
     those of context *)
  Type* = POINTER TO TypeDesc;
  TypeDesc* = RECORD
    tl*: TokenList;
    start*: LONGINT;
    context*: Context
  END;

  Member* = POINTER TO MemberDesc;
  MemberDesc* = RECORD
    name*: Rope;
    isField*: BOOLEAN;
    detail*: Rope;
    type*: Type;                    (* a field's; NIL for a procedure *)
    next*: Member
  END;

  Members* = RECORD first*, last: Member; names: RopeTables.Table END;

  (* follows types through the modules Load gives a Context for *)
  Resolver* = POINTER TO ResolverDesc;
  ResolverDesc* = RECORD END;

  Mark = POINTER TO RECORD (RopeTables.EntryDesc) END;

PROCEDURE NewContext*(module, text: Rope; own: BOOLEAN): Context;
(* Context.of *)
VAR c: Context; h: PlsScanner.Header; i: LONGINT; a: Alias;
BEGIN
  NEW(c); c.module := module; c.own := own; c.declared := NIL;
  c.tl := PlsScanner.Tokenize(text);
  PlsScanner.ParseHeaderOf(c.tl, h);
  c.imports := RopeTables.New(NIL);
  FOR i := 0 TO h.count - 1 DO
    NEW(a); a.module := h.imports[i].module;
    IF RopeTables.Delete(c.imports, h.imports[i].alias) THEN END;   (* the last, as a dict's *)
    RopeTables.Put(c.imports, h.imports[i].alias, a)
  END;
  RETURN c
END NewContext;

PROCEDURE ImportOf*(c: Context; alias: Rope): Rope;
(* the module alias names in c's IMPORT list, NIL if none *)
VAR e: RopeTables.Entry;
BEGIN
  IF alias = NIL THEN RETURN NIL END;
  e := RopeTables.Find(c.imports, alias);
  IF e = NIL THEN RETURN NIL END;
  RETURN e(Alias).module
END ImportOf;

PROCEDURE Declared*(c: Context): RopeTables.Table;
BEGIN
  IF c.declared = NIL THEN c.declared := PlsScanner.DeclaredIn(c.tl) END;
  RETURN c.declared
END Declared;

PROCEDURE NewType*(tl: TokenList; start: LONGINT; c: Context): Type;
VAR t: Type;
BEGIN NEW(t); t.tl := tl; t.start := start; t.context := c; RETURN t
END NewType;

PROCEDURE Is(t: Type; word: ARRAY OF CHAR): BOOLEAN;
(* _is: whether t starts with the keyword word *)
BEGIN
  RETURN (t # NIL) & (t.start >= 0) & (t.start < t.tl.n)
    & PlsScanner.IsKeyword(t.tl.t[t.start], word)
END Is;

PROCEDURE StartsWithKeyword*(t: Type): BOOLEAN;
BEGIN
  RETURN (t # NIL) & (t.start >= 0) & (t.start < t.tl.n) & PlsScanner.IsKeyword(t.tl.t[t.start], "")
END StartsWithKeyword;

PROCEDURE IsProcedure*(t: Type): BOOLEAN;
BEGIN RETURN Is(t, "PROCEDURE")
END IsProcedure;

(* -- Resolver *)

PROCEDURE (r: Resolver) Load*(module: Rope): Context;
(* the Context of module; NIL if none is known. An extension says. *)
BEGIN RETURN NIL
END Load;

PROCEDURE (r: Resolver) Named*(context: Context; qualifier, name: Rope; isType: BOOLEAN): Type;
(* named: the type of name (a type's definition when isType, else a
   variable's type) *)
VAR module: Rope; e: RopeTables.Entry;
BEGIN
  IF qualifier # NIL THEN
    module := ImportOf(context, qualifier);
    IF module = NIL THEN RETURN NIL END;
    context := r.Load(module);
    IF context = NIL THEN RETURN NIL END
  END;
  e := RopeTables.Find(Declared(context), name);
  IF (e = NIL) OR (e(PlsScanner.Declared).isType # isType) THEN RETURN NIL END;
  RETURN NewType(context.tl, e(PlsScanner.Declared).at, context)
END Named;

PROCEDURE (r: Resolver) Resolve*(t: Type): Type;
(* resolve: t with its type names followed to a RECORD, POINTER, ARRAY
   or PROCEDURE; NIL for a predeclared or unknown type *)
VAR i, next: LONGINT; qualifier, name: Rope; w: PlsScanner.Word12;
BEGIN
  FOR i := 1 TO maxSteps DO
    IF (t = NIL) OR (t.start < 0) OR (t.start >= t.tl.n) THEN RETURN NIL END;
    IF PlsScanner.IsKeyword(t.tl.t[t.start], "") THEN
      w := t.tl.t[t.start].word;
      IF (w = "RECORD") OR (w = "POINTER") OR (w = "ARRAY") OR (w = "PROCEDURE") THEN RETURN t END;
      RETURN NIL
    END;
    qualifier := NIL;
    IF ~PlsScanner.Qualident(t.tl, t.start, qualifier, name, next) THEN RETURN NIL END;
    IF (qualifier # NIL) & (ImportOf(t.context, qualifier) = NIL) THEN RETURN NIL END;
    t := r.Named(t.context, qualifier, name, TRUE)
  END;
  RETURN NIL
END Resolve;

PROCEDURE (r: Resolver) Record*(t: Type): Type;
(* record: the record t is, or points to *)
BEGIN
  t := r.Resolve(t);
  IF (t # NIL) & Is(t, "POINTER") THEN t := r.Resolve(NewType(t.tl, t.start + 2, t.context)) END;
  IF (t # NIL) & Is(t, "RECORD") THEN RETURN t END;
  RETURN NIL
END Record;

PROCEDURE StartMembers(VAR ms: Members);
BEGIN ms.first := NIL; ms.last := NIL; ms.names := RopeTables.New(NIL)
END StartMembers;

PROCEDURE SetDefault(VAR ms: Members; name: Rope; isField: BOOLEAN; detail: Rope; t: Type);
(* out.setdefault(name, Member(...)) *)
VAR m: Member; mark: Mark;
BEGIN
  IF RopeTables.Find(ms.names, name) # NIL THEN RETURN END;
  NEW(mark); RopeTables.Put(ms.names, name, mark);
  NEW(m); m.name := name; m.isField := isField; m.detail := detail; m.type := t; m.next := NIL;
  IF ms.last = NIL THEN ms.first := m ELSE ms.last.next := m END;
  ms.last := m
END SetDefault;

PROCEDURE PointerTo(tl: TokenList; start: LONGINT): BOOLEAN;
BEGIN RETURN (start >= 0) & (start < tl.n) & PlsScanner.IsKeyword(tl.t[start], "POINTER")
END PointerTo;

PROCEDURE NamesOf(record: Type): RopeTables.Table;
(* _names_of: the type names in record's module that are record, or
   point to it: the receivers' types its procedures are bound to *)
VAR names: RopeTables.Table; e: RopeTables.Entry; d: PlsScanner.Declared; tl: TokenList;
    mark: Mark;
BEGIN
  names := RopeTables.New(NIL); tl := record.tl;
  e := RopeTables.First(Declared(record.context));
  WHILE e # NIL DO
    d := e(PlsScanner.Declared);
    IF d.isType & (d.at < tl.n) THEN
      IF (d.at = record.start) OR PointerTo(tl, d.at) & (d.at + 2 = record.start) THEN
        NEW(mark); RopeTables.Put(names, e.key, mark)
      END
    END;
    e := RopeTables.Next(e)
  END;
  e := RopeTables.First(Declared(record.context));
  WHILE e # NIL DO
    d := e(PlsScanner.Declared);
    IF d.isType & (d.at < tl.n) & PointerTo(tl, d.at) & (d.at + 3 < tl.n)
        & (RopeTables.Find(names, tl.t[d.at + 2].text) # NIL)
        & Ropes.EqualString(tl.t[d.at + 3].text, ";") THEN
      IF RopeTables.Find(names, e.key) = NIL THEN NEW(mark); RopeTables.Put(names, e.key, mark) END
    END;
    e := RopeTables.Next(e)
  END;
  RETURN names
END NamesOf;

PROCEDURE (r: Resolver) GetMembers*(record: Type; VAR ms: Members);
(* members: record's fields and type-bound procedures, then its base
   type's, and so on; those of another module only when exported *)
VAR rec: Type; ctx: Context; base, i, step: LONGINT; fs: PlsScanner.Fields;
    bs: PlsScanner.Bounds;
BEGIN
  StartMembers(ms); rec := record;
  step := 0;
  WHILE (rec # NIL) & (step < maxSteps) DO
    ctx := rec.context;
    PlsScanner.RecordFields(rec.tl, rec.start, base, fs);
    FOR i := 0 TO fs.n - 1 DO
      IF ctx.own OR fs.f[i].exported THEN
        SetDefault(ms, fs.f[i].name, TRUE, fs.f[i].text, NewType(rec.tl, fs.f[i].typeStart, ctx))
      END
    END;
    IF rec.tl = ctx.tl THEN
      PlsScanner.TypeBound(ctx.tl, NamesOf(rec), bs);
      FOR i := 0 TO bs.n - 1 DO
        IF ctx.own OR bs.b[i].exported THEN SetDefault(ms, bs.b[i].name, FALSE, bs.b[i].heading, NIL) END
      END
    END;
    IF base >= 0 THEN rec := r.Record(NewType(rec.tl, base, ctx)) ELSE rec := NIL END;
    INC(step)
  END
END GetMembers;

PROCEDURE FindIn*(VAR ms: Members; name: Rope): Member;
VAR m: Member;
BEGIN
  m := ms.first;
  WHILE (m # NIL) & ~Ropes.Equal(m.name, name) DO m := m.next END;
  RETURN m
END FindIn;

PROCEDURE (r: Resolver) Member*(record: Type; name: Rope): Member;
(* the member of record named name, NIL if none *)
VAR ms: Members;
BEGIN
  IF record = NIL THEN RETURN NIL END;
  r.GetMembers(record, ms);
  RETURN FindIn(ms, name)
END Member;

PROCEDURE (r: Resolver) Select*(t: Type; VAR d: PlsScanner.Designator; from: LONGINT; here: Context): Type;
(* select: the type of a designator of type t with the selectors
   d.s[from ..] applied, in the module here (where a type guard's name
   is looked up) *)
VAR i, need, dims, element: LONGINT; rec: Type; m: Member;
BEGIN
  FOR i := from TO d.n - 1 DO
    IF t = NIL THEN RETURN NIL END;
    CASE d.s[i].kind OF
    | PlsScanner.selField:
        rec := r.Record(t);
        IF rec = NIL THEN RETURN NIL END;
        m := r.Member(rec, d.s[i].name);
        IF (m # NIL) & m.isField THEN t := m.type ELSE t := NIL END
    | PlsScanner.selDeref:
        t := r.Resolve(t);
        IF (t = NIL) OR ~Is(t, "POINTER") THEN RETURN NIL END;
        t := NewType(t.tl, t.start + 2, t.context)
    | PlsScanner.selIndex:
        need := d.s[i].count;
        WHILE (need > 0) & (t # NIL) DO
          t := r.Resolve(t);
          IF (t # NIL) & Is(t, "POINTER") THEN t := r.Resolve(NewType(t.tl, t.start + 2, t.context)) END;
          IF (t = NIL) OR ~Is(t, "ARRAY") THEN RETURN NIL END;
          IF ~PlsScanner.ArrayDimensions(t.tl, t.start, dims, element) OR (dims > need) THEN
            RETURN NIL   (* some of its indexes, not all *)
          END;
          DEC(need, dims);
          t := NewType(t.tl, element, t.context)
        END
    | PlsScanner.selGuard:
        t := r.Named(here, d.s[i].qualifier, d.s[i].name, TRUE)
    ELSE
    END
  END;
  RETURN t
END Select;

PROCEDURE TokenAt(tl: TokenList; line, col: LONGINT): LONGINT;
(* bisect_left of (line, col) in the tokens' starts *)
VAR lo, hi, mid: LONGINT;
BEGIN
  lo := 0; hi := tl.n;
  WHILE lo < hi DO
    mid := (lo + hi) DIV 2;
    IF (tl.t[mid].line < line) OR (tl.t[mid].line = line) & (tl.t[mid].column < col) THEN lo := mid + 1
    ELSE hi := mid
    END
  END;
  RETURN lo
END TokenAt;

PROCEDURE VariableType*(here: Context; name: Rope; VAR pos: PlsScanner.Pos): Type;
(* variable_type: the type of the variable or parameter name, in scope
   at pos: the type of a WITH clause that guards it there, else its
   declared type *)
VAR k, guard, i, j, c: LONGINT; module, sym, scope: PlsScanner.Symbol; sc: PlsScanner.Scopes;
    ps: PlsScanner.Params; ptl: TokenList;
BEGIN
  k := TokenAt(here.tl, pos.line, pos.col);
  guard := PlsScanner.WithGuard(here.tl, k, name);
  IF guard >= 0 THEN RETURN NewType(here.tl, guard, here) END;
  module := PlsScanner.Outline(here.tl);
  IF module = NIL THEN RETURN NIL END;
  PlsScanner.ScopesAt(module, pos, sc);
  FOR i := sc.n - 1 TO 0 BY -1 DO
    scope := sc.s[i];
    sym := scope.children;
    WHILE (sym # NIL) & ~Ropes.Equal(sym.name, name) DO sym := sym.next END;
    IF sym # NIL THEN
      IF sym.kind # PlsScanner.variableKind THEN RETURN NIL END;
      k := TokenAt(here.tl, sym.nameStart.line, sym.nameStart.col);
      IF (k >= here.tl.n) OR (here.tl.t[k].line # sym.nameStart.line)
          OR (here.tl.t[k].column # sym.nameStart.col) THEN
        RETURN NIL
      END;
      j := PlsScanner.TypeStart(here.tl, k);
      IF j >= 0 THEN RETURN NewType(here.tl, j, here) END;
      RETURN NIL
    END;
    IF (scope.kind = PlsScanner.functionKind) OR (scope.kind = PlsScanner.methodKind) THEN
      PlsScanner.Parameters(scope.detail, ps);
      FOR j := 0 TO ps.n - 1 DO
        IF Ropes.Equal(ps.p[j].name, name) THEN
          ptl := PlsScanner.Tokenize(ps.p[j].decl);
          c := 0;
          WHILE (c < ptl.n) & ~Ropes.EqualString(ptl.t[c].text, ":") DO INC(c) END;
          IF c < ptl.n THEN RETURN NewType(ptl, c + 1, here) END;
          RETURN NIL
        END
      END
    END
  END;
  RETURN NIL
END VariableType;

PROCEDURE (r: Resolver) DesignatorType*(VAR d: PlsScanner.Designator; n: LONGINT; here: Context;
                                         VAR pos: PlsScanner.Pos): Type;
(* designator_type: the type of the designator d.s[0 .. n-1] at pos in
   here: a variable or a parameter in scope there, or an imported
   module's variable (M.v), with its selectors applied *)
VAR head: Rope; t: Type; from: LONGINT; part: PlsScanner.Designator; i: LONGINT;
BEGIN
  IF n <= 0 THEN RETURN NIL END;
  head := d.s[0].name; from := 1;
  t := VariableType(here, head, pos);
  IF (t = NIL) & (ImportOf(here, head) # NIL) & (n > 1) & (d.s[1].kind = PlsScanner.selField) THEN
    t := r.Named(here, head, d.s[1].name, FALSE);
    from := 2
  END;
  IF t = NIL THEN RETURN NIL END;
  IF n = d.n THEN RETURN r.Select(t, d, from, here) END;
  NEW(part.s, n); part.n := n;
  FOR i := 0 TO n - 1 DO part.s[i] := d.s[i] END;
  RETURN r.Select(t, part, from, here)
END DesignatorType;

PROCEDURE (r: Resolver) BaseNames*(record: Type; VAR modules, names: Ropes.PieceList);
(* base_names: (module, type name) for each name record's base types go
   by, the nearest first: B, and T too where B = M.T *)
VAR rec, t: Type; base, i, j, next: LONGINT; fs: PlsScanner.Fields; qualifier, name, module: Rope;
BEGIN
  Ropes.ClearList(modules); Ropes.ClearList(names);
  rec := record; i := 0;
  WHILE (rec # NIL) & (i < maxSteps) DO
    PlsScanner.RecordFields(rec.tl, rec.start, base, fs);
    IF base < 0 THEN RETURN END;
    t := NewType(rec.tl, base, rec.context);
    j := 0;
    LOOP
      IF (j = maxSteps) OR (t = NIL) OR (t.start < 0) OR (t.start >= t.tl.n)
          OR PlsScanner.IsKeyword(t.tl.t[t.start], "") THEN EXIT
      END;
      qualifier := NIL;
      IF ~PlsScanner.Qualident(t.tl, t.start, qualifier, name, next) THEN EXIT END;
      IF qualifier # NIL THEN module := ImportOf(t.context, qualifier) ELSE module := t.context.module END;
      IF module = NIL THEN EXIT END;
      Ropes.AppendPiece(modules, module); Ropes.AppendPiece(names, name);
      t := r.Named(t.context, qualifier, name, TRUE);
      INC(j)
    END;
    rec := r.Record(t);
    INC(i)
  END
END BaseNames;

END PlsMembers.
