MODULE PlsIndex; (* poc's name index, read and tied to the text checked *)

(* Ported from pocls/index.py at 8b9110c. What `poc -check -index`
   prints on standard output (Peaseblossom's doc/reference-guide.md,
   section 8, "The name index"), read and tied to the text that was
   checked.

   poc gives each declaration and use as a line and byte column, its
   name there or a little after it (a receiver's "(", a WITH guard's
   WITH, a field's or a type-bound procedure's "."). The name itself is
   the first token so spelt at or after that place, which this module
   finds with the scanner. Positions here are poclso's, as in
   PlsScanner: line and column 0-based, the column a count of bytes.
   poc's (line, column), a declaration's key @L:C, is packed into one
   integer by Key, so that the declarations, the ranges and the tokens'
   starts are searched by bisection.

   An index describes the text it was made from and no other: a caller
   uses it only while the document still has that text. *)

IMPORT Ropes, PlsScanner, PlsPositions;

CONST
  reach = 40;          (* _REACH: how far past poc's position its name may be, in tokens *)
  none* = -1;          (* no key: a scope, a local, an override that is not there *)

  (* Target.kind *)
  noTarget* = 0; ext* = 1; local* = 2;

TYPE
  Rope = Ropes.Rope;
  Kind* = ARRAY 8 OF CHAR;  (* const type var param proc module field method *)

  Span* = POINTER TO SpanDesc;
  SpanDesc* = RECORD line*, start*, end*: LONGINT END;

  Entry* = POINTER TO EntryDesc;   (* a Decl or a Use *)
  EntryDesc* = RECORD
    at*: LONGINT;                  (* poc's (line, column), Key'd *)
    span*: Span                    (* its name in the text; NIL if not found *)
  END;

  Decl* = POINTER TO DeclDesc;
  DeclDesc* = RECORD (EntryDesc)
    kind*: Kind;
    name*: Rope;
    mark*: CHAR;                   (* "*" exported, "-" read-only, "." not *)
    scope*: LONGINT;               (* the procedure it is declared in; none: the module *)
    module*: Rope;                 (* an import's module *)
    record*: Rope;                 (* a field's or method's record, by its path: T, P.base, T.f *)
    hasEnd*: BOOLEAN;              (* the END of a procedure, or of the record a type, *)
    endLine*, endCol*: LONGINT;    (* variable or field is declared with: poclso's position *)
    overrides*: LONGINT;           (* a method's: the one of a base type it overrides, declared here *)
    overridesExternal*: Rope       (* ... declared by an import: M.record.name, or "-" *)
  END;

  Use* = POINTER TO UseDesc;
  UseDesc* = RECORD (EntryDesc)
    text*: Rope;                   (* as written: x or M.x; a member's name *)
    local*: LONGINT;               (* the declaration in this module, none if not *)
    extModule*, extName*: Rope;    (* declared by another; a member's name is record.name *)
    qualifier*: Span               (* M of M.x *)
  END;

  (* What a name refers to, the same in every module's index: (ext,
     module, name) for something a module declares at its top level,
     which other modules can name, name being record.name for a member
     of a record with a path (a field or a type-bound procedure);
     (local, path, at) for anything else. *)
  Target* = RECORD
    kind*: INTEGER;
    module*, name*: Rope;          (* ext *)
    path*: Rope; at*: LONGINT      (* local *)
  END;

  Decls* = POINTER TO ARRAY OF Decl;
  Uses* = POINTER TO ARRAY OF Use;

  Occurrence* = RECORD span*: Span; isDecl*: BOOLEAN END;
  OccurrenceArray* = POINTER TO ARRAY OF Occurrence;
  Occurrences* = RECORD o*: OccurrenceArray; n*: LONGINT END;
  DeclList* = RECORD d*: Decls; n*: LONGINT END;

  Range = RECORD at, line, col: LONGINT END;   (* poc's end *)
  Ranges = POINTER TO ARRAY OF Range;

  Keys = POINTER TO ARRAY OF LONGINT;

  Fieldset = RECORD               (* a line of poc's index, split *)
    start, len: ARRAY 12 OF LONGINT;
    n: LONGINT
  END;

  Index* = POINTER TO IndexDesc;
  IndexDesc* = RECORD
    text*, module*, path*: Rope;
    decls*: Decls; nd*: LONGINT;   (* decls[0 .. nd-1], by at *)
    uses*: Uses; nu*: LONGINT;     (* uses[0 .. nu-1], as poc gave them *)
    errors*: BOOLEAN;              (* poc found errors in the module *)
    format*: INTEGER;              (* poc-index N: 2 says what each method overrides *)
    hasModuleEnd*: BOOLEAN;        (* the module's END, poclso's position *)
    moduleEndLine*, moduleEndCol*: LONGINT;
    tokens: PlsScanner.TokenList;  (* the text's, made when first wanted *)
    starts: Keys                   (* each token's start, Key'd *)
  END;

PROCEDURE Key*(line, column: LONGINT): LONGINT;
BEGIN RETURN line * 100000000H + column
END Key;

PROCEDURE LineOf*(key: LONGINT): LONGINT;
BEGIN RETURN key DIV 100000000H
END LineOf;

PROCEDURE ColumnOf*(key: LONGINT): LONGINT;
BEGIN RETURN key MOD 100000000H
END ColumnOf;

PROCEDURE NewSpan*(line, start, end: LONGINT): Span;
VAR s: Span;
BEGIN NEW(s); s.line := line; s.start := start; s.end := end; RETURN s
END NewSpan;

PROCEDURE Contains*(s: Span; line, column: LONGINT): BOOLEAN;
BEGIN RETURN (s # NIL) & (s.line = line) & (s.start <= column) & (column <= s.end)
END Contains;

PROCEDURE NameOf*(u: Use): Rope;
(* the name of a use: x of M.x *)
VAR i: LONGINT;
BEGIN
  i := Ropes.RIndexChar(u.text, ".", Ropes.Length(u.text));
  IF i < 0 THEN RETURN u.text END;
  RETURN Ropes.Substring(u.text, i + 1, Ropes.Length(u.text) - i - 1)
END NameOf;

PROCEDURE IsTop(VAR kind: Kind): BOOLEAN;
BEGIN RETURN (kind = "const") OR (kind = "type") OR (kind = "var") OR (kind = "proc")
END IsTop;

PROCEDURE IsMember(VAR kind: Kind): BOOLEAN;
BEGIN RETURN (kind = "field") OR (kind = "method")
END IsMember;

PROCEDURE ExternalName*(d: Decl): Rope;
(* _external_name: d's name in an ext target, NIL if other modules cannot name it *)
BEGIN
  IF d.scope # none THEN RETURN NIL END;
  IF IsTop(d.kind) THEN RETURN d.name END;
  IF IsMember(d.kind) & (d.record # NIL) THEN
    RETURN Ropes.Cat(Ropes.AppendChar(d.record, "."), d.name)
  END;
  RETURN NIL
END ExternalName;

PROCEDURE SameTarget*(VAR a, b: Target): BOOLEAN;
BEGIN
  IF a.kind # b.kind THEN RETURN FALSE END;
  IF a.kind = ext THEN RETURN Ropes.Equal(a.module, b.module) & Ropes.Equal(a.name, b.name) END;
  IF a.kind = local THEN RETURN Ropes.Equal(a.path, b.path) & (a.at = b.at) END;
  RETURN TRUE
END SameTarget;

(* -- the tokens *)

PROCEDURE Tokens*(ix: Index): PlsScanner.TokenList;
VAR i: LONGINT;
BEGIN
  IF ix.tokens = NIL THEN
    ix.tokens := PlsScanner.Trimmed(PlsScanner.Tokenize(ix.text));
    NEW(ix.starts, ix.tokens.n + 1);
    FOR i := 0 TO ix.tokens.n - 1 DO ix.starts[i] := Key(ix.tokens.t[i].line, ix.tokens.t[i].column) END
  END;
  RETURN ix.tokens
END Tokens;

PROCEDURE Bisect(keys: Keys; n, key: LONGINT): LONGINT;
(* bisect_left(keys[0 .. n-1], key) *)
VAR lo, hi, mid: LONGINT;
BEGIN
  lo := 0; hi := n;
  WHILE lo < hi DO
    mid := (lo + hi) DIV 2;
    IF keys[mid] < key THEN lo := mid + 1 ELSE hi := mid END
  END;
  RETURN lo
END Bisect;

PROCEDURE FirstAt(ix: Index; line, column: LONGINT): LONGINT;
(* the first token at or after (line, column) *)
VAR tl: PlsScanner.TokenList;
BEGIN tl := Tokens(ix); RETURN Bisect(ix.starts, tl.n, Key(line, column))
END FirstAt;

PROCEDURE TokenAt*(ix: Index; line, column: LONGINT): LONGINT;
(* token_at: the index in Tokens(ix) of the token that starts at (line, column), -1 if none *)
VAR k: LONGINT; tl: PlsScanner.TokenList;
BEGIN
  tl := Tokens(ix); k := FirstAt(ix, line, column);
  IF (k < tl.n) & (ix.starts[k] = Key(line, column)) THEN RETURN k END;
  RETURN -1
END TokenAt;

(* -- what is where *)

PROCEDURE DeclAt*(ix: Index; at: LONGINT): Decl;
(* decls.get(at) *)
VAR lo, hi, mid: LONGINT;
BEGIN
  IF at = none THEN RETURN NIL END;
  lo := 0; hi := ix.nd;
  WHILE lo < hi DO
    mid := (lo + hi) DIV 2;
    IF ix.decls[mid].at < at THEN lo := mid + 1 ELSE hi := mid END
  END;
  IF (lo < ix.nd) & (ix.decls[lo].at = at) THEN RETURN ix.decls[lo] END;
  RETURN NIL
END DeclAt;

PROCEDURE EntryAt*(ix: Index; line, column: LONGINT): Entry;
(* entry_at: the declaration or use whose name is at (line, column); a
   use's qualifier is not its name *)
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO ix.nd - 1 DO
    IF Contains(ix.decls[i].span, line, column) THEN RETURN ix.decls[i] END
  END;
  FOR i := 0 TO ix.nu - 1 DO
    IF Contains(ix.uses[i].span, line, column) THEN RETURN ix.uses[i] END
  END;
  RETURN NIL
END EntryAt;

PROCEDURE TargetOf*(ix: Index; e: Entry; VAR t: Target): BOOLEAN;
(* target(e); FALSE for None *)
VAR name: Rope; d: Decl;
BEGIN
  t.kind := noTarget; t.module := NIL; t.name := NIL; t.path := NIL; t.at := none;
  IF e = NIL THEN RETURN FALSE END;
  WITH e: Use DO
    IF e.extModule # NIL THEN
      t.kind := ext; t.module := e.extModule; t.name := e.extName; RETURN TRUE
    END;
    d := DeclAt(ix, e.local);
    RETURN (d # NIL) & TargetOf(ix, d, t)
  | e: Decl DO
    name := ExternalName(e);
    IF (name # NIL) & (ix.module # NIL) THEN
      t.kind := ext; t.module := ix.module; t.name := name
    ELSE
      t.kind := local; t.path := ix.path; t.at := e.at
    END;
    RETURN TRUE
  ELSE RETURN FALSE
  END
END TargetOf;

PROCEDURE Ext*(module, name: Rope; VAR t: Target);
BEGIN t.kind := ext; t.module := module; t.name := name; t.path := NIL; t.at := none
END Ext;

PROCEDURE Declaration*(ix: Index; VAR t: Target): Decl;
(* declaration(target): its declaration, when it is in this module *)
VAR i: LONGINT; name: Rope;
BEGIN
  IF t.kind = local THEN
    IF Ropes.Equal(t.path, ix.path) THEN RETURN DeclAt(ix, t.at) END;
    RETURN NIL
  END;
  IF (t.kind # ext) OR ~Ropes.Equal(t.module, ix.module) THEN RETURN NIL END;
  FOR i := 0 TO ix.nd - 1 DO
    name := ExternalName(ix.decls[i]);
    IF (name # NIL) & Ropes.Equal(name, t.name) THEN RETURN ix.decls[i] END
  END;
  RETURN NIL
END Declaration;

PROCEDURE EndName*(ix: Index; d: Decl): Span;
(* end_name: the name after a procedure's END, when it is d's *)
VAR tl: PlsScanner.TokenList; k: LONGINT;
BEGIN
  IF ~((d.kind = "proc") OR (d.kind = "method")) OR ~d.hasEnd THEN RETURN NIL END;
  tl := Tokens(ix);
  k := FirstAt(ix, d.endLine, d.endCol);
  IF (k + 1 < tl.n) & (ix.starts[k] = Key(d.endLine, d.endCol))
     & PlsScanner.IsKeyword(tl.t[k], "END")
     & (tl.t[k + 1].kind = PlsScanner.ident) & Ropes.Equal(tl.t[k + 1].text, d.name) THEN
    RETURN NewSpan(tl.t[k + 1].line, tl.t[k + 1].column, tl.t[k + 1].endColumn)
  END;
  RETURN NIL
END EndName;

PROCEDURE AddOccurrence(VAR o: Occurrences; s: Span; isDecl: BOOLEAN);
VAR more: OccurrenceArray; i: LONGINT;
BEGIN
  IF o.o = NIL THEN NEW(o.o, 8); o.n := 0
  ELSIF o.n = LEN(o.o^) THEN
    NEW(more, 2 * o.n);
    FOR i := 0 TO o.n - 1 DO more[i] := o.o[i] END;
    o.o := more
  END;
  o.o[o.n].span := s; o.o[o.n].isDecl := isDecl; INC(o.n)
END AddOccurrence;

PROCEDURE Occurs*(ix: Index; VAR t: Target; ends: BOOLEAN; VAR o: Occurrences);
(* occurrences(target, ends), added to o: each place in this module that
   names t, with isDecl for its declaration, in the order of the text;
   a procedure's name after its END among them when ends. o is sorted
   as a whole afterwards. *)
VAR d: Decl; after: Span; i, j: LONGINT; u: Use; ut: Target; x: Occurrence;
BEGIN
  IF o.o = NIL THEN NEW(o.o, 8); o.n := 0 END;
  d := Declaration(ix, t);
  IF (d # NIL) & (d.span # NIL) THEN
    AddOccurrence(o, d.span, TRUE);
    IF ends THEN
      after := EndName(ix, d);
      IF after # NIL THEN AddOccurrence(o, after, FALSE) END
    END
  END;
  FOR i := 0 TO ix.nu - 1 DO
    u := ix.uses[i];
    IF (u.span # NIL) & TargetOf(ix, u, ut) & SameTarget(ut, t) THEN AddOccurrence(o, u.span, FALSE) END
  END;
  FOR i := 1 TO o.n - 1 DO   (* stable, by (line, start) *)
    x := o.o[i]; j := i;
    WHILE (j > 0) & ((o.o[j - 1].span.line > x.span.line)
                     OR (o.o[j - 1].span.line = x.span.line) & (o.o[j - 1].span.start > x.span.start)) DO
      o.o[j] := o.o[j - 1]; DEC(j)
    END;
    o.o[j] := x
  END
END Occurs;

PROCEDURE OccurrencesOf*(ix: Index; VAR t: Target; ends: BOOLEAN; VAR o: Occurrences);
(* occurrences(target, ends), in o, which is emptied first *)
BEGIN o.o := NIL; o.n := 0; Occurs(ix, t, ends, o)
END OccurrencesOf;

PROCEDURE AddDecl*(VAR l: DeclList; d: Decl);
VAR more: Decls; i: LONGINT;
BEGIN
  IF l.d = NIL THEN NEW(l.d, 8); l.n := 0
  ELSIF l.n = LEN(l.d^) THEN
    NEW(more, 2 * l.n);
    FOR i := 0 TO l.n - 1 DO more[i] := l.d[i] END;
    l.d := more
  END;
  l.d[l.n] := d; INC(l.n)
END AddDecl;

PROCEDURE InList*(VAR l: DeclList; d: Decl): BOOLEAN;
VAR i: LONGINT;
BEGIN
  FOR i := 0 TO l.n - 1 DO IF l.d[i] = d THEN RETURN TRUE END END;
  RETURN FALSE
END InList;

PROCEDURE OverrideFamily*(ix: Index; decl: Decl; VAR family: DeclList);
(* override_family: the type-bound procedures of this module connected to
   decl by overriding, in either direction, decl among them, in the
   order of the text. Those that override one an import declares are
   among them (overridesExternal). *)
VAR todo: DeclList; d, o: Decl; i, j: LONGINT;
BEGIN
  family.d := NIL; family.n := 0; todo.d := NIL; todo.n := 0;
  AddDecl(family, decl); AddDecl(todo, decl);
  WHILE todo.n > 0 DO
    DEC(todo.n); d := todo.d[todo.n];
    FOR i := 0 TO ix.nd - 1 DO
      o := ix.decls[i];
      IF (o.kind = "method") & (o.overrides = d.at) & ~InList(family, o) THEN
        AddDecl(family, o); AddDecl(todo, o)
      END
    END;
    o := DeclAt(ix, d.overrides);
    IF (o # NIL) & ~InList(family, o) THEN AddDecl(family, o); AddDecl(todo, o) END
  END;
  FOR i := 1 TO family.n - 1 DO
    o := family.d[i]; j := i;
    WHILE (j > 0) & (family.d[j - 1].at > o.at) DO family.d[j] := family.d[j - 1]; DEC(j) END;
    family.d[j] := o
  END
END OverrideFamily;

PROCEDURE TokenBeforeGroup(ix: Index; s: Span): LONGINT;
(* _token_before_group: the token before the parenthesized group that
   ends just before s, -1 if none *)
VAR tl: PlsScanner.TokenList; k, depth: LONGINT;
BEGIN
  tl := Tokens(ix);
  k := FirstAt(ix, s.line, s.start) - 1; depth := 0;
  WHILE k >= 0 DO
    IF tl.t[k].word = ")" THEN INC(depth)
    ELSIF tl.t[k].word = "(" THEN
      DEC(depth);
      IF depth = 0 THEN RETURN k - 1 END
    END;
    DEC(k)
  END;
  RETURN -1
END TokenBeforeGroup;

PROCEDURE IsForward*(ix: Index; u: Use): BOOLEAN;
(* is_forward: whether u is a forward declaration's name: PROCEDURE ^ P,
   or PROCEDURE ^ (r: T) P *)
VAR d: Decl; tl: PlsScanner.TokenList; k: LONGINT;
BEGIN
  d := DeclAt(ix, u.local);
  IF (d = NIL) OR ~((d.kind = "proc") OR (d.kind = "method")) OR (u.span = NIL) THEN RETURN FALSE END;
  tl := Tokens(ix);
  k := FirstAt(ix, u.span.line, u.span.start) - 1;
  IF (k >= 0) & (tl.t[k].word = ")") THEN k := TokenBeforeGroup(ix, u.span) END;
  RETURN (k >= 0) & (tl.t[k].word = "^")
END IsForward;

(* -- reading poc's output *)

(* Unlike pocls, which splits each line into strings, poclso reads
   poc's output where it is, a field a start and a length in it, and
   makes a rope only of a name, one for each name (E9). *)

PROCEDURE Fields(VAR s: ARRAY OF CHAR; from, to: LONGINT; VAR f: Fieldset);
(* line.split() of s[from .. to-1], at most LEN(f.start) fields *)
VAR i, j: LONGINT;
BEGIN
  f.n := 0; i := from;
  WHILE i < to DO
    WHILE (i < to) & (s[i] <= " ") DO INC(i) END;
    IF i < to THEN
      j := i;
      WHILE (j < to) & (s[j] > " ") DO INC(j) END;
      IF f.n < LEN(f.start) THEN f.start[f.n] := i; f.len[f.n] := j - i; INC(f.n) END;
      i := j
    END
  END
END Fields;

PROCEDURE Is(VAR s: ARRAY OF CHAR; VAR f: Fieldset; k: LONGINT; word: ARRAY OF CHAR): BOOLEAN;
(* field k is word *)
VAR i: LONGINT;
BEGIN
  i := 0;
  WHILE (i < f.len[k]) & (i < LEN(word)) & (s[f.start[k] + i] = word[i]) DO INC(i) END;
  RETURN (i = f.len[k]) & ((i = LEN(word)) OR (word[i] = 0X))
END Is;

PROCEDURE Int(VAR s: ARRAY OF CHAR; start, len: LONGINT; VAR n: LONGINT): BOOLEAN;
(* int(s[start .. start+len-1]) *)
VAR i: LONGINT; c: CHAR; neg: BOOLEAN;
BEGIN
  i := 0; n := 0; neg := FALSE;
  IF (len > 0) & ((s[start] = "-") OR (s[start] = "+")) THEN neg := s[start] = "-"; i := 1 END;
  IF i >= len THEN RETURN FALSE END;
  WHILE i < len DO
    c := s[start + i];
    IF (c < "0") OR (c > "9") OR (n > 10000000H) THEN RETURN FALSE END;
    n := n * 10 + ORD(c) - ORD("0"); INC(i)
  END;
  IF neg THEN n := -n END;
  RETURN TRUE
END Int;

PROCEDURE IntField(VAR s: ARRAY OF CHAR; VAR f: Fieldset; k: LONGINT; VAR n: LONGINT): BOOLEAN;
BEGIN RETURN Int(s, f.start[k], f.len[k], n)
END IntField;

PROCEDURE KeyOf(VAR s: ARRAY OF CHAR; start, len: LONGINT; VAR key: LONGINT): BOOLEAN;
(* _key: @L:C, key none for a word that is not one; FALSE for one that is
   malformed *)
VAR i, line, column: LONGINT;
BEGIN
  key := none;
  IF (len = 0) OR (s[start] # "@") THEN RETURN TRUE END;
  i := 1;
  WHILE (i < len) & (s[start + i] # ":") DO INC(i) END;
  IF i >= len THEN RETURN FALSE END;
  IF ~Int(s, start + 1, i - 1, line) OR ~Int(s, start + i + 1, len - i - 1, column) THEN
    RETURN FALSE
  END;
  key := Key(line, column);
  RETURN TRUE
END KeyOf;

PROCEDURE PutDecl(ix: Index; d: Decl);
(* decls[d.at] := d: kept by at, a later one replacing an earlier *)
VAR more: Decls; i, j: LONGINT;
BEGIN
  i := ix.nd;
  WHILE (i > 0) & (ix.decls[i - 1].at > d.at) DO DEC(i) END;
  IF (i > 0) & (ix.decls[i - 1].at = d.at) THEN ix.decls[i - 1] := d; RETURN END;
  IF ix.nd = LEN(ix.decls^) THEN
    NEW(more, 2 * ix.nd);
    FOR j := 0 TO ix.nd - 1 DO more[j] := ix.decls[j] END;
    ix.decls := more
  END;
  FOR j := ix.nd TO i + 1 BY -1 DO ix.decls[j] := ix.decls[j - 1] END;
  ix.decls[i] := d; INC(ix.nd)
END PutDecl;

PROCEDURE PutUse(ix: Index; u: Use);
VAR more: Uses; j: LONGINT;
BEGIN
  IF ix.nu = LEN(ix.uses^) THEN
    NEW(more, 2 * ix.nu);
    FOR j := 0 TO ix.nu - 1 DO more[j] := ix.uses[j] END;
    ix.uses := more
  END;
  ix.uses[ix.nu] := u; INC(ix.nu)
END PutUse;

PROCEDURE PutRange(VAR r: Ranges; VAR n: LONGINT; at, line, column: LONGINT);
(* ranges[at] := (line, column), kept by at *)
VAR more: Ranges; i, j: LONGINT;
BEGIN
  i := n;
  WHILE (i > 0) & (r[i - 1].at > at) DO DEC(i) END;
  IF (i > 0) & (r[i - 1].at = at) THEN r[i - 1].line := line; r[i - 1].col := column; RETURN END;
  IF n = LEN(r^) THEN
    NEW(more, 2 * n);
    FOR j := 0 TO n - 1 DO more[j] := r[j] END;
    r := more
  END;
  FOR j := n TO i + 1 BY -1 DO r[j] := r[j - 1] END;
  r[i].at := at; r[i].line := line; r[i].col := column; INC(n)
END PutRange;

PROCEDURE Name(VAR s: ARRAY OF CHAR; VAR f: Fieldset; k: LONGINT; VAR names: PlsScanner.Interner): Rope;
(* field k, the rope of the same text names has if it has one: the index
   keeps a few ropes for each of a module's names, mostly the same few
   (D4.8b) *)
BEGIN RETURN PlsScanner.Intern(names, s, f.start[k], f.len[k])
END Name;

PROCEDURE ReadLine(ix: Index; VAR s: ARRAY OF CHAR; VAR f: Fieldset; VAR ranges: Ranges; VAR nr: LONGINT;
                   VAR names: PlsScanner.Interner);
(* one line of the index, split; one this poclso does not know is skipped *)
VAR line, column, l2, c2, i, n, start, len: LONGINT; d: Decl; u: Use;
BEGIN
  n := f.n;
  IF n = 0 THEN RETURN END;
  IF Is(s, f, 0, "decl") & (n >= 7) THEN
    IF ~IntField(s, f, 1, line) OR ~IntField(s, f, 2, column) OR (f.len[3] >= LEN(d.kind))
       OR (f.len[5] # 1) THEN RETURN
    END;
    NEW(d); d.at := Key(line, column);
    FOR i := 0 TO f.len[3] - 1 DO d.kind[i] := s[f.start[3] + i] END;
    d.kind[f.len[3]] := 0X;
    d.name := Name(s, f, 4, names);
    d.mark := s[f.start[5]];
    IF ~KeyOf(s, f.start[6], f.len[6], d.scope) THEN RETURN END;
    d.overrides := none;
    IF (d.kind = "module") & (n >= 8) THEN d.module := Name(s, f, 7, names) END;
    IF IsMember(d.kind) & (n >= 8) & ~Is(s, f, 7, "-") THEN d.record := Name(s, f, 7, names) END;
    IF (d.kind = "method") & (n >= 10) & Is(s, f, 8, "overrides") THEN
      IF s[f.start[9]] = "@" THEN
        IF ~KeyOf(s, f.start[9], f.len[9], d.overrides) THEN RETURN END
      ELSE d.overridesExternal := Name(s, f, 9, names)
      END
    END;
    PutDecl(ix, d)
  ELSIF Is(s, f, 0, "use") & (n >= 5) THEN
    IF ~IntField(s, f, 1, line) OR ~IntField(s, f, 2, column) THEN RETURN END;
    NEW(u); u.at := Key(line, column); u.text := Name(s, f, 3, names);
    start := f.start[4]; len := f.len[4];
    IF ~KeyOf(s, start, len, u.local) THEN RETURN END;
    IF u.local = none THEN
      i := 0;
      WHILE (i < len) & (s[start + i] # ".") DO INC(i) END;
      IF i >= len THEN
        u.extModule := Name(s, f, 4, names); u.extName := PlsScanner.Intern(names, s, start, 0)
      ELSE
        u.extModule := PlsScanner.Intern(names, s, start, i);
        u.extName := PlsScanner.Intern(names, s, start + i + 1, len - i - 1)
      END
    END;
    PutUse(ix, u)
  ELSIF Is(s, f, 0, "range") & (n >= 5) THEN
    IF IntField(s, f, 1, line) & IntField(s, f, 2, column) & IntField(s, f, 3, l2) & IntField(s, f, 4, c2) THEN
      PutRange(ranges, nr, Key(line, column), l2, c2)
    END
  END
END ReadLine;

PROCEDURE Place(ix: Index; ranges: Ranges; nr: LONGINT);
(* _place: finds each name's own place in the text *)
VAR lines: Ropes.Pieces; tl: PlsScanner.TokenList; i, j, line, column, k: LONGINT;
    d: Decl; u: Use; name, qualifier: Rope;

  PROCEDURE FirstToken(at: LONGINT; name: Rope): LONGINT;
  VAR line, k, j: LONGINT;
  BEGIN
    line := LineOf(at) - 1;
    IF (line < 0) OR (line >= LEN(lines^)) THEN RETURN -1 END;
    k := FirstAt(ix, line, PlsPositions.PocToColumn(lines[line], ColumnOf(at)));
    j := k;
    WHILE (j < k + reach) & (j < tl.n) DO
      IF (tl.t[j].kind = PlsScanner.ident) & Ropes.Equal(tl.t[j].text, name) THEN RETURN j END;
      INC(j)
    END;
    RETURN -1
  END FirstToken;

  PROCEDURE SpanOf(j: LONGINT): Span;
  BEGIN RETURN NewSpan(tl.t[j].line, tl.t[j].column, tl.t[j].endColumn)
  END SpanOf;

  PROCEDURE PlaceEnd(r: LONGINT; VAR has: BOOLEAN; VAR line, column: LONGINT);
  (* place(ranges[r]) *)
  BEGIN
    has := FALSE;
    IF (r >= 0) & (ranges[r].line > 0) & (ranges[r].line <= LEN(lines^)) THEN
      has := TRUE; line := ranges[r].line - 1;
      column := PlsPositions.PocToColumn(lines[line], ranges[r].col)
    END
  END PlaceEnd;

  PROCEDURE RangeAt(at: LONGINT): LONGINT;
  VAR lo, hi, mid: LONGINT;
  BEGIN
    lo := 0; hi := nr;
    WHILE lo < hi DO
      mid := (lo + hi) DIV 2;
      IF ranges[mid].at < at THEN lo := mid + 1 ELSE hi := mid END
    END;
    IF (lo < nr) & (ranges[lo].at = at) THEN RETURN lo END;
    RETURN -1
  END RangeAt;

BEGIN
  lines := PlsPositions.SplitLines(ix.text);
  tl := Tokens(ix);
  FOR i := 0 TO ix.nd - 1 DO
    d := ix.decls[i];
    j := FirstToken(d.at, d.name);
    IF j >= 0 THEN d.span := SpanOf(j) END;
    PlaceEnd(RangeAt(d.at), d.hasEnd, d.endLine, d.endCol)
  END;
  (* the module's range is at its MODULE, which no declaration is *)
  IF (tl.n > 0) & PlsScanner.IsKeyword(tl.t[0], "MODULE") THEN
    FOR i := 0 TO nr - 1 DO
      line := LineOf(ranges[i].at); column := ColumnOf(ranges[i].at);
      IF (DeclAt(ix, ranges[i].at) = NIL) & (line > 0) & (line <= LEN(lines^))
         & (line - 1 = tl.t[0].line)
         & (PlsPositions.PocToColumn(lines[line - 1], column) = tl.t[0].column) THEN
        PlaceEnd(i, ix.hasModuleEnd, ix.moduleEndLine, ix.moduleEndCol)
      END
    END
  END;
  FOR i := 0 TO ix.nu - 1 DO
    u := ix.uses[i];
    k := Ropes.RIndexChar(u.text, ".", Ropes.Length(u.text));
    name := NameOf(u);
    IF k <= 0 THEN   (* no qualifier: "".rpartition gives "" for one before a leading "." too *)
      j := FirstToken(u.at, name);
      IF j >= 0 THEN u.span := SpanOf(j) END
    ELSE
      qualifier := Ropes.Substring(u.text, 0, k);
      j := FirstToken(u.at, qualifier);
      IF (j >= 0) & (j + 2 < tl.n) & (tl.t[j + 1].word = ".") & Ropes.Equal(tl.t[j + 2].text, name) THEN
        u.qualifier := SpanOf(j); u.span := SpanOf(j + 2)
      END
    END
  END
END Place;

PROCEDURE Parse*(output, text, path: Rope): Index;
(* parse: the index in poc's standard output, for text; NIL if it has
   none (a module that did not parse, from a poc before parser
   recovery) *)
VAR s: Ropes.Chars; n, i, j, end, nr: LONGINT; ix: Index; h: PlsScanner.Header;
    f: Fieldset; ranges: Ranges; version: INTEGER; names: PlsScanner.Interner;

  PROCEDURE IsVersion(from, to: LONGINT; VAR v: INTEGER): BOOLEAN;
  (* s[from .. to-1] is "poc-index 1" or "poc-index 2" *)
  CONST prefix = "poc-index ";
  VAR k: LONGINT;
  BEGIN
    IF to - from # 11 THEN RETURN FALSE END;
    FOR k := 0 TO 9 DO IF s[from + k] # prefix[k] THEN RETURN FALSE END END;
    IF s[from + 10] = "1" THEN v := 1 ELSIF s[from + 10] = "2" THEN v := 2 ELSE RETURN FALSE END;
    RETURN TRUE
  END IsVersion;

  PROCEDURE LineEnd(from: LONGINT): LONGINT;
  (* where the line from from ends, without its "\r" *)
  VAR k: LONGINT;
  BEGIN
    k := from;
    WHILE (k < n) & (s[k] # 0AX) & (s[k] # 0DX) DO INC(k) END;
    RETURN k
  END LineEnd;

  PROCEDURE NextLine(from: LONGINT): LONGINT;
  VAR k: LONGINT;
  BEGIN
    k := LineEnd(from);
    IF (k < n) & (s[k] = 0DX) THEN INC(k) END;
    IF (k < n) & (s[k] = 0AX) THEN INC(k) END;
    RETURN k
  END NextLine;

BEGIN
  IF output = NIL THEN RETURN NIL END;
  n := Ropes.Length(output);
  s := Ropes.ToChars(output);
  i := 0;
  WHILE (i < n) & ~IsVersion(i, LineEnd(i), version) DO i := NextLine(i) END;
  IF i >= n THEN RETURN NIL END;
  NEW(ix); ix.text := text; ix.path := path; ix.format := version;
  PlsScanner.ParseHeader(text, h); ix.module := h.name;
  NEW(ix.decls, 64); ix.nd := 0; NEW(ix.uses, 64); ix.nu := 0;
  NEW(ranges, 16); nr := 0; PlsScanner.InitInterner(names);
  i := NextLine(i);
  WHILE i < n DO
    end := LineEnd(i); j := NextLine(i);
    Fields(s^, i, end, f);
    ReadLine(ix, s^, f, ranges, nr, names);
    i := j
  END;
  Place(ix, ranges, nr);
  RETURN ix
END Parse;

END PlsIndex.
