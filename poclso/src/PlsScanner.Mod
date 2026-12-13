MODULE PlsScanner; (* Oberon-2 text, scanned, not parsed *)

(* Ported from pocls/oberon.py at 8b9110c: the tokenizer, the header,
   the outline, the word at a position, the contexts of completion and
   signature help, and the types by text that members.py reads. Like
   oberon.py, it must never fail on half-typed text: every rule here
   gives up quietly and keeps going (D4.6b feeds it every prefix of
   Peaseblossom's modules). Columns are 0-based bytes, not characters
   as in oberon.py: only ASCII counts in Oberon's names, numbers and
   symbols, so they differ only in where a token is, never in what.

   A token keeps its text as a rope, and in word the symbol or the
   keyword it is, "" for a name, a number or a string: oberon.py's
   tokens[k].text == ";" is T(tl, k, ";") here, which is FALSE, not an
   error, when k is out of range. *)

IMPORT Ropes, RopeTables;

CONST
  (* Token.kind *)
  ident* = 0; number* = 1; string* = 2; symbol* = 3;

  (* LSP SymbolKind values *)
  moduleKind* = 2; classKind* = 5; methodKind* = 6; functionKind* = 12;
  variableKind* = 13; constantKind* = 14; structKind* = 23; fieldKind* = 8;

  (* Selector.kind: designator's ("name", x), ("field", f), ("index", n),
     ("deref",), ("guard", q, T) *)
  selName* = 0; selField* = 1; selIndex* = 2; selDeref* = 3; selGuard* = 4;

  recordLines* = 40;  (* RECORD_LINES: a record shown in a hover, at most *)

  none = "<none>";    (* oberon.py's prev = None: no token before *)
  sentinel = "Zq9Sentinel";

TYPE
  Rope = Ropes.Rope;
  Word12* = ARRAY 12 OF CHAR;

  Token* = RECORD   (* 40 bytes under -OC, not 64: there are millions (D4.8b) *)
    text*: Rope;
    kind*: INTEGER;
    word*: Word12;    (* the symbol or the keyword; "" for any other *)
    line*, column*, endLine*, endColumn*: INTEGER
  END;

  Tokens* = POINTER TO ARRAY OF Token;
  TokenList* = POINTER TO TokenListDesc;
  TokenListDesc* = RECORD t*: Tokens; n*: LONGINT END;  (* t[0 .. n-1] *)

  Import* = RECORD
    alias*, module*: Rope;          (* the name used, the real name *)
    aliasToken*, moduleToken*: Token
  END;
  Imports* = POINTER TO ARRAY OF Import;

  Header* = RECORD
    name*: Rope;                    (* NIL if there is none *)
    nameToken*: Token;
    imports*: Imports;              (* imports[0 .. count-1] *)
    count*: LONGINT
  END;

  Word* = RECORD
    qualifier*: Rope;               (* "M" of "M.x", NIL if none *)
    name*: Rope;
    start*, end*: LONGINT;          (* the name's columns in its line *)
    onQualifier*: BOOLEAN           (* the position is on the qualifier *)
  END;

  Interned = POINTER TO InternedDesc;  (* an entry of an Interner *)
  InternedDesc = RECORD
    text: Rope;
    hash: LONGINT;
    next: Interned
  END;
  Buckets = POINTER TO ARRAY OF Interned;

  (* One rope for each text, looked up by its characters, so that a text
     seen before allocates nothing.  Unlike pocls, which has no need of
     one (E9). *)
  Interner* = RECORD
    buckets: Buckets;          (* NIL until Init *)
    count: LONGINT
  END;

  Scanner* = RECORD
    text: Rope;
    it: Ropes.Iterator;
    i, n, line, lineStart: LONGINT;
    intern: BOOLEAN;           (* Tokenize's: one rope for each text, in names *)
    names: Interner;
    buf: ARRAY 64 OF CHAR      (* a token's characters, to look it up *)
  END;


  Pos* = RECORD line*, col*: LONGINT END;

  Symbol* = POINTER TO SymbolDesc;
  SymbolDesc* = RECORD
    name*, detail*: Rope;           (* detail NIL for "" *)
    mark*: Rope;                    (* "*", "-" (read-only) or NIL *)
    kind*: INTEGER;
    start*, end*, nameStart*, nameEnd*: Pos;
    exported*: BOOLEAN;
    children*: Symbol;              (* the first, then each one's next *)
    next*: Symbol;
    last: Symbol;
    count*: LONGINT                 (* how many children *)
  END;

  Frame = RECORD
    symbol: Symbol;
    opens, depth: LONGINT;          (* statements and RECORDs; ( [ { *)
    section: Word12;                (* "" for none *)
    inBody: BOOLEAN
  END;
  Frames = POINTER TO ARRAY OF Frame;

  Scopes* = RECORD s*: ARRAY 32 OF Symbol; n*: LONGINT END;

  Param* = RECORD
    name*, decl*: Rope;             (* "x", "VAR x: INTEGER" *)
    start*, end*: LONGINT;          (* the name's columns in the heading *)
    receiver*: BOOLEAN
  END;
  ParamArray* = POINTER TO ARRAY OF Param;
  Params* = RECORD p*: ParamArray; n*: LONGINT END;

  Selector* = RECORD
    kind*: INTEGER;
    name*, qualifier*: Rope;        (* a guard's qualifier, NIL if none *)
    count*: LONGINT                 (* an index's indexes *)
  END;
  SelectorArray* = POINTER TO ARRAY OF Selector;
  Designator* = RECORD s*: SelectorArray; n*: LONGINT END;

  Declared* = POINTER TO DeclaredDesc;  (* declared(): name -> (TYPE|VAR, at) *)
  DeclaredDesc* = RECORD (RopeTables.EntryDesc)
    isType*: BOOLEAN;
    at*: LONGINT                    (* the index where its type starts *)
  END;

  Field* = RECORD
    name*: Rope;
    exported*: BOOLEAN;
    typeStart*: LONGINT;            (* index of its type's first token *)
    text*: Rope                     (* "f*: T" *)
  END;
  FieldArray* = POINTER TO ARRAY OF Field;
  Fields* = RECORD f*: FieldArray; n*: LONGINT END;

  Bound* = RECORD
    name*: Rope;
    exported*: BOOLEAN;
    heading*: Rope
  END;
  BoundArray* = POINTER TO ARRAY OF Bound;
  Bounds* = RECORD b*: BoundArray; n*: LONGINT END;

  Place = POINTER TO PlaceDesc;     (* add_fields' by_place *)
  PlaceDesc = RECORD (RopeTables.EntryDesc) symbol: Symbol END;

VAR keywords: Rope;
  scratch: TokenList;  (* Tokenize's *)

PROCEDURE IsLetter(c: CHAR): BOOLEAN;
BEGIN RETURN (c >= "A") & (c <= "Z") OR (c >= "a") & (c <= "z") OR (c = "_")
END IsLetter;

PROCEDURE IsDigit(c: CHAR): BOOLEAN;
BEGIN RETURN (c >= "0") & (c <= "9")
END IsDigit;

PROCEDURE IsHex(c: CHAR): BOOLEAN;
BEGIN RETURN IsDigit(c) OR (c >= "A") & (c <= "F") OR (c >= "a") & (c <= "f")
END IsHex;

PROCEDURE IsIdentChar(c: CHAR): BOOLEAN;
BEGIN RETURN IsLetter(c) OR IsDigit(c)
END IsIdentChar;

PROCEDURE IsBlank(c: CHAR): BOOLEAN;
(* \s *)
BEGIN RETURN (c = " ") OR (c = 09X) OR (c = 0DX) OR (c = 0AX) OR (c = 0BX) OR (c = 0CX)
END IsBlank;

PROCEDURE KeywordWord(VAR w: ARRAY OF CHAR): BOOLEAN;
(* w, of capital letters, is in KEYWORDS *)
CONST Words = " ARRAY BEGIN BY CASE CONST DIV DO ELSE ELSIF END EXIT FOR IF IMPORT IN IS LOOP MOD MODULE NIL OF OR POINTER PROCEDURE RECORD REPEAT RETURN THEN TO TYPE UNTIL VAR WHILE WITH ";
VAR pat: ARRAY 16 OF CHAR; i: LONGINT;
BEGIN
  IF keywords = NIL THEN keywords := Ropes.FromString(Words) END;
  pat[0] := " "; i := 0;
  WHILE (i < 12) & (w[i] # 0X) DO pat[i + 1] := w[i]; INC(i) END;
  pat[i + 1] := " "; pat[i + 2] := 0X;
  RETURN Ropes.Find(keywords, pat, 0) >= 0
END KeywordWord;

PROCEDURE IsKeywordText*(r: Rope): BOOLEAN;
VAR w: Word12; i, n: LONGINT; c: CHAR;
BEGIN
  n := Ropes.Length(r);
  IF (n < 2) OR (n > 9) THEN RETURN FALSE END;
  FOR i := 0 TO n - 1 DO
    c := Ropes.Fetch(r, i);
    IF (c < "A") OR (c > "Z") THEN RETURN FALSE END;
    w[i] := c
  END;
  w[n] := 0X;
  RETURN KeywordWord(w)
END IsKeywordText;

PROCEDURE IsKeyword*(VAR t: Token; word: ARRAY OF CHAR): BOOLEAN;
(* is_keyword(t, word); word "" for any keyword *)
BEGIN
  RETURN (t.kind = ident) & (t.word # "") & ((word = "") OR (t.word = word))
END IsKeyword;

PROCEDURE IsName*(VAR t: Token): BOOLEAN;
BEGIN RETURN (t.kind = ident) & (t.word = "")
END IsName;

(* -- the tokenizer *)

PROCEDURE Start*(VAR s: Scanner; text: Rope);
BEGIN
  s.text := text; s.n := Ropes.Length(text); s.i := 0; s.line := 0; s.lineStart := 0;
  s.it := Ropes.NewIterator(text, 0); s.intern := FALSE
END Start;

PROCEDURE InitInterner*(VAR in: Interner);
BEGIN NEW(in.buckets, 256); in.count := 0
END InitInterner;

PROCEDURE Intern*(VAR in: Interner; VAR chars: ARRAY OF CHAR; start, len: LONGINT): Rope;
(* chars[start .. start+len-1] as a rope, the one in has if it has one *)
VAR h, i, b: LONGINT; e, f: Interned; more: Buckets; same: BOOLEAN;
BEGIN
  IF len <= 0 THEN RETURN Ropes.FromString("") END;
  h := len;
  FOR i := start TO start + len - 1 DO h := (h * 33 + ORD(chars[i])) MOD 16777213 END;
  e := in.buckets[h MOD LEN(in.buckets^)];
  WHILE e # NIL DO
    IF (e.hash = h) & (Ropes.Length(e.text) = len) THEN
      i := 0; same := TRUE;
      WHILE same & (i < len) DO same := Ropes.Fetch(e.text, i) = chars[start + i]; INC(i) END;
      IF same THEN RETURN e.text END
    END;
    e := e.next
  END;
  IF in.count >= 2 * LEN(in.buckets^) THEN
    NEW(more, 4 * LEN(in.buckets^));
    FOR i := 0 TO LEN(in.buckets^) - 1 DO
      e := in.buckets[i];
      WHILE e # NIL DO
        f := e.next; b := e.hash MOD LEN(more^);
        e.next := more[b]; more[b] := e; e := f
      END
    END;
    in.buckets := more
  END;
  NEW(e); e.text := Ropes.FromSubchars(chars, start, len); e.hash := h;
  b := h MOD LEN(in.buckets^); e.next := in.buckets[b]; in.buckets[b] := e;
  INC(in.count);
  RETURN e.text
END Intern;

PROCEDURE Shared(VAR s: Scanner; start, len: LONGINT): Rope;
(* text[start .. start+len-1], the rope an earlier token of s with the
   same text has if there is one: a module's index keeps its tokens, and
   most are the same few symbols, keywords and names, so that one rope
   for each saves most of the memory their texts took (D4.8b).  Unlike
   pocls, looked up by the characters, so that a token seen before
   allocates nothing (E9). *)
BEGIN
  IF len > LEN(s.buf) THEN RETURN Ropes.Substring(s.text, start, len) END;
  Ropes.Blit(s.text, start, s.buf, 0, len);
  RETURN Intern(s.names, s.buf, 0, len)
END Shared;

PROCEDURE At(VAR s: Scanner; j: LONGINT): CHAR;
(* text[j], 0X past its end *)
BEGIN
  IF j >= s.n THEN RETURN 0X END;
  IF s.it.Pos() # j THEN s.it.Goto(j) END;
  RETURN s.it.Get()
END At;

PROCEDURE Next*(VAR s: Scanner; VAR t: Token): BOOLEAN;
(* _tokens: the next token, comments (nested) left out; FALSE at the end *)
VAR c, d, q: CHAR; j, depth, eol, k: LONGINT;
BEGIN
  LOOP
    IF s.i >= s.n THEN RETURN FALSE END;
    c := At(s, s.i);
    IF c = 0AX THEN INC(s.line); INC(s.i); s.lineStart := s.i
    ELSIF (c = " ") OR (c = 09X) OR (c = 0DX) OR (c = 0CX) OR (c = 0BX) THEN INC(s.i)
    ELSIF (c = "(") & (At(s, s.i + 1) = "*") THEN
      depth := 1; j := s.i + 2;
      WHILE (j < s.n) & (depth > 0) DO
        d := At(s, j);
        IF (d = "(") & (At(s, j + 1) = "*") THEN INC(depth); INC(j, 2)
        ELSIF (d = "*") & (At(s, j + 1) = ")") THEN DEC(depth); INC(j, 2)
        ELSE
          IF d = 0AX THEN INC(s.line); s.lineStart := j + 1 END;
          INC(j)
        END
      END;
      s.i := j
    ELSE EXIT
    END
  END;
  t.line := SHORT(s.line); t.endLine := t.line; t.column := SHORT(s.i - s.lineStart);
  t.word[0] := 0X;
  IF (c = 22X) OR (c = "'") THEN
    q := c; j := s.i + 1;
    WHILE (j < s.n) & (At(s, j) # q) & (At(s, j) # 0AX) DO INC(j) END;
    IF (j >= s.n) OR (At(s, j) # q) THEN DEC(j) END;  (* unterminated: to the end of the line *)
    t.kind := string
  ELSIF IsLetter(c) THEN
    (* [A-Za-z_][A-Za-z0-9_]* *)
    j := s.i + 1;
    WHILE IsIdentChar(At(s, j)) DO INC(j) END;
    DEC(j); t.kind := ident;
    IF (j - s.i >= 1) & (j - s.i <= 8) THEN  (* 2 to 9 letters: maybe a keyword *)
      k := 0;
      WHILE (k <= j - s.i) & (At(s, s.i + k) >= "A") & (At(s, s.i + k) <= "Z") DO
        t.word[k] := At(s, s.i + k); INC(k)
      END;
      t.word[k] := 0X;
      IF (k <= j - s.i) OR ~KeywordWord(t.word) THEN t.word[0] := 0X END
    END
  ELSIF IsDigit(c) THEN
    (* [0-9][0-9A-Fa-f]*(?:[HXhx]|\.(?!\.)[0-9]*(?:[EeDd][+-]?[0-9]+)?)? *)
    j := s.i + 1;
    WHILE IsHex(At(s, j)) DO INC(j) END;
    d := At(s, j);
    IF (d = "H") OR (d = "X") OR (d = "h") OR (d = "x") THEN INC(j)
    ELSIF (d = ".") & (At(s, j + 1) # ".") THEN
      INC(j);
      WHILE IsDigit(At(s, j)) DO INC(j) END;
      d := At(s, j);
      IF (d = "E") OR (d = "e") OR (d = "D") OR (d = "d") THEN
        eol := j + 1;
        IF (At(s, eol) = "+") OR (At(s, eol) = "-") THEN INC(eol) END;
        IF IsDigit(At(s, eol)) THEN
          j := eol;
          WHILE IsDigit(At(s, j)) DO INC(j) END
        END
      END
    END;
    DEC(j); t.kind := number
  ELSE
    (* _TWO_CHAR, := <= >= .., or one character *)
    d := At(s, s.i + 1); j := s.i;
    t.word[0] := c; t.word[1] := 0X;
    IF (c = ":") & (d = "=") OR (c = "<") & (d = "=") OR (c = ">") & (d = "=") OR (c = ".") & (d = ".") THEN
      INC(j); t.word[1] := d; t.word[2] := 0X
    END;
    t.kind := symbol
  END;
  (* the token is text[s.i .. j] *)
  IF s.intern THEN t.text := Shared(s, s.i, j + 1 - s.i)
  ELSE t.text := Ropes.Substring(s.text, s.i, j + 1 - s.i)
  END;
  t.endColumn := SHORT(j + 1 - s.lineStart);
  s.i := j + 1;
  RETURN TRUE
END Next;

PROCEDURE NewList(): TokenList;
VAR tl: TokenList;
BEGIN NEW(tl); NEW(tl.t, 64); tl.n := 0; RETURN tl
END NewList;

PROCEDURE Add(tl: TokenList; VAR t: Token);
VAR more: Tokens; i: LONGINT;
BEGIN
  IF tl.n = LEN(tl.t^) THEN
    NEW(more, 2 * tl.n);
    FOR i := 0 TO tl.n - 1 DO more[i] := tl.t[i] END;
    tl.t := more
  END;
  tl.t[tl.n] := t; INC(tl.n)
END Add;

PROCEDURE Trimmed*(tl: TokenList): TokenList;
(* tl, its array no longer than its tokens (Add doubles it): for a list
   that is kept, as an index keeps its module's (D4.8b) *)
VAR exact: Tokens; i: LONGINT;
BEGIN
  IF (tl.n > 0) & (tl.n < LEN(tl.t^)) THEN
    NEW(exact, tl.n);
    FOR i := 0 TO tl.n - 1 DO exact[i] := tl.t[i] END;
    tl.t := exact
  END;
  RETURN tl
END Trimmed;

PROCEDURE Tokenize*(text: Rope): TokenList;
(* tokenize(text): the tokens of text, comments (nested) left out.
   Unlike pocls's, the tokens are put in scratch, kept from one call to
   the next, then copied to an array of their size: allocated once, and
   the length an index keeps (E9) *)
VAR s: Scanner; t: Token; tl: TokenList; i: LONGINT;
BEGIN
  IF scratch = NIL THEN scratch := NewList() END;
  scratch.n := 0;
  Start(s, text); s.intern := TRUE; InitInterner(s.names);
  WHILE Next(s, t) DO Add(scratch, t) END;
  NEW(tl); tl.n := scratch.n;
  IF tl.n > 0 THEN NEW(tl.t, tl.n) ELSE NEW(tl.t, 1) END;
  FOR i := 0 TO scratch.n - 1 DO tl.t[i] := scratch.t[i] END;
  IF LEN(scratch.t^) > 1000000 THEN scratch := NIL END;  (* not 40 MB kept *)
  RETURN tl
END Tokenize;

PROCEDURE Prefix*(tl: TokenList; n: LONGINT): TokenList;
(* tokens[:n] *)
VAR p: TokenList; i: LONGINT;
BEGIN
  p := NewList();
  IF n > tl.n THEN n := tl.n END;
  FOR i := 0 TO n - 1 DO Add(p, tl.t[i]) END;
  RETURN p
END Prefix;

(* -- tests of tokens[k], FALSE when k is out of range *)

PROCEDURE In(tl: TokenList; k: LONGINT): BOOLEAN;
BEGIN RETURN (k >= 0) & (k < tl.n)
END In;

PROCEDURE T(tl: TokenList; k: LONGINT; s: ARRAY OF CHAR): BOOLEAN;
(* tokens[k].text == s, s a symbol or a keyword *)
BEGIN RETURN (k >= 0) & (k < tl.n) & (tl.t[k].word = s)
END T;

PROCEDURE Kw(tl: TokenList; k: LONGINT; s: ARRAY OF CHAR): BOOLEAN;
(* is_keyword(tokens[k], s), s "" for any *)
BEGIN RETURN (k >= 0) & (k < tl.n) & IsKeyword(tl.t[k], s)
END Kw;

PROCEDURE Nm*(tl: TokenList; k: LONGINT): BOOLEAN;
(* is_name(tokens[k]) *)
BEGIN RETURN (k >= 0) & (k < tl.n) & IsName(tl.t[k])
END Nm;

PROCEDURE Mark(tl: TokenList; k: LONGINT): BOOLEAN;
(* tokens[k].text in ("*", "-") *)
BEGIN RETURN T(tl, k, "*") OR T(tl, k, "-")
END Mark;

PROCEDURE NameIs*(tl: TokenList; k: LONGINT; name: Rope): BOOLEAN;
(* is_name(tokens[k]) and tokens[k].text == name *)
BEGIN RETURN Nm(tl, k) & Ropes.Equal(tl.t[k].text, name)
END NameIs;

PROCEDURE Is*(tl: TokenList; k: LONGINT; s: ARRAY OF CHAR): BOOLEAN;
(* tokens[k] is the symbol or the keyword s *)
BEGIN RETURN T(tl, k, s)
END Is;

(* -- the module header *)

PROCEDURE AddImport(VAR h: Header; VAR alias, module: Token);
VAR more: Imports; i: LONGINT;
BEGIN
  IF h.imports = NIL THEN NEW(h.imports, 8)
  ELSIF h.count = LEN(h.imports^) THEN
    NEW(more, 2 * h.count);
    FOR i := 0 TO h.count - 1 DO more[i] := h.imports[i] END;
    h.imports := more
  END;
  h.imports[h.count].alias := alias.text; h.imports[h.count].module := module.text;
  h.imports[h.count].aliasToken := alias; h.imports[h.count].moduleToken := module;
  INC(h.count)
END AddImport;

PROCEDURE ParseHeaderOf*(tl: TokenList; VAR h: Header);
(* parse_header(tokens): MODULE name; IMPORT a, b := c; ... as far as
   it goes *)
VAR k, n: LONGINT;
BEGIN
  h.name := NIL; h.imports := NIL; h.count := 0;
  n := tl.n; k := 0;
  IF Kw(tl, k, "MODULE") THEN
    INC(k);
    IF Nm(tl, k) THEN h.name := tl.t[k].text; h.nameToken := tl.t[k]; INC(k) END
  END;
  WHILE T(tl, k, ";") DO INC(k) END;
  IF ~Kw(tl, k, "IMPORT") THEN RETURN END;
  INC(k);
  WHILE (k < n) & ~T(tl, k, ";") & ~Kw(tl, k, "") DO
    IF Nm(tl, k) THEN
      IF T(tl, k + 1, ":=") & Nm(tl, k + 2) THEN
        AddImport(h, tl.t[k], tl.t[k + 2]); INC(k, 3)
      ELSE AddImport(h, tl.t[k], tl.t[k]); INC(k)
      END
    ELSE INC(k)
    END
  END
END ParseHeaderOf;

PROCEDURE ParseHeader*(text: Rope; VAR h: Header);
(* header(text): parse_header(tokenize(text)), but scanning only as far
   as the header goes: up to the IMPORT list's ";", or the first other
   keyword *)
VAR s: Scanner; tl: TokenList; t: Token; imports: BOOLEAN;
BEGIN
  Start(s, text); tl := NewList(); imports := FALSE;
  WHILE Next(s, t) DO
    Add(tl, t);
    IF IsKeyword(t, "") THEN
      IF t.word = "IMPORT" THEN imports := TRUE
      ELSIF t.word # "MODULE" THEN s.i := s.n  (* break *)
      END
    ELSIF imports & (t.word = ";") THEN s.i := s.n
    END
  END;
  ParseHeaderOf(tl, h)
END ParseHeader;

(* -- the outline *)

PROCEDURE Begin(VAR p: Pos; VAR t: Token);
(* _start(t) *)
BEGIN p.line := t.line; p.col := t.column
END Begin;

PROCEDURE Finish(VAR p: Pos; VAR t: Token);
(* _end(t) *)
BEGIN p.line := t.endLine; p.col := t.endColumn
END Finish;

PROCEDURE StartOf*(VAR t: Token; VAR p: Pos);
BEGIN Begin(p, t)
END StartOf;

PROCEDURE Before*(VAR a, b: Pos): BOOLEAN;
(* a <= b *)
BEGIN RETURN (a.line < b.line) OR (a.line = b.line) & (a.col <= b.col)
END Before;

PROCEDURE Contains*(s: Symbol; VAR p: Pos): BOOLEAN;
(* s.contains(p): s.start <= p <= s.end *)
BEGIN RETURN Before(s.start, p) & Before(p, s.end)
END Contains;

PROCEDURE NewSymbol(tl: TokenList; name: LONGINT; kind: INTEGER; detail: Rope): Symbol;
(* a symbol named tokens[name], placed there *)
VAR s: Symbol;
BEGIN
  NEW(s); s.name := tl.t[name].text; s.kind := kind; s.detail := detail;
  Begin(s.start, tl.t[name]); Finish(s.end, tl.t[name]);
  s.nameStart := s.start; s.nameEnd := s.end;
  s.exported := FALSE; s.mark := NIL;
  s.children := NIL; s.last := NIL; s.next := NIL; s.count := 0;
  RETURN s
END NewSymbol;

PROCEDURE AddChild*(parent, c: Symbol);
BEGIN
  c.next := NIL;
  IF parent.children = NIL THEN parent.children := c ELSE parent.last.next := c END;
  parent.last := c; INC(parent.count)
END AddChild;

PROCEDURE LastChild*(s: Symbol): Symbol;
BEGIN RETURN s.last
END LastChild;

PROCEDURE Child*(s: Symbol; i: LONGINT): Symbol;
(* s.children[i], NIL past the last *)
VAR c: Symbol;
BEGIN
  c := s.children;
  WHILE (c # NIL) & (i > 0) DO c := c.next; DEC(i) END;
  RETURN c
END Child;

PROCEDURE MoveChildren(from, to: Symbol);
(* to.children.extend(from.children); from left without *)
VAR c, next: Symbol;
BEGIN
  c := from.children;
  WHILE c # NIL DO next := c.next; AddChild(to, c); c := next END;
  from.children := NIL; from.last := NIL; from.count := 0
END MoveChildren;

PROCEDURE Holder(): Symbol;
(* a symbol only to hold a list of others *)
VAR s: Symbol;
BEGIN NEW(s); s.children := NIL; s.last := NIL; s.count := 0; RETURN s
END Holder;

PROCEDURE SkipGroup(tl: TokenList; k: LONGINT): LONGINT;
(* _skip_group: tokens[k] opens ( or [; the index after the one that
   closes it *)
VAR opener, closer: Word12; depth: LONGINT;
BEGIN
  opener := tl.t[k].word;
  IF opener = "(" THEN closer := ")" ELSE closer := "]" END;
  depth := 0;
  WHILE k < tl.n DO
    IF tl.t[k].word = opener THEN INC(depth)
    ELSIF tl.t[k].word = closer THEN
      DEC(depth);
      IF depth = 0 THEN RETURN k + 1 END
    END;
    INC(k)
  END;
  RETURN k
END SkipGroup;

PROCEDURE TextOf*(tl: TokenList; a, b: LONGINT): Rope;
(* _text_of: tokens[a:b] as one line of text, roughly as written *)
VAR bd: Ropes.Builder; i: LONGINT; w, pw: Word12;
BEGIN
  IF a < 0 THEN a := 0 END;
  IF b > tl.n THEN b := tl.n END;
  Ropes.StartBuilder(bd);
  FOR i := a TO b - 1 DO
    IF (i > a) & ((tl.t[i - 1].endLine # tl.t[i].line) OR (tl.t[i - 1].endColumn # tl.t[i].column)) THEN
      w := tl.t[i].word; pw := tl.t[i - 1].word;
      IF ~((w = ")") OR (w = "]") OR (w = ",") OR (w = ";") OR (w = ":") OR (pw = "(") OR (pw = "[")) THEN
        Ropes.PutChar(bd, " ")
      END
    END;
    Ropes.PutRope(bd, tl.t[i].text)
  END;
  RETURN Ropes.Built(bd)
END TextOf;

PROCEDURE StatementEnd(tl: TokenList; j: LONGINT): LONGINT;
(* _statement_end: from j, the index of the ";" ending a declaration,
   outside brackets; for a RECORD, its first token is far enough *)
VAR depth, k: LONGINT; w: Word12;
BEGIN
  depth := 0; k := j;
  WHILE k < tl.n DO
    w := tl.t[k].word;
    IF (w = "(") OR (w = "[") OR (w = "{") THEN INC(depth)
    ELSIF (w = ")") OR (w = "]") OR (w = "}") THEN DEC(depth)
    ELSIF (depth = 0) & ((w = ";") OR (w = "RECORD") OR Kw(tl, k, "")
        & ((w = "END") OR (w = "BEGIN") OR (w = "PROCEDURE") OR (w = "CONST") OR (w = "TYPE") OR (w = "VAR"))) THEN
      IF w = "RECORD" THEN RETURN k + 1 ELSE RETURN k END
    END;
    INC(k)
  END;
  RETURN k
END StatementEnd;

PROCEDURE Push(VAR fs: Frames; VAR nf: LONGINT; s: Symbol);
VAR more: Frames; i: LONGINT;
BEGIN
  IF nf = LEN(fs^) THEN
    NEW(more, 2 * nf);
    FOR i := 0 TO nf - 1 DO more[i] := fs[i] END;
    fs := more
  END;
  fs[nf].symbol := s; fs[nf].opens := 0; fs[nf].depth := 0;
  fs[nf].section := ""; fs[nf].inBody := FALSE;
  INC(nf)
END Push;

PROCEDURE Procedure(tl: TokenList; k: LONGINT; VAR fs: Frames; VAR nf: LONGINT): LONGINT;
(* _procedure: tokens[k] is the PROCEDURE of a declaration: adds its
   Symbol, and a frame for its body unless it is a forward or external
   declaration. Returns the index after its heading. *)
VAR j, h, end, depth, name, n, last: LONGINT; forward, external, exported, bound: BOOLEAN;
    sym: Symbol; kind: INTEGER;
BEGIN
  n := tl.n; j := k + 1; forward := FALSE; external := FALSE; bound := FALSE;
  IF T(tl, j, "^") THEN forward := TRUE; INC(j) END;
  IF T(tl, j, "[") THEN external := TRUE; j := SkipGroup(tl, j) END;
  IF T(tl, j, "(") THEN
    end := SkipGroup(tl, j); bound := TRUE; j := end
  END;
  IF ~Nm(tl, j) THEN RETURN j END;  (* being written *)
  name := j; INC(j);
  exported := Mark(tl, j);
  (* the heading ends at the ";" outside parentheses *)
  depth := 0; h := j;
  LOOP
    IF h >= n THEN EXIT END;
    IF T(tl, h, "(") THEN INC(depth)
    ELSIF T(tl, h, ")") THEN DEC(depth)
    ELSIF (depth = 0) & (T(tl, h, ";") OR Kw(tl, h, "")) THEN EXIT
    END;
    INC(h)
  END;
  IF bound THEN kind := methodKind ELSE kind := functionKind END;
  sym := NewSymbol(tl, name, kind, TextOf(tl, k, h));
  Begin(sym.start, tl.t[k]);
  IF h < n THEN last := h ELSE last := n - 1 END;
  Finish(sym.end, tl.t[last]);
  sym.exported := exported;
  IF exported THEN sym.mark := tl.t[j].text END;
  AddChild(fs[nf - 1].symbol, sym);
  fs[nf - 1].section := "";
  IF ~(forward OR external) THEN Push(fs, nf, sym) END;
  IF T(tl, h, ";") THEN RETURN h + 1 ELSE RETURN h END
END Procedure;

PROCEDURE Declaration(tl: TokenList; k: LONGINT; VAR f: Frame);
(* _declaration: tokens[k] names a constant, type or variable in f's
   section *)
VAR j, rhs: LONGINT; exported: BOOLEAN; mark, detail: Rope; kind: INTEGER; s: Symbol;
BEGIN
  j := k + 1; exported := Mark(tl, j); mark := NIL;
  IF exported THEN mark := tl.t[j].text; INC(j) END;
  IF f.section = "VAR" THEN
    kind := variableKind;
    (* the type follows the ":" after the list of names *)
    WHILE In(tl, j) & ~T(tl, j, ":") & ~T(tl, j, ";") & ~Kw(tl, j, "") DO INC(j) END;
    IF T(tl, j, ":") THEN detail := TextOf(tl, j + 1, StatementEnd(tl, j + 1)) ELSE detail := NIL END
  ELSE
    IF f.section = "CONST" THEN kind := constantKind ELSE kind := classKind END;
    IF T(tl, j, "=") THEN rhs := j + 1 ELSE rhs := j END;
    detail := TextOf(tl, rhs, StatementEnd(tl, rhs));
    IF (f.section = "TYPE") & Kw(tl, rhs, "RECORD") THEN
      kind := structKind; detail := Ropes.FromString("RECORD")
    ELSIF (f.section = "TYPE") & Kw(tl, rhs, "POINTER") & Ropes.HasSuffix(detail, "RECORD") THEN
      detail := Ropes.FromString("POINTER TO RECORD")
    END
  END;
  s := NewSymbol(tl, k, kind, detail);
  s.exported := exported; s.mark := mark;
  AddChild(f.symbol, s)
END Declaration;

PROCEDURE Outline*(tl: TokenList): Symbol;
(* outline(tokens): the module and its declarations: constants, types,
   variables and procedures, procedures holding their own. NIL without
   a MODULE. A procedure ends at the END that closes what it opened, or
   at an "END P" with its name whatever is still open in it (a
   statement being written), or at a later "END P" past an END too
   many, or before a PROCEDURE met in its statements (its END not
   written yet). A step FALSE is the Python's continue. *)
VAR module, done: Symbol; fs: Frames; nf, k, n, i, target, top: LONGINT;
    text, prev: Word12; step, named: BOOLEAN;
BEGIN
  n := tl.n;
  IF ~((n >= 2) & Kw(tl, 0, "MODULE") & Nm(tl, 1)) THEN RETURN NIL END;
  module := NewSymbol(tl, 1, moduleKind, Ropes.FromString("MODULE"));
  Begin(module.start, tl.t[0]); Finish(module.end, tl.t[n - 1]);
  NEW(fs, 16); nf := 0; Push(fs, nf, module);
  prev := none; k := 2;
  WHILE (k < n) & (nf > 0) DO
    top := nf - 1; text := tl.t[k].word; step := TRUE;
    IF (text = "(") OR (text = "[") OR (text = "{") THEN INC(fs[top].depth)
    ELSIF (text = ")") OR (text = "]") OR (text = "}") THEN
      IF fs[top].depth > 0 THEN DEC(fs[top].depth) END
    ELSIF ((text = "CONST") OR (text = "TYPE") OR (text = "VAR")) & ~fs[top].inBody
        & (fs[top].opens = 0) & (fs[top].depth = 0) THEN
      fs[top].section := text
    ELSIF (text = "BEGIN") & (fs[top].opens = 0) & (fs[top].depth = 0) THEN
      fs[top].inBody := TRUE; fs[top].section := ""
    ELSIF (text = "IF") OR (text = "WHILE") OR (text = "FOR") OR (text = "LOOP")
        OR (text = "CASE") OR (text = "WITH") OR (text = "RECORD") THEN  (* END_OPENERS *)
      INC(fs[top].opens)
    ELSIF text = "END" THEN
      named := Nm(tl, k + 1);
      (* "END P" ends the open procedure (or module) P, whatever
         statements before it are left open while being edited *)
      target := -1;
      IF named THEN
        i := nf - 1;
        WHILE (i >= 0) & (target < 0) DO
          IF Ropes.Equal(fs[i].symbol.name, tl.t[k + 1].text) THEN target := i END;
          DEC(i)
        END
      END;
      IF (target < 0) & named & (fs[top].opens = 0) & (fs[top].symbol.count > 0) THEN
        done := fs[top].symbol.last;
        IF ((done.kind = functionKind) OR (done.kind = methodKind))
            & Ropes.Equal(done.name, tl.t[k + 1].text) THEN
          (* P ended at an END too many before its own "END P" *)
          Finish(done.end, tl.t[k + 1]);
          prev := "END"; INC(k, 2); step := FALSE
        END
      END;
      IF ~step THEN (* continue *)
      ELSIF (target < 0) & (fs[top].opens > 0) THEN DEC(fs[top].opens)
      ELSE
        IF target < 0 THEN target := top END;
        FOR i := target + 1 TO nf - 1 DO  (* not ended while being edited *)
          Finish(fs[i].symbol.end, tl.t[k - 1])
        END;
        IF named THEN Finish(fs[target].symbol.end, tl.t[k + 1]); INC(k, 2)
        ELSE Finish(fs[target].symbol.end, tl.t[k]); INC(k)
        END;
        nf := target;
        prev := "END"; step := FALSE
      END
    ELSIF (text = "PROCEDURE") & ((prev = ";") OR (prev = "CONST") OR (prev = "TYPE")
        OR (prev = "VAR") OR (prev = none))
        & (fs[top].opens = 0) & (fs[top].depth = 0) & ~fs[top].inBody THEN
      k := Procedure(tl, k, fs, nf); prev := ";"; step := FALSE
    ELSIF (text = "PROCEDURE") & fs[top].inBody & (nf > 1) THEN
      (* never in statements: the procedures whose bodies it is in are
         not finished yet, and it follows them *)
      WHILE (nf > 1) & fs[nf - 1].inBody DO
        Finish(fs[nf - 1].symbol.end, tl.t[k - 1]); DEC(nf)
      END;
      IF fs[nf - 1].inBody THEN INC(k)
      ELSE k := Procedure(tl, k, fs, nf); prev := ";"
      END;
      step := FALSE
    ELSIF IsName(tl.t[k]) & (fs[top].section # "") & ~fs[top].inBody & (fs[top].opens = 0)
        & (fs[top].depth = 0)
        & ((prev = fs[top].section) OR (prev = ";") OR (prev = ",") & (fs[top].section = "VAR")) THEN
      Declaration(tl, k, fs[top])
    END;
    IF step THEN prev := text; INC(k) END
  END;
  FOR i := 0 TO nf - 1 DO  (* unfinished, while being edited *)
    Finish(fs[i].symbol.end, tl.t[n - 1])
  END;
  RETURN module
END Outline;

(* -- record fields in the outline *)

PROCEDURE NotInAType(tl: TokenList; k: LONGINT): BOOLEAN;
(* is_keyword(t) and t.text in _NOT_IN_A_TYPE *)
BEGIN
  RETURN Kw(tl, k, "BEGIN") OR Kw(tl, k, "CONST") OR Kw(tl, k, "TYPE") OR Kw(tl, k, "VAR")
    OR Kw(tl, k, "IMPORT") OR Kw(tl, k, "MODULE")
END NotInAType;

PROCEDURE TypeEnd*(tl: TokenList; j: LONGINT): LONGINT;
(* _type_end: from j, the start of a type in a variable's, a parameter's
   or a field's declaration, the index after its end: the ";" or ")"
   that ends it, or the END of the record it is in, outside brackets
   and records *)
VAR depth, records, k: LONGINT; w: Word12;
BEGIN
  depth := 0; records := 0; k := j;
  WHILE k < tl.n DO
    w := tl.t[k].word;
    IF (w = "(") OR (w = "[") OR (w = "{") THEN INC(depth)
    ELSIF (w = ")") OR (w = "]") OR (w = "}") THEN
      IF depth = 0 THEN RETURN k END;
      DEC(depth)
    ELSIF Kw(tl, k, "RECORD") THEN INC(records)
    ELSIF Kw(tl, k, "END") THEN
      IF records = 0 THEN RETURN k END;
      DEC(records)
    ELSIF (depth = 0) & (records = 0) & ((w = ";") OR NotInAType(tl, k)) THEN
      RETURN k
    END;
    INC(k)
  END;
  RETURN k
END TypeEnd;

PROCEDURE TypeText*(tl: TokenList; j: LONGINT): Rope;
(* type_text: the type that starts at j, as written; a record's as
   RECORD alone *)
VAR end, k: LONGINT;
BEGIN
  IF Kw(tl, j, "RECORD") THEN RETURN Ropes.FromString("RECORD") END;
  end := TypeEnd(tl, j);
  FOR k := j TO end - 1 DO
    IF Kw(tl, k, "RECORD") THEN RETURN TextOf(tl, j, k + 1) END
  END;
  RETURN TextOf(tl, j, end)
END TypeText;

PROCEDURE RecordOwner(tl: TokenList; r: LONGINT): LONGINT;
(* _record_owner: the name declared with the RECORD at r: the name
   before the ":" or "=" that its type follows (through POINTER TO and
   ARRAY ... OF); -1 for none *)
VAR b, name: LONGINT;
BEGIN
  b := r - 1;
  WHILE (b >= 0) & ~T(tl, b, ":") & ~T(tl, b, "=") & ~T(tl, b, ";")
      & ~(Kw(tl, b, "") & ~(T(tl, b, "POINTER") OR T(tl, b, "TO") OR T(tl, b, "ARRAY") OR T(tl, b, "OF"))) DO
    DEC(b)
  END;
  IF (b < 1) OR T(tl, b, ";") OR Kw(tl, b, "") THEN RETURN -1 END;
  name := b - 1;
  IF Mark(tl, name) THEN DEC(name) END;
  IF Nm(tl, name) THEN RETURN name END;
  RETURN -1
END RecordOwner;

PROCEDURE OutlineFields(tl: TokenList; r: LONGINT; holder: Symbol): LONGINT;
(* _record_fields: the fields of the RECORD at r, a field's own
   record's under it, put under holder; the index of the record's END,
   -1 when the record does not end (half-typed text) *)
VAR n, j, start, depth, e, innerEnd: LONGINT; group, inner, f, last: Symbol; detail: Rope;
BEGIN
  n := tl.n; j := r + 1;
  IF T(tl, j, "(") THEN
    WHILE In(tl, j) & ~T(tl, j, ")") & ~Kw(tl, j, "") DO INC(j) END;
    IF T(tl, j, ")") THEN INC(j) END
  END;
  WHILE j < n DO
    start := j;
    IF Kw(tl, j, "END") THEN RETURN j END;
    IF NotInAType(tl, j) THEN RETURN -1 END;
    group := Holder();
    LOOP
      IF ~Nm(tl, j) THEN EXIT END;
      f := NewSymbol(tl, j, fieldKind, NIL);
      IF Mark(tl, j + 1) THEN f.mark := tl.t[j + 1].text; f.exported := TRUE; INC(j, 2)
      ELSE INC(j)
      END;
      AddChild(group, f);
      IF T(tl, j, ",") THEN INC(j) ELSE EXIT END
    END;
    IF (group.count = 0) OR ~T(tl, j, ":") THEN
      (* not a field list: on to the next ";" or keyword, and past what
         is there when that is where it started *)
      WHILE In(tl, j) & ~T(tl, j, ";") & ~Kw(tl, j, "") DO INC(j) END;
      IF j = start THEN INC(j) END
    ELSE
      INC(j);
      detail := TypeText(tl, j);
      inner := NIL; innerEnd := -1; depth := 0;
      LOOP
        IF j >= n THEN EXIT END;
        IF Kw(tl, j, "RECORD") THEN
          inner := Holder();
          e := OutlineFields(tl, j, inner);
          IF e < 0 THEN j := n; EXIT END;
          innerEnd := e; j := e + 1
        ELSIF T(tl, j, "(") THEN INC(depth); INC(j)
        ELSIF T(tl, j, ")") THEN DEC(depth); INC(j)
        ELSIF (depth <= 0) & (T(tl, j, ";") OR Kw(tl, j, "END")) THEN EXIT
        ELSIF NotInAType(tl, j) THEN EXIT
        ELSE INC(j)
        END
      END;
      f := group.children;
      WHILE f # NIL DO f.detail := detail; f := f.next END;
      last := group.last;
      IF inner # NIL THEN MoveChildren(inner, last) END;
      IF innerEnd >= 0 THEN Finish(last.end, tl.t[innerEnd]) END;
      MoveChildren(group, holder)
    END
  END;
  RETURN -1
END OutlineFields;

PROCEDURE PlaceKey(VAR p: Pos): Rope;
BEGIN RETURN Ropes.Cat(Ropes.AppendChar(Ropes.FromInt(p.line), ":"), Ropes.FromInt(p.col))
END PlaceKey;

PROCEDURE Collect(places: RopeTables.Table; s: Symbol);
VAR p: Place; c: Symbol;
BEGIN
  NEW(p); p.symbol := s; RopeTables.Put(places, PlaceKey(s.nameStart), p);
  c := s.children;
  WHILE c # NIL DO Collect(places, c); c := c.next END
END Collect;

PROCEDURE AddFields*(module: Symbol; tl: TokenList);
(* add_fields: put each record's fields, by the scanner, under the
   outline's symbol of the type or variable declared with it (the last
   name of "VAR a, b: RECORD"), a field's own record's under that field,
   each holder ending after the record's END; with its type as written.
   A record that is not finished has the fields written so far. *)
VAR places: RopeTables.Table; k, owner, end: LONGINT; holder, parent: Symbol;
    e: RopeTables.Entry; p: Pos;
BEGIN
  places := RopeTables.New(NIL); Collect(places, module);
  k := 0;
  WHILE k < tl.n DO
    IF ~Kw(tl, k, "RECORD") THEN INC(k)
    ELSE
      owner := RecordOwner(tl, k);
      holder := Holder();
      end := OutlineFields(tl, k, holder);
      parent := NIL;
      IF owner >= 0 THEN
        Begin(p, tl.t[owner]);
        e := RopeTables.Find(places, PlaceKey(p));
        IF e # NIL THEN parent := e(Place).symbol END
      END;
      IF parent # NIL THEN
        MoveChildren(holder, parent);
        IF end >= 0 THEN Finish(parent.end, tl.t[end]) END
      END;
      IF end >= 0 THEN k := end + 1 ELSE k := tl.n END
    END
  END
END AddFields;

(* -- lookups *)

PROCEDURE FindTopLevel*(module: Symbol; name: Rope): Symbol;
VAR c: Symbol;
BEGIN
  c := module.children;
  WHILE (c # NIL) & ~Ropes.Equal(c.name, name) DO c := c.next END;
  RETURN c
END FindTopLevel;

PROCEDURE NamesField(tl: TokenList; i: LONGINT): BOOLEAN;
(* _names_field: whether the name tokens[i], in a record outside
   brackets, is where a field's name is: after RECORD, a ";", a "," or
   the base type's ")", and before a mark, a "," or the ":" *)
BEGIN
  RETURN (Kw(tl, i - 1, "RECORD") OR T(tl, i - 1, ";") OR T(tl, i - 1, ",") OR T(tl, i - 1, ")"))
    & (Mark(tl, i + 1) OR T(tl, i + 1, ",") OR T(tl, i + 1, ":"))
END NamesField;

PROCEDURE FindMember*(tl: TokenList; record, name: Rope): LONGINT;
(* find_member: the index of the token where the module of tokens
   declares name, a field or a type-bound procedure of record, given by
   its path as poc's index gives it (T, P.base, T.f, A.element): a guess
   by text, -1 if none. In a module's source or in -show-module's. *)
VAR split, want: Ropes.Pieces; head: Rope; np, wi, i, j, k, n, depth, brackets, end,
    best, score, bestScore: LONGINT; forward, namesHead, stop: BOOLEAN;
BEGIN
  n := tl.n;
  split := Ropes.SplitArray(record, ".");
  head := split[0];
  NEW(want, LEN(split^) + 1); np := 0;
  FOR i := 1 TO LEN(split^) - 1 DO
    IF ~Ropes.EqualString(split[i], "base") & ~Ropes.EqualString(split[i], "element") THEN
      want[np] := split[i]; INC(np)
    END
  END;
  want[np] := name; INC(np);
  (* the field: in the declaration of the type head, the first of
     parts, then the next, ... *)
  k := 0;
  WHILE k < n - 2 DO
    IF NameIs(tl, k, head) THEN
      j := k + 1;
      IF Mark(tl, j) THEN INC(j) END;
      IF T(tl, j, "=") THEN
        depth := 0; brackets := 0; wi := 0; i := j + 1; stop := FALSE;
        WHILE ~stop & (i < n) DO
          IF Kw(tl, i, "RECORD") THEN INC(depth)
          ELSIF Kw(tl, i, "END") THEN DEC(depth)
          ELSIF (depth <= 0) & (T(tl, i, ";") OR (depth < 0) OR T(tl, i, "PROCEDURE")
              OR T(tl, i, "BEGIN") OR T(tl, i, "CONST") OR T(tl, i, "TYPE") OR T(tl, i, "VAR")) THEN
            stop := TRUE
          ELSIF T(tl, i, "(") OR T(tl, i, "[") THEN INC(brackets)
          ELSIF T(tl, i, ")") OR T(tl, i, "]") THEN DEC(brackets)
          ELSIF NameIs(tl, i, want[wi]) & (brackets = 0) & (depth = wi + 1) & NamesField(tl, i) THEN
            INC(wi);
            IF wi = np THEN RETURN i END
          END;
          INC(i)
        END;
        k := n  (* break *)
      END
    END;
    INC(k)
  END;
  (* the type-bound procedure: its body's heading, or failing that its
     forward declaration; one whose receiver names head first *)
  best := -1; bestScore := 4;
  FOR k := 0 TO n - 1 DO
    IF Kw(tl, k, "PROCEDURE") THEN
      j := k + 1;
      forward := T(tl, j, "^");
      IF forward THEN INC(j) END;
      IF T(tl, j, "(") THEN
        end := SkipGroup(tl, j);
        IF NameIs(tl, end, name) THEN
          namesHead := FALSE;
          FOR i := j TO end - 1 DO
            IF Ropes.Equal(tl.t[i].text, head) THEN namesHead := TRUE END
          END;
          score := 0;  (* min by (not names_head, forward) *)
          IF ~namesHead THEN INC(score, 2) END;
          IF forward THEN INC(score) END;
          IF score < bestScore THEN best := end; bestScore := score END
        END
      END
    END
  END;
  RETURN best
END FindMember;

PROCEDURE DeclarationText*(tl: TokenList; k: LONGINT; kind: ARRAY OF CHAR): Rope;
(* declaration_text: the declaration of the name tokens[k], of kind as
   poc's index gives it (const type var param field proc method), as
   Oberon-2 text: "VAR x: T", "x: T" for a field, "VAR x: T" or "x: T"
   for a parameter by reference or by value, "CONST c = 1", "TYPE T =
   ...", or a procedure's heading. NIL when the text around it does
   not look like one. *)
VAR n, j, b, h, depth: LONGINT; mark, typ, r: Rope; byReference: BOOLEAN; bd: Ropes.Builder;
BEGIN
  n := tl.n;
  IF ~Nm(tl, k) THEN RETURN NIL END;
  j := k + 1; mark := NIL;
  IF Mark(tl, j) THEN mark := tl.t[j].text; INC(j) END;
  IF (kind = "var") OR (kind = "param") OR (kind = "field") THEN
    (* the type follows the ":" after the list of names *)
    WHILE T(tl, j, ",") OR Mark(tl, j) OR Nm(tl, j) DO INC(j) END;
    IF ~T(tl, j, ":") THEN RETURN NIL END;
    typ := TypeText(tl, j + 1);
    Ropes.StartBuilder(bd);
    IF kind = "field" THEN
      Ropes.PutRope(bd, tl.t[k].text); Ropes.PutRope(bd, mark)
    ELSE
      byReference := FALSE;
      IF kind = "param" THEN
        b := k - 1;
        WHILE T(tl, b, ",") OR Nm(tl, b) DO DEC(b) END;
        byReference := Kw(tl, b, "VAR")
      END;
      IF (kind = "param") & ~byReference THEN Ropes.PutRope(bd, tl.t[k].text)
      ELSE
        Ropes.PutString(bd, "VAR "); Ropes.PutRope(bd, tl.t[k].text); Ropes.PutRope(bd, mark)
      END
    END;
    Ropes.PutString(bd, ": "); Ropes.PutRope(bd, typ);
    RETURN Ropes.Built(bd)
  ELSIF (kind = "const") OR (kind = "type") THEN
    IF ~T(tl, j, "=") THEN RETURN NIL END;
    Ropes.StartBuilder(bd);
    IF kind = "const" THEN
      Ropes.PutString(bd, "CONST "); r := TextOf(tl, j + 1, StatementEnd(tl, j + 1))
    ELSE
      Ropes.PutString(bd, "TYPE "); r := TypeText(tl, j + 1)
    END;
    Ropes.PutRope(bd, tl.t[k].text); Ropes.PutRope(bd, mark);
    Ropes.PutString(bd, " = "); Ropes.PutRope(bd, r);
    RETURN Ropes.Built(bd)
  ELSIF (kind = "proc") OR (kind = "method") THEN
    b := k - 1;
    IF T(tl, b, ")") THEN
      depth := 0;
      LOOP
        IF b < 0 THEN EXIT END;
        IF T(tl, b, ")") THEN INC(depth)
        ELSIF T(tl, b, "(") THEN
          DEC(depth);
          IF depth = 0 THEN EXIT END
        END;
        DEC(b)
      END;
      DEC(b)
    END;
    IF T(tl, b, "]") THEN
      WHILE (b >= 0) & ~T(tl, b, "[") DO DEC(b) END;
      DEC(b)
    END;
    IF T(tl, b, "^") THEN DEC(b) END;
    IF ~Kw(tl, b, "PROCEDURE") THEN RETURN NIL END;
    depth := 0; h := j;
    LOOP
      IF h >= n THEN EXIT END;
      IF T(tl, h, "(") THEN INC(depth)
      ELSIF T(tl, h, ")") THEN DEC(depth)
      ELSIF (depth = 0) & (T(tl, h, ";") OR Kw(tl, h, "")) THEN EXIT
      END;
      INC(h)
    END;
    RETURN TextOf(tl, b, h)
  END;
  RETURN NIL
END DeclarationText;

PROCEDURE LineStart(text: Rope; line: LONGINT): LONGINT;
(* the offset in text where line (0-based) starts; -1 past the end *)
VAR i: LONGINT;
BEGIN
  i := 0;
  WHILE (line > 0) & (i >= 0) DO
    i := Ropes.IndexChar(text, 0AX, i);
    IF i >= 0 THEN INC(i) END;
    DEC(line)
  END;
  RETURN i
END LineStart;

PROCEDURE LineFrom(text: Rope; VAR at: LONGINT): Rope;
(* the line that starts at at, without its newline; at moves to the
   next line's start, -1 past the last *)
VAR e: LONGINT; r: Rope;
BEGIN
  IF at < 0 THEN RETURN NIL END;
  e := Ropes.IndexChar(text, 0AX, at);
  IF e < 0 THEN r := Ropes.Substring(text, at, Ropes.Length(text) - at); at := -1
  ELSE r := Ropes.Substring(text, at, e - at); at := e + 1
  END;
  RETURN r
END LineFrom;

PROCEDURE Leading(line: Rope): LONGINT;
(* len(line) - len(line.lstrip()) *)
VAR i, n: LONGINT;
BEGIN
  n := Ropes.Length(line); i := 0;
  WHILE (i < n) & IsBlank(Ropes.Fetch(line, i)) DO INC(i) END;
  RETURN i
END Leading;

PROCEDURE WithRecord*(declaration, text: Rope; tl: TokenList; k, end: LONGINT): Rope;
(* with_record: declaration, as DeclarationText gives it for the name
   tokens[k], with its record written out: the text from the first
   RECORD after tokens[k] to the END that is tokens[end], as it stands
   in text (the base type, the fields and the comments), the lines
   after the first dedented to the END's; long records cut short.
   declaration as it is when it does not end with that RECORD. *)
VAR r, at, i, indent, cnt, lead: LONGINT; first, last: Token; line, body: Rope;
    rest: Ropes.PieceList; bd: Ropes.Builder; any: BOOLEAN;
BEGIN
  IF ~(Ropes.HasSuffix(declaration, "RECORD") & (0 <= k) & (k < end) & (end < tl.n)
      & Kw(tl, end, "END")) THEN
    RETURN declaration
  END;
  r := k + 1;
  WHILE (r < end) & ~Kw(tl, r, "RECORD") DO INC(r) END;
  IF r >= end THEN RETURN declaration END;
  first := tl.t[r]; last := tl.t[end];
  at := LineStart(text, first.line);
  line := LineFrom(text, at);
  IF first.line = last.line THEN
    body := Ropes.Substring(line, first.column, last.endColumn - first.column)
  ELSE
    Ropes.StartBuilder(bd);
    Ropes.PutRope(bd, Ropes.TrimRight(Ropes.Substring(line, first.column, Ropes.Length(line))));
    Ropes.ClearList(rest);
    FOR i := first.line + 1 TO last.line - 1 DO
      Ropes.AppendPiece(rest, Ropes.TrimRight(LineFrom(text, at)))
    END;
    Ropes.AppendPiece(rest, Ropes.Substring(LineFrom(text, at), 0, last.endColumn));
    indent := 0; any := FALSE;
    FOR i := 0 TO rest.n - 1 DO
      lead := Leading(rest.items[i]);
      IF lead < Ropes.Length(rest.items[i]) THEN
        IF ~any OR (lead < indent) THEN indent := lead END;
        any := TRUE
      END
    END;
    cnt := rest.n;
    FOR i := 0 TO cnt - 1 DO
      IF (cnt <= recordLines) OR (i < recordLines - 2) OR (i = cnt - 1) THEN
        Ropes.PutChar(bd, 0AX);
        Ropes.PutRope(bd, Ropes.Substring(rest.items[i], indent, Ropes.Length(rest.items[i])))
      ELSIF i = recordLines - 2 THEN
        Ropes.PutChar(bd, 0AX); Ropes.PutString(bd, "  ...")
      END
    END;
    body := Ropes.Built(bd)
  END;
  RETURN Ropes.Cat(Ropes.Substring(declaration, 0, Ropes.Length(declaration) - 6), body)
END WithRecord;

PROCEDURE ScopesAt*(module: Symbol; VAR p: Pos; VAR sc: Scopes);
(* scopes_at: the module and the procedures around p, outermost first *)
VAR node, c: Symbol;
BEGIN
  sc.s[0] := module; sc.n := 1; node := module;
  LOOP
    c := node.children;
    WHILE (c # NIL) & ~(((c.kind = functionKind) OR (c.kind = methodKind)) & Contains(c, p)) DO
      c := c.next
    END;
    IF (c = NIL) OR (sc.n = LEN(sc.s)) THEN EXIT END;
    sc.s[sc.n] := c; INC(sc.n); node := c
  END
END ScopesAt;

PROCEDURE FindInScope*(module: Symbol; name: Rope; VAR p: Pos): Symbol;
(* find_in_scope: name as declared in the innermost procedure around p
   that declares it, else at the module's level: a guess by text *)
VAR sc: Scopes; i: LONGINT; c: Symbol;
BEGIN
  ScopesAt(module, p, sc);
  FOR i := sc.n - 1 TO 0 BY -1 DO
    c := sc.s[i].children;
    WHILE c # NIL DO
      IF Ropes.Equal(c.name, name) THEN RETURN c END;
      c := c.next
    END
  END;
  RETURN NIL
END FindInScope;

(* -- procedure headings *)

PROCEDURE AddParam(VAR ps: Params; VAR name: Token; decl: Rope; receiver: BOOLEAN);
VAR more: ParamArray; i: LONGINT;
BEGIN
  IF ps.n = LEN(ps.p^) THEN
    NEW(more, 2 * ps.n);
    FOR i := 0 TO ps.n - 1 DO more[i] := ps.p[i] END;
    ps.p := more
  END;
  ps.p[ps.n].name := name.text; ps.p[ps.n].decl := decl;
  ps.p[ps.n].start := name.column; ps.p[ps.n].end := name.endColumn;
  ps.p[ps.n].receiver := receiver;
  INC(ps.n)
END AddParam;

PROCEDURE ParameterSection(tl: TokenList; a, b: LONGINT; receiver: BOOLEAN; VAR ps: Params);
(* _parameter_section: tokens[a:b]: "[VAR] x, y: T" *)
VAR mode: ARRAY 8 OF CHAR; j, i: LONGINT; typ: Rope; bd: Ropes.Builder;
BEGIN
  mode := "";
  IF (a < b) & (tl.t[a].kind = ident) & ((tl.t[a].word = "VAR") OR (tl.t[a].word = "IN")) THEN
    IF tl.t[a].word = "VAR" THEN mode := "VAR " ELSE mode := "IN " END;
    INC(a)
  END;
  j := a;
  WHILE (j < b) & ~T(tl, j, ":") DO INC(j) END;
  IF j < b THEN typ := TextOf(tl, j + 1, b) ELSE typ := NIL END;
  FOR i := a TO j - 1 DO
    IF Nm(tl, i) THEN
      Ropes.StartBuilder(bd);
      Ropes.PutString(bd, mode); Ropes.PutRope(bd, tl.t[i].text);
      IF Ropes.Length(typ) > 0 THEN Ropes.PutString(bd, ": "); Ropes.PutRope(bd, typ) END;
      AddParam(ps, tl.t[i], Ropes.Built(bd), receiver)
    END
  END
END ParameterSection;

PROCEDURE Parameters*(heading: Rope; VAR ps: Params);
(* _parameters: the receiver and the formal parameters of a procedure
   heading ("PROCEDURE (b: Box) Draw*(VAR x, y: INTEGER): INTEGER"),
   each with its declaration ("VAR x: INTEGER"), in order. parameters()
   is all of them, formal_parameters() those not receiver. *)
VAR tl: TokenList; k, g, j, depth, section, end, ng: LONGINT;
    ga, gb: ARRAY 2 OF LONGINT; grec: ARRAY 2 OF BOOLEAN;
BEGIN
  IF ps.p = NIL THEN NEW(ps.p, 8) END;
  ps.n := 0;
  tl := Tokenize(heading);
  IF Kw(tl, 0, "PROCEDURE") THEN k := 1 ELSE k := 0 END;
  IF T(tl, k, "^") THEN INC(k) END;
  ng := 0;
  IF T(tl, k, "(") THEN
    end := SkipGroup(tl, k);
    ga[ng] := k; gb[ng] := end; grec[ng] := TRUE; INC(ng);
    k := end
  END;
  IF Nm(tl, k) THEN
    INC(k);
    IF Mark(tl, k) THEN INC(k) END;
    IF T(tl, k, "(") THEN
      ga[ng] := k; gb[ng] := SkipGroup(tl, k); grec[ng] := FALSE; INC(ng)
    END
  END;
  FOR g := 0 TO ng - 1 DO
    (* sections separated by ";" at the group's own depth *)
    depth := 0; section := ga[g] + 1;
    FOR j := ga[g] TO gb[g] - 1 DO
      IF T(tl, j, "(") OR T(tl, j, "[") THEN INC(depth)
      ELSIF T(tl, j, ")") OR T(tl, j, "]") THEN DEC(depth)
      END;
      IF (depth = 0) OR (depth = 1) & T(tl, j, ";") THEN
        ParameterSection(tl, section, j, grec[g], ps);
        section := j + 1
      END
    END
  END
END Parameters;

(* -- the context of completion and signature help *)

PROCEDURE AddSelector(VAR d: Designator; kind: INTEGER; name, qualifier: Rope; count: LONGINT);
VAR more: SelectorArray; i: LONGINT;
BEGIN
  IF d.s = NIL THEN NEW(d.s, 8)
  ELSIF d.n = LEN(d.s^) THEN
    NEW(more, 2 * d.n);
    FOR i := 0 TO d.n - 1 DO more[i] := d.s[i] END;
    d.s := more
  END;
  d.s[d.n].kind := kind; d.s[d.n].name := name; d.s[d.n].qualifier := qualifier;
  d.s[d.n].count := count;
  INC(d.n)
END AddSelector;

PROCEDURE Qualident*(tl: TokenList; j: LONGINT; VAR qualifier, name: Rope; VAR next: LONGINT): BOOLEAN;
(* qualident: the qualifier (NIL if none), name and index after it of
   the name at j: "M.T" or "T"; FALSE if there is no name there *)
BEGIN
  IF ~Nm(tl, j) THEN RETURN FALSE END;
  IF T(tl, j + 1, ".") & Nm(tl, j + 2) THEN
    qualifier := tl.t[j].text; name := tl.t[j + 2].text; next := j + 3
  ELSE
    qualifier := NIL; name := tl.t[j].text; next := j + 1
  END;
  RETURN TRUE
END Qualident;

PROCEDURE DesignatorEnding*(tl: TokenList; i: LONGINT; VAR d: Designator): BOOLEAN;
(* designator, of the tokens up to tokens[i], the last of the
   designator (the "." after it left out): the designator as
   ("name", x), then selectors ("field", f), ("index", how many
   indexes), ("deref",), ("guard", qualifier or None, name). FALSE when
   what is there is not a designator. The designator may span lines,
   but a name never joins a "." at the end of the line above it: that
   is a "." left while editing, and the name begins the designator. *)
VAR j, depth, commas, next, a, b: LONGINT; close, opener: Word12; q, nm: Rope; s: Selector;
BEGIN
  d.n := 0;
  WHILE i >= 0 DO
    IF Nm(tl, i) THEN
      IF (i >= 1) & T(tl, i - 1, ".") & (tl.t[i - 1].endLine = tl.t[i].line) THEN
        AddSelector(d, selField, tl.t[i].text, NIL, 0); DEC(i, 2)
      ELSE
        AddSelector(d, selName, tl.t[i].text, NIL, 0);
        a := 0; b := d.n - 1;  (* out[::-1] *)
        WHILE a < b DO s := d.s[a]; d.s[a] := d.s[b]; d.s[b] := s; INC(a); DEC(b) END;
        RETURN TRUE
      END
    ELSIF T(tl, i, "^") THEN AddSelector(d, selDeref, NIL, NIL, 0); DEC(i)
    ELSIF T(tl, i, "]") OR T(tl, i, ")") THEN
      close := tl.t[i].word;
      IF close = "]" THEN opener := "[" ELSE opener := "(" END;
      depth := 0; commas := 0; j := i;
      LOOP
        IF j < 0 THEN EXIT END;
        IF T(tl, j, close) THEN INC(depth)
        ELSIF T(tl, j, opener) THEN
          DEC(depth);
          IF depth = 0 THEN EXIT END
        ELSIF T(tl, j, ",") & (depth = 1) THEN INC(commas)
        END;
        DEC(j)
      END;
      IF j < 1 THEN RETURN FALSE END;
      IF opener = "[" THEN AddSelector(d, selIndex, NIL, NIL, commas + 1)
      ELSE
        IF ~Qualident(tl, j + 1, q, nm, next) OR (next # i) THEN RETURN FALSE END;
        AddSelector(d, selGuard, nm, q, 0)
      END;
      i := j - 1
    ELSE RETURN FALSE
    END
  END;
  RETURN FALSE
END DesignatorEnding;

PROCEDURE DesignatorOf*(tl: TokenList; VAR d: Designator): BOOLEAN;
(* designator(tokens): tokens end with the "." of "x.f[i]^." *)
BEGIN
  d.n := 0;
  IF ~T(tl, tl.n - 1, ".") THEN RETURN FALSE END;
  RETURN DesignatorEnding(tl, tl.n - 2, d)
END DesignatorOf;

PROCEDURE OpenCall*(tl: TokenList; VAR d: Designator; VAR commas: LONGINT): BOOLEAN;
(* open_call: tokens end inside the arguments of a call, "P(a, b": the
   called designator (a super call's "^" left out) and how many
   arguments are before the position's (here 1). The callee may span
   lines, but it ends on the line of its "(". *)
VAR depth, k, last, line: LONGINT; w: Word12;
BEGIN
  d.n := 0; depth := 0; commas := 0; k := tl.n - 1;
  LOOP
    IF k < 0 THEN EXIT END;
    w := tl.t[k].word;
    IF (w = ")") OR (w = "]") OR (w = "}") THEN INC(depth)
    ELSIF (w = "[") OR (w = "{") THEN
      IF depth = 0 THEN commas := 0  (* an index's or a set's: the call is further out *)
      ELSE DEC(depth)
      END
    ELSIF w = "(" THEN
      IF depth = 0 THEN EXIT END;
      DEC(depth)
    ELSIF (depth = 0) & (w = ",") THEN INC(commas)
    ELSIF (depth = 0) & ((w = ";") OR (w = ":=") OR Kw(tl, k, "")
        & ~((w = "DIV") OR (w = "MOD") OR (w = "OR") OR (w = "IN") OR (w = "IS") OR (w = "NIL"))) THEN
      RETURN FALSE
    END;
    DEC(k)
  END;
  IF k < 1 THEN RETURN FALSE END;
  line := tl.t[k].line;
  last := k - 1;
  IF T(tl, last, "^") THEN DEC(last) END;
  IF (last < 0) OR (tl.t[last].endLine # line) THEN RETURN FALSE END;
  RETURN DesignatorEnding(tl, last, d)
END OpenCall;

PROCEDURE GuardBefore(tl: TokenList; j: LONGINT; name: Rope): LONGINT;
(* _guard_before: where tokens[j] is the DO of a WITH clause "| name:
   M.T DO", the index of M.T's first token; -1 if it is not one *)
VAR a: LONGINT;
BEGIN
  a := j - 1;
  IF ~Nm(tl, a) THEN RETURN -1 END;
  IF (a >= 2) & T(tl, a - 1, ".") & Nm(tl, a - 2) THEN DEC(a, 2) END;
  IF (a >= 3) & T(tl, a - 1, ":") & NameIs(tl, a - 2, name)
      & (T(tl, a - 3, "|") OR Kw(tl, a - 3, "WITH")) THEN
    RETURN a
  END;
  RETURN -1
END GuardBefore;

PROCEDURE WithGuard*(tl: TokenList; k: LONGINT; name: Rope): LONGINT;
(* with_guard: where tokens[k] is, inside the clause "name: T DO" of a
   WITH statement, the index of T's first token; -1 outside one. The
   innermost WITH that guards name is the one. *)
VAR depth, guard, j: LONGINT; seenDo: BOOLEAN; w: Word12;
BEGIN
  depth := 0; seenDo := FALSE; guard := -1;
  IF k > tl.n THEN k := tl.n END;
  FOR j := k - 1 TO 0 BY -1 DO
    IF Kw(tl, j, "") THEN
      w := tl.t[j].word;
      IF (w = "END") OR (w = "UNTIL") THEN INC(depth)
      ELSIF (w = "IF") OR (w = "CASE") OR (w = "WHILE") OR (w = "FOR") OR (w = "LOOP")
          OR (w = "WITH") OR (w = "REPEAT") OR (w = "RECORD") THEN  (* _OPENERS *)
        IF depth > 0 THEN DEC(depth)
        ELSE
          IF (w = "WITH") & (guard >= 0) THEN RETURN guard END;
          seenDo := FALSE; guard := -1
        END
      ELSIF depth > 0 THEN (* inside a statement before *)
      ELSIF (w = "DO") & ~seenDo THEN seenDo := TRUE; guard := GuardBefore(tl, j, name)
      ELSIF (w = "ELSE") & ~seenDo THEN seenDo := TRUE
      ELSIF (w = "BEGIN") OR (w = "PROCEDURE") OR (w = "MODULE") OR (w = "CONST")
          OR (w = "TYPE") OR (w = "VAR") OR (w = "IMPORT") THEN
        RETURN -1
      END
    END
  END;
  RETURN -1
END WithGuard;

PROCEDURE InImportList*(tl: TokenList): BOOLEAN;
(* in_import_list: whether tokens end where an IMPORT list wants a
   module's name: after IMPORT, a "," or a ":=" of the list *)
VAR k: LONGINT;
BEGIN
  k := tl.n - 1;
  IF ~(Kw(tl, k, "IMPORT") OR T(tl, k, ",") OR T(tl, k, ":=")) THEN RETURN FALSE END;
  WHILE k >= 0 DO
    IF Kw(tl, k, "IMPORT") THEN RETURN TRUE END;
    IF ~(Nm(tl, k) OR T(tl, k, ",") OR T(tl, k, ":=")) THEN RETURN FALSE END;
    DEC(k)
  END;
  RETURN FALSE
END InImportList;

PROCEDURE InCode*(text: Rope): BOOLEAN;
(* in_code: whether the end of text is in code, not in a comment or a
   string: text with a sentinel name after it ends with that name *)
VAR s: Scanner; t: Token; last: Rope; kind: INTEGER;
BEGIN
  Start(s, Ropes.AppendString(Ropes.AppendChar(text, " "), sentinel));
  last := NIL; kind := -1;
  WHILE Next(s, t) DO last := t.text; kind := t.kind END;
  RETURN (kind = ident) & Ropes.EqualString(last, sentinel)
END InCode;

(* -- the word at a position *)

PROCEDURE SkipBlanks(line: Rope; i: LONGINT): LONGINT;
(* the first column from i that is not white space (\s) *)
BEGIN
  WHILE (i < Ropes.Length(line)) & IsBlank(Ropes.Fetch(line, i)) DO INC(i) END;
  RETURN i
END SkipBlanks;

PROCEDURE IdentAt*(line: Rope; i: LONGINT): LONGINT;
(* the end of the identifier that starts at i; i if none does *)
VAR n: LONGINT;
BEGIN
  n := Ropes.Length(line);
  IF (i < n) & IsLetter(Ropes.Fetch(line, i)) THEN
    INC(i);
    WHILE (i < n) & IsIdentChar(Ropes.Fetch(line, i)) DO INC(i) END
  END;
  RETURN i
END IdentAt;

PROCEDURE QualifiedRest*(line: Rope; from: LONGINT): LONGINT;
(* _QUALIFIED_REST, \s*\.\s*[A-Za-z_][A-Za-z0-9_]*, matched at from:
   the end of the match, -1 if it does not match *)
VAR i, e: LONGINT;
BEGIN
  i := SkipBlanks(line, from);
  IF (i >= Ropes.Length(line)) OR (Ropes.Fetch(line, i) # ".") THEN RETURN -1 END;
  i := SkipBlanks(line, i + 1);
  e := IdentAt(line, i);
  IF e = i THEN RETURN -1 END;
  RETURN e
END QualifiedRest;

PROCEDURE WordAt*(line: Rope; column: LONGINT; VAR w: Word): BOOLEAN;
(* word_at: the identifier at or just before column in line, with the
   identifier before a "." in front of it, or the one after a "." behind
   it when the position is on the first of the two *)
VAR i, n, start, end, j, k: LONGINT; found: BOOLEAN;
BEGIN
  n := Ropes.Length(line); i := 0; found := FALSE;
  WHILE ~found & (i <= column) & (i < n) DO
    IF IsLetter(Ropes.Fetch(line, i)) THEN
      start := i; end := IdentAt(line, i);
      IF column <= end THEN found := TRUE ELSE i := end END
    ELSE INC(i)  (* as finditer, which may start a name after a digit *)
    END
  END;
  IF ~found THEN RETURN FALSE END;
  w.name := Ropes.Substring(line, start, end - start); w.start := start; w.end := end;
  w.qualifier := NIL; w.onQualifier := FALSE;
  (* before: ([A-Za-z_][A-Za-z0-9_] * )\s*\.\s*$, not ending in ".." *)
  j := start;
  WHILE (j > 0) & (SkipBlanks(line, j - 1) = j) DO DEC(j) END;  (* back over blanks *)
  IF (j > 0) & (Ropes.Fetch(line, j - 1) = ".") & ~((j > 1) & (Ropes.Fetch(line, j - 2) = ".")) THEN
    k := j - 1;
    WHILE (k > 0) & (SkipBlanks(line, k - 1) = k) DO DEC(k) END;
    j := k;
    WHILE (j > 0) & IsIdentChar(Ropes.Fetch(line, j - 1)) DO DEC(j) END;
    WHILE (j < k) & ~IsLetter(Ropes.Fetch(line, j)) DO INC(j) END;  (* the match starts at a letter *)
    IF j < k THEN
      w.qualifier := Ropes.Substring(line, j, k - j);
      RETURN TRUE
    END
  END;
  (* after: \s*\.\s*([A-Za-z_][A-Za-z0-9_] * ), not starting with ".." *)
  j := SkipBlanks(line, end);
  IF (j < n) & (Ropes.Fetch(line, j) = ".") & ~((j + 1 < n) & (Ropes.Fetch(line, j + 1) = ".")) THEN
    k := SkipBlanks(line, j + 1);
    j := IdentAt(line, k);
    IF j > k THEN
      w.qualifier := w.name; w.name := Ropes.Substring(line, k, j - k); w.onQualifier := TRUE
    END
  END;
  RETURN TRUE
END WordAt;

(* -- types, for completion after "x.": records, their fields and
   type-bound procedures, by text *)

PROCEDURE SetDefault(out: RopeTables.Table; name: Rope; isType: BOOLEAN; at: LONGINT);
(* out.setdefault(name, (TYPE or VAR, at)) *)
VAR d: Declared;
BEGIN
  IF RopeTables.Find(out, name) = NIL THEN
    NEW(d); d.isType := isType; d.at := at; RopeTables.Put(out, name, d)
  END
END SetDefault;

PROCEDURE DeclaredIn*(tl: TokenList): RopeTables.Table;
(* declared: the types and variables tokens declares, each a Declared:
   whether a TYPE (else a VAR), and the index where its type starts;
   the first declaration of each name, so a module's own before those
   inside its procedures *)
VAR out: RopeTables.Table; n, k, j, i, depth, records: LONGINT;
    section, prev, w: Word12; step: BOOLEAN;
BEGIN
  out := RopeTables.New(NIL); n := tl.n;
  section := ""; depth := 0; records := 0; prev := none; k := 0;
  WHILE k < n DO
    w := tl.t[k].word; step := TRUE;
    IF (w = "(") OR (w = "[") OR (w = "{") THEN INC(depth)
    ELSIF (w = ")") OR (w = "]") OR (w = "}") THEN
      IF depth > 0 THEN DEC(depth) END
    ELSIF Kw(tl, k, "RECORD") THEN INC(records)
    ELSIF Kw(tl, k, "END") & (records > 0) THEN DEC(records)
    ELSIF (depth = 0) & (records = 0) & Kw(tl, k, "")
        & ((w = "CONST") OR (w = "TYPE") OR (w = "VAR") OR (w = "BEGIN") OR (w = "END") OR (w = "IMPORT")
          OR (w = "PROCEDURE") & ((prev = ";") OR (prev = none))) THEN
      (* a procedure's declaration; not a procedure type's PROCEDURE *)
      IF (w = "CONST") OR (w = "TYPE") OR (w = "VAR") THEN section := w ELSE section := "" END
    ELSIF ((section = "TYPE") OR (section = "VAR")) & (depth = 0) & (records = 0) & Nm(tl, k)
        & ((prev = ";") OR (prev = section) OR (prev = ",")) THEN
      j := k + 1;
      IF Mark(tl, j) THEN INC(j) END;
      IF (section = "TYPE") & T(tl, j, "=") THEN SetDefault(out, tl.t[k].text, TRUE, j + 1)
      ELSIF section = "VAR" THEN
        WHILE T(tl, j, ",") & Nm(tl, j + 1) DO
          INC(j, 2);
          IF Mark(tl, j) THEN INC(j) END
        END;
        IF T(tl, j, ":") THEN
          (* the names again, from k *)
          i := k;
          LOOP
            SetDefault(out, tl.t[i].text, FALSE, j + 1);
            INC(i);
            IF Mark(tl, i) THEN INC(i) END;
            IF T(tl, i, ",") & Nm(tl, i + 1) THEN INC(i) ELSE EXIT END
          END;
          k := j + 1; prev := ":"; step := FALSE
        END
      END
    END;
    IF step THEN prev := w; INC(k) END
  END;
  RETURN out
END DeclaredIn;

PROCEDURE TypeStart*(tl: TokenList; k: LONGINT): LONGINT;
(* type_start: tokens[k] names a variable, a field or a parameter: the
   index where its type starts, after the ":" that ends its list of
   names; -1 if there is none *)
VAR j: LONGINT;
BEGIN
  j := k + 1;
  WHILE T(tl, j, ",") OR Mark(tl, j) OR Nm(tl, j) DO INC(j) END;
  IF T(tl, j, ":") THEN RETURN j + 1 END;
  RETURN -1
END TypeStart;

PROCEDURE EnclosingRecord*(tl: TokenList; k: LONGINT): LONGINT;
(* enclosing_record: the index of the RECORD whose fields tokens[k] is
   among (not a record's nested in a field's type); -1 outside one *)
VAR depth, j: LONGINT;
BEGIN
  depth := 0;
  IF k > tl.n THEN k := tl.n END;
  FOR j := k - 1 TO 0 BY -1 DO
    IF Kw(tl, j, "END") THEN INC(depth)
    ELSIF Kw(tl, j, "RECORD") THEN
      IF depth = 0 THEN RETURN j END;
      DEC(depth)
    ELSIF (depth = 0) & NotInAType(tl, j) THEN RETURN -1
    END
  END;
  RETURN -1
END EnclosingRecord;

PROCEDURE AddField(VAR fs: Fields; name: Rope; exported: BOOLEAN; start: LONGINT; text: Rope);
VAR more: FieldArray; i: LONGINT;
BEGIN
  IF fs.f = NIL THEN NEW(fs.f, 8)
  ELSIF fs.n = LEN(fs.f^) THEN
    NEW(more, 2 * fs.n);
    FOR i := 0 TO fs.n - 1 DO more[i] := fs.f[i] END;
    fs.f := more
  END;
  fs.f[fs.n].name := name; fs.f[fs.n].exported := exported;
  fs.f[fs.n].typeStart := start; fs.f[fs.n].text := text;
  INC(fs.n)
END AddField;

PROCEDURE RecordFields*(tl: TokenList; j: LONGINT; VAR base: LONGINT; VAR fs: Fields);
(* record_fields: tokens[j] is RECORD: the index of its base type's
   name, -1 if it has none, and its fields *)
VAR k, first, start, end, i: LONGINT; typ: Rope; bd: Ropes.Builder;
BEGIN
  fs.n := 0; k := j + 1; base := -1;
  IF T(tl, k, "(") THEN base := k + 1; k := SkipGroup(tl, k) END;
  LOOP
    IF ~In(tl, k) OR Kw(tl, k, "END") THEN EXIT END;
    IF T(tl, k, ";") THEN INC(k)
    ELSE
      first := k;
      WHILE Nm(tl, k) OR T(tl, k, ",") OR Mark(tl, k) DO INC(k) END;
      IF ~T(tl, k, ":") THEN EXIT END;  (* being written *)
      start := k + 1;
      end := TypeEnd(tl, start);
      typ := TypeText(tl, start);
      FOR i := first TO k - 1 DO
        IF Nm(tl, i) THEN
          Ropes.StartBuilder(bd); Ropes.PutRope(bd, tl.t[i].text);
          IF Mark(tl, i + 1) THEN Ropes.PutRope(bd, tl.t[i + 1].text) END;
          Ropes.PutString(bd, ": "); Ropes.PutRope(bd, typ);
          AddField(fs, tl.t[i].text, Mark(tl, i + 1), start, Ropes.Built(bd))
        END
      END;
      k := end
    END
  END
END RecordFields;

PROCEDURE TypeBound*(tl: TokenList; receivers: RopeTables.Table; VAR bs: Bounds);
(* type_bound: the type-bound procedures whose receiver's type is one
   of receivers (a table of names): their bodies' headings, or else
   their forward ones *)
VAR n, k, j, end, i, names, last, h, depth: LONGINT; more: BoundArray; dup: BOOLEAN;
BEGIN
  IF bs.b = NIL THEN NEW(bs.b, 8) END;
  bs.n := 0; n := tl.n;
  FOR k := 0 TO n - 1 DO
    IF Kw(tl, k, "PROCEDURE") THEN
      j := k + 1;
      IF T(tl, j, "^") THEN INC(j) END;
      IF T(tl, j, "(") THEN
        end := SkipGroup(tl, j);
        names := 0; last := -1;
        FOR i := j + 1 TO end - 2 DO
          IF Nm(tl, i) THEN INC(names); last := i END
        END;
        IF (names >= 2) & (RopeTables.Find(receivers, tl.t[last].text) # NIL) & Nm(tl, end) THEN
          depth := 0; h := end + 1;
          LOOP
            IF h >= n THEN EXIT END;
            IF T(tl, h, "(") THEN INC(depth)
            ELSIF T(tl, h, ")") THEN DEC(depth)
            ELSIF (depth = 0) & (T(tl, h, ";") OR Kw(tl, h, "")) THEN EXIT
            END;
            INC(h)
          END;
          dup := FALSE;  (* out.setdefault *)
          FOR i := 0 TO bs.n - 1 DO
            IF Ropes.Equal(bs.b[i].name, tl.t[end].text) THEN dup := TRUE END
          END;
          IF ~dup THEN
            IF bs.n = LEN(bs.b^) THEN
              NEW(more, 2 * bs.n);
              FOR i := 0 TO bs.n - 1 DO more[i] := bs.b[i] END;
              bs.b := more
            END;
            bs.b[bs.n].name := tl.t[end].text;
            bs.b[bs.n].exported := Mark(tl, end + 1);
            bs.b[bs.n].heading := TextOf(tl, k, h);
            INC(bs.n)
          END
        END
      END
    END
  END
END TypeBound;

PROCEDURE ArrayDimensions*(tl: TokenList; j: LONGINT; VAR dims, element: LONGINT): BOOLEAN;
(* array_dimensions: tokens[j] is ARRAY: how many indexes it takes, and
   the index of its element type, after OF; FALSE without the OF *)
VAR k, depth: LONGINT;
BEGIN
  k := j + 1; dims := 1; depth := 0;
  WHILE In(tl, k) & ~((depth = 0) & Kw(tl, k, "OF")) DO
    IF T(tl, k, "(") OR T(tl, k, "[") THEN INC(depth)
    ELSIF T(tl, k, ")") OR T(tl, k, "]") THEN DEC(depth)
    ELSIF T(tl, k, ",") & (depth = 0) THEN INC(dims)
    END;
    INC(k)
  END;
  element := k + 1;
  RETURN k < tl.n
END ArrayDimensions;

END PlsScanner.
