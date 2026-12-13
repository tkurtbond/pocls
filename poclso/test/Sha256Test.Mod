MODULE Sha256Test; (* PlsSha256 against FIPS 180-4's examples *)

(* With file names as arguments, it prints each file's digest instead,
   one line each, for test/sha256-compare.py to compare with hashlib's. *)

IMPORT Args, Out, Ropes, UnixFiles, UnixErrors, PlsSha256, Check;

PROCEDURE HexOf(s: ARRAY OF CHAR): Ropes.Rope;
VAR st: PlsSha256.State;
BEGIN
  PlsSha256.Init(st); PlsSha256.WriteString(st, s);
  RETURN PlsSha256.Hex(st)
END HexOf;

PROCEDURE Vectors;
VAR st: PlsSha256.State; i: LONGINT; r: Ropes.Rope;
BEGIN
  Check.Check(Ropes.EqualString(HexOf(""),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"), "empty");
  Check.Check(Ropes.EqualString(HexOf("abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), "abc");
  Check.Check(Ropes.EqualString(HexOf("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"), "448 bits");
  Check.Check(Ropes.EqualString(
    HexOf("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"),
    "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"), "896 bits");
  PlsSha256.Init(st);
  FOR i := 1 TO 1000000 DO PlsSha256.WriteChar(st, "a") END;
  Check.Check(Ropes.EqualString(PlsSha256.Hex(st),
    "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"), "a million a's");
  r := Ropes.FromString("abc");
  PlsSha256.Init(st); PlsSha256.WriteRope(st, r);
  Check.Check(Ropes.EqualString(PlsSha256.Hex(st),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), "abc as a rope");
  Check.Summary
END Vectors;

PROCEDURE Files;
VAR
  i: INTEGER; name: ARRAY 4096 OF CHAR; fd, n: LONGINT;
  buf: ARRAY 4096 OF CHAR; err: UnixErrors.Error; st: PlsSha256.State;
BEGIN
  FOR i := 1 TO Args.argc - 1 DO
    Args.Get(i, name);
    IF UnixFiles.OpenRead(name, {}, fd, err) THEN
      PlsSha256.Init(st);
      WHILE UnixFiles.Read(fd, buf, 0, LEN(buf), n, err) & (n > 0) DO
        PlsSha256.WriteBytes(st, buf, 0, n)
      END;
      UnixFiles.Close(fd);
      Ropes.Write(PlsSha256.Hex(st)); Out.Ln
    ELSE
      Out.String("cannot read "); Out.String(name); Out.Ln
    END
  END
END Files;

BEGIN
  IF Args.argc > 1 THEN Files ELSE Vectors END
END Sha256Test.
