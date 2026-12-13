MODULE PlsFiles; (* Files and directories, by path *)

(* Ported from pocls/poc.py at fdb3ce5: what poc.py does with open(),
   os.makedirs, shutil.rmtree, os.listdir, os.path.isfile and isdir,
   and _file_hash. A path is a rope; it must hold no 0X. *)

IMPORT Ropes, UnixFiles, UnixErrors, PlsPaths, PlsSha256;

CONST BufLen = 65536;

TYPE Rope = Ropes.Rope;

VAR buf: ARRAY BufLen OF CHAR;

PROCEDURE Kind(path: Rope): INTEGER;
(* UnixFiles.regular, directory, other; 0 if there is nothing there *)
VAR c: Ropes.Chars; info: UnixFiles.Info; err: UnixErrors.Error;
BEGIN
  IF Ropes.Length(path) = 0 THEN RETURN 0 END;
  c := Ropes.ToChars(path);
  IF UnixFiles.Status(c^, info, err) THEN RETURN info.kind END;
  RETURN 0
END Kind;

PROCEDURE IsFile*(path: Rope): BOOLEAN;
BEGIN RETURN Kind(path) = UnixFiles.regular
END IsFile;

PROCEDURE IsDir*(path: Rope): BOOLEAN;
BEGIN RETURN Kind(path) = UnixFiles.directory
END IsDir;

PROCEDURE Read*(path: Rope; VAR text: Rope): BOOLEAN;
(* The whole of the file at path; FALSE if it cannot be read *)
VAR c: Ropes.Chars; fd, n: LONGINT; err: UnixErrors.Error; ok: BOOLEAN;
BEGIN
  text := NIL;
  IF Ropes.Length(path) = 0 THEN RETURN FALSE END;
  c := Ropes.ToChars(path);
  IF ~UnixFiles.OpenRead(c^, {}, fd, err) THEN RETURN FALSE END;
  LOOP
    ok := UnixFiles.Read(fd, buf, 0, BufLen, n, err);
    IF ~ok OR (n = 0) THEN EXIT END;
    text := Ropes.Cat(text, Ropes.FromSubchars(buf, 0, n))
  END;
  UnixFiles.Close(fd);
  IF ~ok THEN text := NIL END;
  RETURN ok
END Read;

PROCEDURE WriteAll(fd: LONGINT; VAR s: ARRAY OF CHAR; len: LONGINT): BOOLEAN;
VAR pos, n: LONGINT; err: UnixErrors.Error;
BEGIN
  pos := 0;
  WHILE pos < len DO
    IF ~UnixFiles.Write(fd, s, pos, len - pos, n, err) THEN RETURN FALSE END;
    INC(pos, n)
  END;
  RETURN TRUE
END WriteAll;

PROCEDURE WriteMode*(path: Rope; text: Rope; mode: LONGINT): BOOLEAN;
(* Writes text to the file at path, made with mode if it is new; FALSE
   if it cannot. *)
VAR c, t: Ropes.Chars; fd: LONGINT; err: UnixErrors.Error; ok: BOOLEAN;
BEGIN
  c := Ropes.ToChars(path);
  IF ~UnixFiles.OpenWrite(c^, {UnixFiles.create, UnixFiles.truncate}, mode, fd, err) THEN
    RETURN FALSE
  END;
  t := Ropes.ToChars(text);
  ok := WriteAll(fd, t^, Ropes.Length(text));
  UnixFiles.Close(fd);
  RETURN ok
END WriteMode;

PROCEDURE Write*(path: Rope; text: Rope): BOOLEAN;
BEGIN RETURN WriteMode(path, text, 438) (* 666 octal *)
END Write;

PROCEDURE Rename*(from, to: Rope): BOOLEAN;
VAR a, b: Ropes.Chars; err: UnixErrors.Error;
BEGIN
  a := Ropes.ToChars(from); b := Ropes.ToChars(to);
  RETURN UnixFiles.Rename(a^, b^, err)
END Rename;

PROCEDURE Remove*(path: Rope): BOOLEAN;
VAR c: Ropes.Chars; err: UnixErrors.Error;
BEGIN
  c := Ropes.ToChars(path);
  RETURN UnixFiles.Remove(c^, err)
END Remove;

PROCEDURE MakeDirs*(path: Rope): BOOLEAN;
(* os.makedirs(path, exist_ok=True) *)
VAR c: Ropes.Chars; err: UnixErrors.Error; parent: Rope;
BEGIN
  IF (Ropes.Length(path) = 0) OR IsDir(path) THEN RETURN TRUE END;
  parent := PlsPaths.Dirname(path);
  IF ~Ropes.Equal(parent, path) & ~MakeDirs(parent) THEN RETURN FALSE END;
  c := Ropes.ToChars(path);
  RETURN UnixFiles.MakeDirectory(c^, 511, err) (* 777 octal *) OR IsDir(path)
END MakeDirs;

PROCEDURE Less(a, b: Rope): BOOLEAN;
BEGIN RETURN Ropes.Compare(a, b) < 0
END Less;

PROCEDURE List*(dir: Rope; VAR names: Ropes.PieceList): BOOLEAN;
(* The names in dir, sorted; FALSE if it cannot be read.  A list, not
   an array: an empty directory would need an array of no elements,
   which NEW refuses *)
VAR c: Ropes.Chars; d: UnixFiles.Directory; err: UnixErrors.Error;
    name: ARRAY UnixFiles.NameLen OF CHAR;
BEGIN
  Ropes.ClearList(names);
  IF Ropes.Length(dir) = 0 THEN RETURN FALSE END;
  c := Ropes.ToChars(dir);
  IF ~UnixFiles.OpenDirectory(c^, {}, d, err) THEN RETURN FALSE END;
  WHILE UnixFiles.NextName(d, name, err) & (name[0] # 0X) DO
    Ropes.AppendPiece(names, Ropes.FromString(name))
  END;
  UnixFiles.CloseDirectory(d);
  Ropes.SortList(names, Less);
  RETURN TRUE
END List;

PROCEDURE RemoveTree*(path: Rope);
(* shutil.rmtree(path, ignore_errors=True): links are removed, not
   followed *)
VAR c: Ropes.Chars; info: UnixFiles.Info; err: UnixErrors.Error; names: Ropes.PieceList;
    i: LONGINT; ok: BOOLEAN;
BEGIN
  IF Ropes.Length(path) = 0 THEN RETURN END;
  c := Ropes.ToChars(path);
  IF ~UnixFiles.LinkStatus(c^, info, err) THEN RETURN END;
  IF info.kind = UnixFiles.directory THEN
    IF List(path, names) THEN
      FOR i := 0 TO names.n - 1 DO RemoveTree(PlsPaths.Join(path, names.items[i])) END
    END;
    ok := UnixFiles.RemoveDirectory(c^, err)
  ELSE ok := UnixFiles.Remove(c^, err)
  END
END RemoveTree;

PROCEDURE Hash*(path: Rope): Rope;
(* _file_hash: the SHA-256 of the file's bytes and a 0X, in hex; NIL if
   it cannot be read *)
VAR text: Rope; s: PlsSha256.State;
BEGIN
  IF ~Read(path, text) THEN RETURN NIL END;
  PlsSha256.Init(s); PlsSha256.WriteRope(s, text); PlsSha256.WriteChar(s, 0X);
  RETURN PlsSha256.Hex(s)
END Hash;

END PlsFiles.
