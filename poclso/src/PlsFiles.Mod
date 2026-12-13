MODULE PlsFiles; (* Files and directories, by path *)

(* Ported from pocls/poc.py at fdb3ce5: what poc.py does with open(),
   os.makedirs, shutil.rmtree, os.listdir, os.path.isfile and isdir,
   os.path.realpath and shutil.which, and _file_hash, file_stamp and
   _listdir. A path is a rope; it must hold no 0X. *)

IMPORT Ropes, RopeTables, Instants, Clocks, UnixFiles, UnixErrors, PlsPaths, PlsSha256;

CONST
  BufLen = 65536;
  PathLen = 4096;
  (* _RECENT: a stamp or listing made this soon (ns) after its file or
     directory changed is not trusted: a change within the same tick of
     a coarse clock would not change the time *)
  Recent = 2000000000;

TYPE
  Rope = Ropes.Rope;

  (* file_stamp: what says whether a file has changed *)
  Stamp* = RECORD
    mtime*, size*, inode*: HUGEINT    (* the time in ns *)
  END;

  Listing = POINTER TO RECORD (RopeTables.EntryDesc)
    mtime: HUGEINT; names: Ropes.PieceList
  END;

  Hashed = POINTER TO RECORD (RopeTables.EntryDesc)
    stamp: Stamp; hash: Rope
  END;

VAR
  buf: ARRAY BufLen OF CHAR;
  listings: RopeTables.Table;   (* _listings: directory -> its Listing *)
  hashes: RopeTables.Table;     (* path -> Hashed: Hash's last result for it (E8) *)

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

PROCEDURE NowNs(): HUGEINT;
(* time.time_ns() *)
VAR t: Instants.Instant;
BEGIN
  Clocks.Now(t);
  RETURN t.seconds * 1000000000 + t.nanosecond
END NowNs;

PROCEDURE Mtime(VAR info: UnixFiles.Info): HUGEINT;
BEGIN RETURN info.modified * 1000000000 + info.modifiedNs
END Mtime;

PROCEDURE Stat*(path: Rope; VAR s: Stamp): BOOLEAN;
(* os.stat: the file's modification time, size and inode; FALSE if
   there is nothing there *)
VAR c: Ropes.Chars; info: UnixFiles.Info; err: UnixErrors.Error;
BEGIN
  IF Ropes.Length(path) = 0 THEN RETURN FALSE END;
  c := Ropes.ToChars(path);
  IF ~UnixFiles.Status(c^, info, err) THEN RETURN FALSE END;
  s.mtime := Mtime(info); s.size := info.size; s.inode := info.inode;
  RETURN TRUE
END Stat;

PROCEDURE GetStamp*(path: Rope; VAR s: Stamp): BOOLEAN;
(* file_stamp: FALSE if the file cannot be read or changed too recently
   for its time to tell *)
BEGIN RETURN Stat(path, s) & (NowNs() - s.mtime >= Recent)
END GetStamp;

PROCEDURE SameStamp*(VAR a, b: Stamp): BOOLEAN;
BEGIN RETURN (a.mtime = b.mtime) & (a.size = b.size) & (a.inode = b.inode)
END SameStamp;

PROCEDURE ListKept*(dir: Rope; VAR names: Ropes.PieceList);
(* _listdir: the names in dir, sorted, none if it cannot be read; a
   listing is kept until the directory's time changes, as a project's
   modules list the same directories again and again *)
VAR c: Ropes.Chars; info: UnixFiles.Info; err: UnixErrors.Error; e: RopeTables.Entry;
    l: Listing; mtime: HUGEINT;
BEGIN
  Ropes.ClearList(names);
  IF Ropes.Length(dir) = 0 THEN RETURN END;
  c := Ropes.ToChars(dir);
  e := RopeTables.Find(listings, dir);
  IF ~UnixFiles.Status(c^, info, err) THEN
    IF e # NIL THEN RopeTables.Remove(e) END;
    RETURN
  END;
  mtime := Mtime(info);
  IF (e # NIL) & (e(Listing).mtime = mtime) THEN names := e(Listing).names; RETURN END;
  IF ~List(dir, names) THEN
    IF e # NIL THEN RopeTables.Remove(e) END;
    RETURN
  END;
  IF NowNs() - mtime >= Recent THEN
    NEW(l); l.mtime := mtime; l.names := names; RopeTables.Put(listings, dir, l)
  ELSIF e # NIL THEN RopeTables.Remove(e)
  END
END ListKept;

PROCEDURE Realpath*(path: Rope): Rope;
(* os.path.realpath, for a path that is there; NIL if it is not *)
VAR c: Ropes.Chars; real: ARRAY PathLen OF CHAR; err: UnixErrors.Error;
BEGIN
  IF Ropes.Length(path) = 0 THEN RETURN NIL END;
  c := Ropes.ToChars(path);
  IF UnixFiles.Resolve(c^, real, err) THEN RETURN Ropes.FromString(real) END;
  RETURN NIL
END Realpath;

PROCEDURE Executable(path: Rope): BOOLEAN;
VAR c: Ropes.Chars;
BEGIN
  IF Ropes.Length(path) = 0 THEN RETURN FALSE END;
  c := Ropes.ToChars(path);
  RETURN UnixFiles.Executable(c^)
END Executable;

PROCEDURE Which*(command: Rope): Rope;
(* shutil.which: command itself if it names a directory, else the first
   on $PATH (os.defpath without one) that one may run; NIL if none *)
VAR path, found: Rope; dirs: Ropes.Pieces; i: LONGINT;
BEGIN
  IF Ropes.Length(command) = 0 THEN RETURN NIL END;
  IF Ropes.IndexChar(command, "/", 0) >= 0 THEN
    IF Executable(command) THEN RETURN command END;
    RETURN NIL
  END;
  path := PlsPaths.Getenv("PATH");
  IF path = NIL THEN path := Ropes.FromString(":/bin:/usr/bin") END;
  dirs := Ropes.SplitArray(path, ":");
  FOR i := 0 TO LEN(dirs^) - 1 DO
    found := PlsPaths.Join(dirs[i], command);
    IF Executable(found) THEN RETURN found END
  END;
  RETURN NIL
END Which;

PROCEDURE Hash*(path: Rope): Rope;
(* _file_hash: the SHA-256 of the file's bytes and a 0X, in hex; NIL if
   it cannot be read.  Unlike pocls, a file's hash is kept while its
   stamp is unchanged and older than two seconds, as ListKept keeps a
   listing: a check hashes the .sym of every library module it imports
   (E8) *)
VAR text: Rope; s: PlsSha256.State; st: Stamp; stable: BOOLEAN; e: RopeTables.Entry; h: Hashed;
BEGIN
  stable := GetStamp(path, st);
  e := RopeTables.Find(hashes, path);
  IF stable & (e # NIL) & SameStamp(e(Hashed).stamp, st) THEN RETURN e(Hashed).hash END;
  IF ~Read(path, text) THEN
    IF (e # NIL) & RopeTables.Delete(hashes, path) THEN END;
    RETURN NIL
  END;
  PlsSha256.Init(s); PlsSha256.WriteRope(s, text); PlsSha256.WriteChar(s, 0X);
  NEW(h); h.hash := PlsSha256.Hex(s);
  IF stable THEN h.stamp := st; RopeTables.Put(hashes, path, h)
  ELSIF (e # NIL) & RopeTables.Delete(hashes, path) THEN
  END;
  RETURN h.hash
END Hash;

BEGIN
  listings := RopeTables.New(NIL); hashes := RopeTables.New(NIL)

END PlsFiles.
