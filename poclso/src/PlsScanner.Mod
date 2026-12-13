MODULE PlsScanner; (* Oberon-2 text, scanned, not parsed *)

(* Ported from pocls/oberon.py at fdb3ce5: the tokenizer, header and
   word_at. Like oberon.py, it must never fail on half-typed text.
   Columns are 0-based bytes, not characters as in oberon.py: only ASCII
   counts in Oberon's names, numbers and symbols, so they differ only
   in where a token is, never in what. The rest of oberon.py (outline,
   completion contexts) is D4.6a. *)

IMPORT Ropes;

CONST
  (* Token.kind *)
  ident* = 0; number* = 1; string* = 2; symbol* = 3;

TYPE
  Rope = Ropes.Rope;

  Token* = RECORD
    kind*: INTEGER;
    text*: Rope;
    line*, column*, endLine*, endColumn*: LONGINT
  END;

  Tokens = POINTER TO ARRAY OF Token;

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

  Scanner* = RECORD
    text: Rope;
    it: Ropes.Iterator;
    i, n, line, lineStart: LONGINT
  END;

VAR keywords: Rope;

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

PROCEDURE IsKeywordText*(r: Rope): BOOLEAN;
CONST Words = " ARRAY BEGIN BY CASE CONST DIV DO ELSE ELSIF END EXIT FOR IF IMPORT IN IS LOOP MOD MODULE NIL OF OR POINTER PROCEDURE RECORD REPEAT RETURN THEN TO TYPE UNTIL VAR WHILE WITH ";
VAR c: Ropes.Chars; i, n: LONGINT;
BEGIN
  IF keywords = NIL THEN keywords := Ropes.FromString(Words) END;
  n := Ropes.Length(r);
  IF (n < 2) OR (n > 9) THEN RETURN FALSE END;
  FOR i := 0 TO n - 1 DO
    IF (Ropes.Fetch(r, i) < "A") OR (Ropes.Fetch(r, i) > "Z") THEN RETURN FALSE END
  END;
  c := Ropes.ToChars(Ropes.PrependString(" ", Ropes.AppendChar(r, " ")));
  RETURN Ropes.Find(keywords, c^, 0) >= 0
END IsKeywordText;

PROCEDURE IsKeyword*(VAR t: Token; word: ARRAY OF CHAR): BOOLEAN;
(* is_keyword(t, word); word "" for any keyword *)
BEGIN
  RETURN (t.kind = ident) & IsKeywordText(t.text) & ((word = "") OR Ropes.EqualString(t.text, word))
END IsKeyword;

PROCEDURE IsName*(VAR t: Token): BOOLEAN;
BEGIN RETURN (t.kind = ident) & ~IsKeywordText(t.text)
END IsName;

(* -- the tokenizer *)

PROCEDURE Start*(VAR s: Scanner; text: Rope);
BEGIN
  s.text := text; s.n := Ropes.Length(text); s.i := 0; s.line := 0; s.lineStart := 0;
  s.it := Ropes.NewIterator(text, 0)
END Start;

PROCEDURE At(VAR s: Scanner; j: LONGINT): CHAR;
(* text[j], 0X past its end *)
BEGIN
  IF j >= s.n THEN RETURN 0X END;
  IF s.it.Pos() # j THEN s.it.Goto(j) END;
  RETURN s.it.Get()
END At;

PROCEDURE Next*(VAR s: Scanner; VAR t: Token): BOOLEAN;
(* The next token, comments (nested) left out; FALSE at the end *)
VAR c, d, q: CHAR; j, depth, eol: LONGINT;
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
  t.line := s.line; t.endLine := s.line; t.column := s.i - s.lineStart;
  IF (c = 22X) OR (c = "'") THEN
    q := c; j := s.i + 1;
    WHILE (j < s.n) & (At(s, j) # q) & (At(s, j) # 0AX) DO INC(j) END;
    IF (j >= s.n) OR (At(s, j) # q) THEN DEC(j) END;  (* unterminated: to the end of the line *)
    t.kind := string
  ELSIF IsLetter(c) THEN
    j := s.i + 1;
    WHILE IsIdentChar(At(s, j)) DO INC(j) END;
    DEC(j); t.kind := ident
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
    d := At(s, s.i + 1); j := s.i;
    IF (c = ":") & (d = "=") OR (c = "<") & (d = "=") OR (c = ">") & (d = "=") OR (c = ".") & (d = ".") THEN
      INC(j)
    END;
    t.kind := symbol
  END;
  (* the token is text[s.i .. j] *)
  t.text := Ropes.Substring(s.text, s.i, j + 1 - s.i);
  t.endColumn := j + 1 - s.lineStart;
  s.i := j + 1;
  RETURN TRUE
END Next;

PROCEDURE Is(VAR t: Token; sym: ARRAY OF CHAR): BOOLEAN;
BEGIN RETURN (t.kind # string) & Ropes.EqualString(t.text, sym)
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

PROCEDURE ParseHeader*(text: Rope; VAR h: Header);
(* header(text): MODULE name; IMPORT a, b := c; ... as far as it goes,
   scanning only up to the IMPORT list's ";" or the first other keyword *)
VAR s: Scanner; toks, more: Tokens;
    n, k, i: LONGINT; imports: BOOLEAN;
BEGIN
  h.name := NIL; h.imports := NIL; h.count := 0;
  Start(s, text);
  NEW(toks, 64); n := 0; imports := FALSE;
  LOOP
    IF n = LEN(toks^) THEN
      NEW(more, 2 * n);
      FOR i := 0 TO n - 1 DO more[i] := toks[i] END;
      toks := more
    END;
    IF ~Next(s, toks[n]) THEN EXIT END;
    INC(n);
    IF (toks[n - 1].kind = ident) & IsKeywordText(toks[n - 1].text) THEN
      IF Ropes.EqualString(toks[n - 1].text, "IMPORT") THEN imports := TRUE
      ELSIF ~Ropes.EqualString(toks[n - 1].text, "MODULE") THEN EXIT
      END
    ELSIF imports & Is(toks[n - 1], ";") THEN EXIT
    END
  END;
  (* parse_header *)
  k := 0;
  IF (k < n) & IsKeyword(toks[k], "MODULE") THEN
    INC(k);
    IF (k < n) & IsName(toks[k]) THEN h.name := toks[k].text; h.nameToken := toks[k]; INC(k) END
  END;
  WHILE (k < n) & Is(toks[k], ";") DO INC(k) END;
  IF ~((k < n) & IsKeyword(toks[k], "IMPORT")) THEN RETURN END;
  INC(k);
  WHILE (k < n) & ~Is(toks[k], ";") & ~IsKeyword(toks[k], "") DO
    IF IsName(toks[k]) THEN
      IF (k + 2 < n) & Is(toks[k + 1], ":=") & IsName(toks[k + 2]) THEN
        AddImport(h, toks[k], toks[k + 2]); INC(k, 3)
      ELSE AddImport(h, toks[k], toks[k]); INC(k)
      END
    ELSE INC(k)
    END
  END
END ParseHeader;

(* -- the word at a position *)

PROCEDURE SkipBlanks(line: Rope; i: LONGINT): LONGINT;
(* the first column from i that is not white space (\s) *)
VAR c: CHAR;
BEGIN
  WHILE i < Ropes.Length(line) DO
    c := Ropes.Fetch(line, i);
    IF (c # " ") & (c # 09X) & (c # 0DX) & (c # 0AX) & (c # 0BX) & (c # 0CX) THEN RETURN i END;
    INC(i)
  END;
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

END PlsScanner.
