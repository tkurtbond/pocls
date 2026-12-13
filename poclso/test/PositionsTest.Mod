MODULE PositionsTest; (* PlsPositions, PlsPaths and PlsUris *)

(* The positions part is ported from pocls/tests/test_positions.py at
   fdb3ce5, with poclso's columns (bytes) for pocls's (characters). The
   paths and URIs are checked against what Python's os.path and pocls's
   uri_to_path and path_to_uri give. *)

IMPORT Ropes, PlsPositions, PlsPaths, PlsUris, Check;

TYPE Rope = Ropes.Rope;

PROCEDURE R(s: ARRAY OF CHAR): Rope;
BEGIN RETURN Ropes.FromString(s)
END R;

PROCEDURE Ascii;
BEGIN
  Check.Check(PlsPositions.ToClient(R("abc"), 2, PlsPositions.utf16) = 2, "ascii: to utf-16");
  Check.Check(PlsPositions.FromClient(R("abc"), 2, PlsPositions.utf8) = 2, "ascii: from utf-8");
  Check.Check(PlsPositions.PocToColumn(R("	x := 1"), 2) = 1, "ascii: a tab is one column");
END Ascii;

PROCEDURE Wide;
VAR line: Rope; x, c: LONGINT; enc: INTEGER; s: ARRAY 64 OF CHAR;
BEGIN
  (* s := "é𝄞"; x, the é two bytes and the 𝄞 four, one UTF-16 surrogate pair *)
  s := 's := "';
  line := Ropes.FromString(s);
  line := Ropes.AppendChar(line, 0C3X); line := Ropes.AppendChar(line, 0A9X);
  line := Ropes.AppendChar(line, 0F0X); line := Ropes.AppendChar(line, 09DX);
  line := Ropes.AppendChar(line, 084X); line := Ropes.AppendChar(line, 09EX);
  line := Ropes.AppendString(line, '"; x');
  x := Ropes.IndexChar(line, "x", 0);
  Check.Check(x = 6 + 6 + 3, "wide: x's byte column");
  Check.Check(PlsPositions.ToClient(line, x, PlsPositions.utf8) = x, "wide: to utf-8");
  Check.Check(PlsPositions.ToClient(line, x, PlsPositions.utf16) = 6 + 3 + 3, "wide: to utf-16");
  Check.Check(PlsPositions.ToClient(line, x, PlsPositions.utf32) = 6 + 2 + 3, "wide: to utf-32");
  FOR enc := PlsPositions.utf8 TO PlsPositions.utf32 DO
    c := PlsPositions.ToClient(line, x, enc);
    Check.Check(PlsPositions.FromClient(line, c, enc) = x, "wide: there and back")
  END;
  Check.Check(PlsPositions.PocToColumn(line, x + 1) = x, "wide: poc counts bytes from 1");
  (* a column inside the 𝄞 *)
  Check.Check(PlsPositions.FromClient(line, 6 + 2, PlsPositions.utf16) = 6 + 2 + 4,
    "wide: inside a surrogate pair, the character after it")
END Wide;

PROCEDURE Latin1;
VAR line: Rope; x: LONGINT;
BEGIN
  line := Ropes.AppendChar(R("(* caf"), 0E9X);
  line := Ropes.AppendString(line, " *) x");
  x := Ropes.IndexChar(line, "x", 0);
  Check.Check(PlsPositions.PocToColumn(line, 12) = x, "latin1: poc's column");
  Check.Check(PlsPositions.ToClient(line, x, PlsPositions.utf16) = x, "latin1: a byte is one unit");
  Check.Check(PlsPositions.FromClient(line, x, PlsPositions.utf16) = x, "latin1: and back")
END Latin1;

PROCEDURE SplitLines;
VAR text: Rope; p: Ropes.Pieces;
BEGIN
  text := Ropes.AppendChar(R("a"), 0DX); text := Ropes.AppendChar(text, 0AX);
  text := Ropes.AppendChar(Ropes.AppendString(text, "b"), 0AX);
  text := Ropes.AppendString(text, "c");
  p := PlsPositions.SplitLines(text);
  Check.Check((LEN(p^) = 3) & Ropes.EqualString(p[0], "a") & Ropes.EqualString(p[1], "b")
    & Ropes.EqualString(p[2], "c"), "split_lines");
  p := PlsPositions.SplitLines(Ropes.AppendChar(R("a"), 0AX));
  Check.Check((LEN(p^) = 2) & (Ropes.Length(p[1]) = 0), "split_lines: a last empty line")
END SplitLines;

PROCEDURE Norm(in, out: ARRAY OF CHAR);
VAR label: ARRAY 64 OF CHAR;
BEGIN
  label := "normpath "; Ropes.ToString(Ropes.AppendString(R(label), in), label);
  Check.Check(Ropes.EqualString(PlsPaths.Normpath(R(in)), out), label)
END Norm;

PROCEDURE Split(in, dir, base, root, ext: ARRAY OF CHAR);
VAR label: ARRAY 64 OF CHAR; p: Rope;
BEGIN
  Ropes.ToString(Ropes.AppendString(R("dirname, basename, splitext "), in), label);
  p := R(in);
  Check.Check(Ropes.EqualString(PlsPaths.Dirname(p), dir) & Ropes.EqualString(PlsPaths.Basename(p), base)
    & Ropes.EqualString(PlsPaths.Root(p), root) & Ropes.EqualString(PlsPaths.Ext(p), ext), label)
END Split;

PROCEDURE Paths;
BEGIN
  Norm("", "."); Norm(".", "."); Norm("/", "/"); Norm("//", "//"); Norm("///", "/");
  Norm("a/b/../c", "a/c"); Norm("/../a", "/a"); Norm("../../a", "../../a");
  Norm("a/./b//c/", "a/b/c"); Norm("//a/b", "//a/b"); Norm("///a//b/", "/a/b");
  Norm("a/..", "."); Norm("/a/b/..", "/a"); Norm("x/../../y", "../y");
  Split("/a/b.Mod", "/a", "b.Mod", "/a/b", ".Mod");
  Split("b", "", "b", "b", "");
  Split("/a/", "/a", "", "/a/", "");
  Split("/", "/", "", "/", "");
  Split("a/b/", "a/b", "", "a/b/", "");
  Split("//x", "//", "x", "//x", "");
  Split(".bashrc", "", ".bashrc", ".bashrc", "");
  Split("a.b.c", "", "a.b.c", "a.b", ".c");
  Split("/x/.hidden", "/x", ".hidden", "/x/.hidden", "");
  Split("/x/..e", "/x", "..e", "/x/..e", "");
  Check.Check(Ropes.EqualString(PlsPaths.Join(R("/a"), R("b")), "/a/b"), "join");
  Check.Check(Ropes.EqualString(PlsPaths.Join(R("/a/"), R("b")), "/a/b"), "join after a /");
  Check.Check(Ropes.EqualString(PlsPaths.Join(R("/a"), R("/b")), "/b"), "join an absolute path");
  Check.Check(Ropes.EqualString(PlsPaths.Join(NIL, R("b")), "b"), "join to nothing");
  Check.Check(PlsPaths.IsAbs(PlsPaths.Abspath(R("x"))), "abspath");
  Check.Check(Ropes.EqualString(PlsPaths.Abspath(R("/a/./b/..")), "/a"), "abspath normalizes")
END Paths;

PROCEDURE ToPath(uri, path: ARRAY OF CHAR; ok: BOOLEAN);
VAR label: ARRAY 64 OF CHAR; p: Rope; got: BOOLEAN;
BEGIN
  Ropes.ToString(Ropes.AppendString(R("uri_to_path "), uri), label);
  got := PlsUris.ToPath(R(uri), p);
  Check.Check((got = ok) & (~ok OR Ropes.EqualString(p, path)), label)
END ToPath;

PROCEDURE FromPath(path: Rope; uri: ARRAY OF CHAR);
BEGIN
  Check.Check(Ropes.EqualString(PlsUris.FromPath(path), uri), "path_to_uri")
END FromPath;

PROCEDURE Uris;
VAR p: Rope;
BEGIN
  ToPath("file:///home/x/a%20b.Mod", "/home/x/a b.Mod", TRUE);
  ToPath("FILE://host/x?q#f", "/x", TRUE);
  ToPath("http://x/y", "", FALSE);
  ToPath("file:///a/./b/../c", "/a/c", TRUE);
  ToPath("file:///x%zz%41", "/x%zzA", TRUE);
  ToPath("file:///a%2Fb", "/a/b", TRUE);
  ToPath("Fi+le:/x", "", FALSE);
  p := Ropes.AppendChar(Ropes.AppendChar(R("/a b/"), 0C3X), 0A9X);
  FromPath(Ropes.AppendString(p, ".Mod"), "file:///a%20b/%C3%A9.Mod");
  FromPath(R("/x/A_b.c-d~e/f%g"), "file:///x/A_b.c-d~e/f%25g");
  FromPath(R("/q?#&+"), "file:///q%3F%23%26%2B")
END Uris;

BEGIN
  Ascii; Wide; Latin1; SplitLines; Paths; Uris;
  Check.Summary
END PositionsTest.
