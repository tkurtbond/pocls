MODULE PlsPositions; (* Columns: poc's, poclso's and the client's *)

(* Ported from pocls/positions.py at fdb3ce5.

   poc counts columns from 1, in bytes. poclso counts them from 0, also
   in bytes (pocls counts characters: its strings are Python's). The
   client counts from 0 in the position encoding agreed at initialize:
   utf-8 (bytes) when the client offers it, else utf-16 (code units).

   A byte that is not part of a UTF-8 character (a Latin-1 file) counts
   as one character and one code unit, as pocls's "surrogateescape"
   makes it. *)

IMPORT SYSTEM, Ropes, Utf8;

CONST
  utf8* = 0; utf16* = 1; utf32* = 2;

TYPE Rope = Ropes.Rope;

PROCEDURE EncodingOf*(name: Rope): INTEGER;
BEGIN
  IF Ropes.EqualString(name, "utf-8") THEN RETURN utf8
  ELSIF Ropes.EqualString(name, "utf-32") THEN RETURN utf32
  ELSE RETURN utf16
  END
END EncodingOf;

PROCEDURE Step(VAR s: ARRAY OF CHAR; i, n: LONGINT; VAR next: LONGINT; VAR units: INTEGER): BOOLEAN;
(* The character at s[i], i < n: next is past it, units its UTF-16 code
   units; FALSE, with next = i + 1 and units 1, for a byte that is not
   part of one *)
VAR j: LONGINT; r: SYSTEM.INT32;
BEGIN
  j := i;
  IF Utf8.Decode(s, j, r) & (j <= n) THEN
    next := j;
    IF r > 0FFFFH THEN units := 2 ELSE units := 1 END;
    RETURN TRUE
  END;
  next := i + 1; units := 1;
  RETURN FALSE
END Step;

PROCEDURE ToClient*(line: Rope; column: LONGINT; encoding: INTEGER): LONGINT;
(* poclso's column (a byte offset) → the client's *)
VAR s: Ropes.Chars; i, n, next, count: LONGINT; units: INTEGER; ok: BOOLEAN;
BEGIN
  n := Ropes.Length(line);
  IF column > n THEN column := n END;
  IF column < 0 THEN column := 0 END;
  IF encoding = utf8 THEN RETURN column END;
  s := Ropes.ToChars(line);
  i := 0; count := 0;
  WHILE i < column DO
    ok := Step(s^, i, n, next, units);
    IF next > column THEN   (* in the middle of a character: its bytes *)
      INC(count, column - i); i := column
    ELSE
      IF encoding = utf32 THEN INC(count) ELSE INC(count, units) END;
      i := next
    END
  END;
  RETURN count
END ToClient;

PROCEDURE FromClient*(line: Rope; column: LONGINT; encoding: INTEGER): LONGINT;
(* The client's column → poclso's: the first character at or past it *)
VAR s: Ropes.Chars; i, n, next, count: LONGINT; units: INTEGER; ok: BOOLEAN;
BEGIN
  n := Ropes.Length(line);
  s := Ropes.ToChars(line);
  i := 0; count := 0;
  WHILE i < n DO
    IF count >= column THEN RETURN i END;
    ok := Step(s^, i, n, next, units);
    IF encoding = utf8 THEN INC(count, next - i)
    ELSIF encoding = utf32 THEN INC(count)
    ELSE INC(count, units)
    END;
    i := next
  END;
  RETURN n
END FromClient;

PROCEDURE PocToColumn*(line: Rope; column: LONGINT): LONGINT;
(* poc's 1-based byte column → poclso's: past as many characters of line
   as the bytes before it make, each byte of a character cut short
   counting as one, as pocls's decode of those bytes does *)
VAR s: Ropes.Chars; i, n, end, next, chars, k: LONGINT; units: INTEGER; ok: BOOLEAN;
BEGIN
  n := Ropes.Length(line);
  end := column - 1;
  IF end < 0 THEN end := 0 ELSIF end > n THEN end := n END;
  (* Unlike pocls, bytes all ASCII before the column, as they mostly
     are, are the characters, so that nothing is copied (E9) *)
  i := 0;
  WHILE (i < end) & (Ropes.Fetch(line, i) < 80X) DO INC(i) END;
  IF i = end THEN RETURN end END;
  s := Ropes.ToChars(line);
  i := 0; chars := 0;
  WHILE i < end DO
    ok := Step(s^, i, n, next, units);
    IF next > end THEN INC(chars, end - i); i := end
    ELSE INC(chars); i := next
    END
  END;
  (* the byte offset of character number chars of the whole line *)
  i := 0; k := 0;
  WHILE (k < chars) & (i < n) DO
    ok := Step(s^, i, n, next, units); i := next; INC(k)
  END;
  RETURN i
END PocToColumn;

PROCEDURE SplitLines*(text: Rope): Ropes.Pieces;
(* The lines of text, without their ends ("\r\n" or "\n"): "a\n" gives
   two, "a" and "" *)
VAR p: Ropes.Pieces; i, n: LONGINT;
BEGIN
  p := Ropes.SplitArray(text, 0AX);
  FOR i := 0 TO LEN(p^) - 1 DO
    n := Ropes.Length(p[i]);
    IF (n > 0) & (Ropes.Fetch(p[i], n - 1) = 0DX) THEN p[i] := Ropes.Substring(p[i], 0, n - 1) END
  END;
  RETURN p
END SplitLines;

END PlsPositions.
