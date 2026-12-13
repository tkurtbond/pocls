MODULE PlsUris; (* file: URIs and paths *)

(* Ported from pocls/server.py at fdb3ce5: uri_to_path and path_to_uri.

   One difference: Python's unquote decodes the bytes of %XX as UTF-8,
   putting U+FFFD for bytes that are not; here they are kept as they
   are, as the path they name has them. *)

IMPORT Ropes, PlsPaths;

TYPE Rope = Ropes.Rope;

PROCEDURE IsAlpha(ch: CHAR): BOOLEAN;
BEGIN RETURN (ch >= "A") & (ch <= "Z") OR (ch >= "a") & (ch <= "z")
END IsAlpha;

PROCEDURE IsDigit(ch: CHAR): BOOLEAN;
BEGIN RETURN (ch >= "0") & (ch <= "9")
END IsDigit;

PROCEDURE HexValue(ch: CHAR): INTEGER;
(* -1 if ch is no hexadecimal digit *)
BEGIN
  IF IsDigit(ch) THEN RETURN ORD(ch) - ORD("0")
  ELSIF (ch >= "A") & (ch <= "F") THEN RETURN ORD(ch) - ORD("A") + 10
  ELSIF (ch >= "a") & (ch <= "f") THEN RETURN ORD(ch) - ORD("a") + 10
  ELSE RETURN -1
  END
END HexValue;

PROCEDURE Unquote*(r: Rope): Rope;
(* %XX as the byte it stands for; a "%" not followed by two hexadecimal
   digits stays *)
VAR b: Ropes.Builder; i, n: LONGINT; ch: CHAR; hi, lo: INTEGER;
BEGIN
  Ropes.StartBuilder(b);
  n := Ropes.Length(r); i := 0;
  WHILE i < n DO
    ch := Ropes.Fetch(r, i);
    IF (ch = "%") & (i + 2 < n) THEN
      hi := HexValue(Ropes.Fetch(r, i + 1)); lo := HexValue(Ropes.Fetch(r, i + 2));
      IF (hi >= 0) & (lo >= 0) THEN
        Ropes.PutChar(b, CHR(hi * 16 + lo)); INC(i, 3)
      ELSE
        Ropes.PutChar(b, ch); INC(i)
      END
    ELSE
      Ropes.PutChar(b, ch); INC(i)
    END
  END;
  RETURN Ropes.Built(b)
END Unquote;

PROCEDURE ToPath*(uri: Rope; VAR path: Rope): BOOLEAN;
(* The absolute path of a file: URI, as urlparse and unquote give it;
   FALSE for another scheme *)
VAR i, n, start, stop: LONGINT; ch: CHAR; ok: BOOLEAN;
BEGIN
  path := NIL;
  n := Ropes.Length(uri);
  i := Ropes.IndexChar(uri, ":", 0);
  IF (i <= 0) OR ~IsAlpha(Ropes.Fetch(uri, 0)) THEN RETURN FALSE END;
  ok := TRUE;
  FOR start := 0 TO i - 1 DO
    ch := Ropes.Fetch(uri, start);
    IF ~(IsAlpha(ch) OR IsDigit(ch) OR (ch = "+") OR (ch = "-") OR (ch = ".")) THEN ok := FALSE END
  END;
  IF ~ok OR ~Ropes.EqualNoCase(Ropes.Substring(uri, 0, i), Ropes.FromString("file")) THEN
    RETURN FALSE
  END;
  start := i + 1;
  IF Ropes.MatchAt(uri, start, "//") THEN   (* the authority: skipped *)
    INC(start, 2);
    WHILE (start < n) & (Ropes.Fetch(uri, start) # "/") & (Ropes.Fetch(uri, start) # "?")
        & (Ropes.Fetch(uri, start) # "#") DO
      INC(start)
    END
  END;
  stop := start;
  WHILE (stop < n) & (Ropes.Fetch(uri, stop) # "?") & (Ropes.Fetch(uri, stop) # "#") DO INC(stop) END;
  path := PlsPaths.Abspath(Unquote(Ropes.Substring(uri, start, stop - start)));
  RETURN TRUE
END ToPath;

PROCEDURE FromPath*(path: Rope): Rope;
(* "file://" and the absolute path, each byte but letters, digits and
   "_.-~/" as %XX, as pathlib's as_uri gives it *)
CONST hex = "0123456789ABCDEF";
VAR b: Ropes.Builder; i: LONGINT; ch: CHAR; digits: ARRAY 17 OF CHAR;
BEGIN
  digits := hex;
  Ropes.StartBuilder(b);
  Ropes.PutString(b, "file://");
  FOR i := 0 TO Ropes.Length(path) - 1 DO
    ch := Ropes.Fetch(path, i);
    IF IsAlpha(ch) OR IsDigit(ch) OR (ch = "_") OR (ch = ".") OR (ch = "-") OR (ch = "~") OR (ch = "/") THEN
      Ropes.PutChar(b, ch)
    ELSE
      Ropes.PutChar(b, "%");
      Ropes.PutChar(b, digits[ORD(ch) DIV 16]);
      Ropes.PutChar(b, digits[ORD(ch) MOD 16])
    END
  END;
  RETURN Ropes.Built(b)
END FromPath;

END PlsUris.
