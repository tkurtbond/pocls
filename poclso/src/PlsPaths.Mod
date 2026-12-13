MODULE PlsPaths; (* File paths, as Python's os.path has them on POSIX *)

(* Ported from pocls/poc.py at fdb3ce5: what poc.py and server.py use of
   os.path (join, dirname, basename, splitext, normpath, abspath,
   expanduser), over ropes. A path is bytes, as poc and the system take
   it; the empty rope is NIL. *)

IMPORT Platform, Ropes, UnixFiles, UnixErrors;

TYPE Rope = Ropes.Rope;

PROCEDURE IsAbs*(p: Rope): BOOLEAN;
BEGIN RETURN (Ropes.Length(p) > 0) & (Ropes.Fetch(p, 0) = "/")
END IsAbs;

PROCEDURE Join*(a, b: Rope): Rope;
(* os.path.join(a, b) *)
BEGIN
  IF IsAbs(b) OR (Ropes.Length(a) = 0) THEN RETURN b
  ELSIF Ropes.Fetch(a, Ropes.Length(a) - 1) = "/" THEN RETURN Ropes.Cat(a, b)
  ELSE RETURN Ropes.CatSep(a, "/", b)
  END
END Join;

PROCEDURE JoinString*(a: Rope; b: ARRAY OF CHAR): Rope;
BEGIN RETURN Join(a, Ropes.FromString(b))
END JoinString;

PROCEDURE Basename*(p: Rope): Rope;
VAR i: LONGINT;
BEGIN
  i := Ropes.RIndexChar(p, "/", Ropes.Length(p));
  RETURN Ropes.Substring(p, i + 1, Ropes.Length(p) - i - 1)
END Basename;

PROCEDURE Dirname*(p: Rope): Rope;
(* os.path.dirname: what is before the last "/", without the "/"s that
   end it unless it is all "/"s *)
VAR i, n: LONGINT; head: Rope;
BEGIN
  i := Ropes.RIndexChar(p, "/", Ropes.Length(p));
  head := Ropes.Substring(p, 0, i + 1);
  n := Ropes.Length(head);
  WHILE (n > 0) & (Ropes.Fetch(head, n - 1) = "/") DO DEC(n) END;
  IF n > 0 THEN head := Ropes.Substring(head, 0, n) END;
  RETURN head
END Dirname;

PROCEDURE ExtStart(p: Rope): LONGINT;
(* Where os.path.splitext's extension starts in p; Length(p) if none:
   the last ".", in the last name, after something else than "."s *)
VAR slash, dot, i: LONGINT;
BEGIN
  slash := Ropes.RIndexChar(p, "/", Ropes.Length(p));
  dot := Ropes.RIndexChar(p, ".", Ropes.Length(p));
  IF dot > slash THEN
    i := slash + 1;
    WHILE (i < dot) & (Ropes.Fetch(p, i) = ".") DO INC(i) END;
    IF i < dot THEN RETURN dot END
  END;
  RETURN Ropes.Length(p)
END ExtStart;

PROCEDURE Ext*(p: Rope): Rope;
(* os.path.splitext(p)[1]: ".Mod" *)
VAR i: LONGINT;
BEGIN
  i := ExtStart(p);
  RETURN Ropes.Substring(p, i, Ropes.Length(p) - i)
END Ext;

PROCEDURE Root*(p: Rope): Rope;
(* os.path.splitext(p)[0] *)
BEGIN RETURN Ropes.Substring(p, 0, ExtStart(p))
END Root;

PROCEDURE Normpath*(p: Rope): Rope;
(* os.path.normpath: no "." names, no "x/..", no doubled "/"; "//" at
   the start stays, as POSIX leaves its meaning open *)
VAR
  parts, out: Ropes.Pieces; i, n, slashes: LONGINT; part, r: Rope;
BEGIN
  IF Ropes.Length(p) = 0 THEN RETURN Ropes.FromString(".") END;
  slashes := 0;
  IF IsAbs(p) THEN
    slashes := 1;
    IF Ropes.HasPrefix(p, "//") & ~Ropes.HasPrefix(p, "///") THEN slashes := 2 END
  END;
  parts := Ropes.SplitArray(p, "/");
  NEW(out, LEN(parts^));
  n := 0;
  FOR i := 0 TO LEN(parts^) - 1 DO
    part := parts[i];
    IF (Ropes.Length(part) = 0) OR Ropes.EqualString(part, ".") THEN
      (* skipped *)
    ELSIF ~Ropes.EqualString(part, "..")
        OR ((slashes = 0) & ((n = 0) OR Ropes.EqualString(out[n - 1], ".."))) THEN
      out[n] := part; INC(n)
    ELSIF n > 0 THEN
      DEC(n)
    END
  END;
  r := Ropes.Join(out, 0, n, "/");
  IF slashes = 1 THEN r := Ropes.PrependString("/", r)
  ELSIF slashes = 2 THEN r := Ropes.PrependString("//", r)
  END;
  IF Ropes.Length(r) = 0 THEN r := Ropes.FromString(".") END;
  RETURN r
END Normpath;

PROCEDURE Cwd*(): Rope;
VAR d: ARRAY 4096 OF CHAR; err: UnixErrors.Error;
BEGIN
  IF UnixFiles.CurrentDirectory(d, err) THEN RETURN Ropes.FromString(d) END;
  RETURN Ropes.FromString("/")
END Cwd;

PROCEDURE Abspath*(p: Rope): Rope;
BEGIN
  IF ~IsAbs(p) THEN p := Join(Cwd(), p) END;
  RETURN Normpath(p)
END Abspath;

PROCEDURE Getenv*(name: ARRAY OF CHAR): Rope;
(* The environment variable's value; NIL if it has none (or is empty) *)
VAR v: ARRAY 8192 OF CHAR;
BEGIN
  IF Platform.getEnv(name, v) THEN RETURN Ropes.FromString(v) END;
  RETURN NIL
END Getenv;

PROCEDURE Expanduser*(p: Rope): Rope;
(* "~" and "~/x" with $HOME; "~user" is left as it is (os.path.expanduser
   asks the password file) *)
VAR home: Rope; n: LONGINT;
BEGIN
  IF Ropes.EqualString(p, "~") OR Ropes.HasPrefix(p, "~/") THEN
    home := Getenv("HOME");
    IF home # NIL THEN
      n := Ropes.Length(home);
      WHILE (n > 0) & (Ropes.Fetch(home, n - 1) = "/") DO DEC(n) END;
      home := Ropes.Substring(home, 0, n);
      p := Ropes.Cat(home, Ropes.Substring(p, 1, Ropes.Length(p) - 1));
      IF Ropes.Length(p) = 0 THEN p := Ropes.FromString("/") END
    END
  END;
  RETURN p
END Expanduser;

END PlsPaths.
