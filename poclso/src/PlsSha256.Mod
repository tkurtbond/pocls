MODULE PlsSha256; (* SHA-256 (FIPS 180-4), for the cache's keys *)

(* Ported from pocls/poc.py at fdb3ce5: hashlib.sha256 and _hash.

   A word is an INTEGER, 32 bits under -OC; its bits are worked on as a
   SET, and it is added through LONGINT, MOD 2^32, so that no INTEGER
   ever overflows. *)

IMPORT SYSTEM, Ropes;

CONST
  Two32 = 100000000H;

TYPE
  State* = RECORD
    h: ARRAY 8 OF INTEGER;
    block: ARRAY 64 OF CHAR;
    n: LONGINT;      (* bytes in block *)
    total: LONGINT   (* bytes written *)
  END;

VAR
  k: ARRAY 64 OF INTEGER;

PROCEDURE Word(x: LONGINT): INTEGER;
(* x MOD 2^32 as a word *)
BEGIN
  x := x MOD Two32;
  IF x >= 80000000H THEN DEC(x, Two32) END;
  RETURN SHORT(x)
END Word;

PROCEDURE Unsigned(w: INTEGER): LONGINT;
VAR x: LONGINT;
BEGIN
  x := w;
  IF x < 0 THEN INC(x, Two32) END;
  RETURN x
END Unsigned;

PROCEDURE Add(a, b: INTEGER): INTEGER;
VAR x, y: LONGINT;
BEGIN x := a; y := b; RETURN Word(x + y)
END Add;

PROCEDURE Bits(w: INTEGER): SET;
BEGIN RETURN SYSTEM.VAL(SET, w)
END Bits;

PROCEDURE FromBits(s: SET): INTEGER;
BEGIN RETURN SYSTEM.VAL(INTEGER, s)
END FromBits;

PROCEDURE Rotr(w: INTEGER; n: INTEGER): INTEGER;
BEGIN RETURN SYSTEM.ROT(w, -n)
END Rotr;

PROCEDURE Shr(w: INTEGER; n: INTEGER): INTEGER;
BEGIN RETURN SYSTEM.LSH(w, -n)
END Shr;

PROCEDURE Compress(VAR s: State);
VAR
  w: ARRAY 64 OF INTEGER;
  a, b, c, d, e, f, g, h, t1, t2, s0, s1: INTEGER;
  i: INTEGER;
BEGIN
  FOR i := 0 TO 15 DO
    w[i] := Word(ORD(s.block[4*i]) * 1000000H + ORD(s.block[4*i+1]) * 10000H
      + ORD(s.block[4*i+2]) * 100H + ORD(s.block[4*i+3]))
  END;
  FOR i := 16 TO 63 DO
    s0 := FromBits(Bits(Rotr(w[i-15], 7)) / Bits(Rotr(w[i-15], 18)) / Bits(Shr(w[i-15], 3)));
    s1 := FromBits(Bits(Rotr(w[i-2], 17)) / Bits(Rotr(w[i-2], 19)) / Bits(Shr(w[i-2], 10)));
    w[i] := Add(Add(w[i-16], s0), Add(w[i-7], s1))
  END;
  a := s.h[0]; b := s.h[1]; c := s.h[2]; d := s.h[3];
  e := s.h[4]; f := s.h[5]; g := s.h[6]; h := s.h[7];
  FOR i := 0 TO 63 DO
    s1 := FromBits(Bits(Rotr(e, 6)) / Bits(Rotr(e, 11)) / Bits(Rotr(e, 25)));
    t1 := FromBits((Bits(e) * Bits(f)) / ((-Bits(e)) * Bits(g)));
    t1 := Add(Add(Add(h, s1), Add(t1, k[i])), w[i]);
    s0 := FromBits(Bits(Rotr(a, 2)) / Bits(Rotr(a, 13)) / Bits(Rotr(a, 22)));
    t2 := FromBits((Bits(a) * Bits(b)) / (Bits(a) * Bits(c)) / (Bits(b) * Bits(c)));
    t2 := Add(s0, t2);
    h := g; g := f; f := e; e := Add(d, t1);
    d := c; c := b; b := a; a := Add(t1, t2)
  END;
  s.h[0] := Add(s.h[0], a); s.h[1] := Add(s.h[1], b);
  s.h[2] := Add(s.h[2], c); s.h[3] := Add(s.h[3], d);
  s.h[4] := Add(s.h[4], e); s.h[5] := Add(s.h[5], f);
  s.h[6] := Add(s.h[6], g); s.h[7] := Add(s.h[7], h)
END Compress;

PROCEDURE Init*(VAR s: State);
BEGIN
  s.h[0] := Word(06A09E667H); s.h[1] := Word(0BB67AE85H);
  s.h[2] := Word(03C6EF372H); s.h[3] := Word(0A54FF53AH);
  s.h[4] := Word(0510E527FH); s.h[5] := Word(09B05688CH);
  s.h[6] := Word(01F83D9ABH); s.h[7] := Word(05BE0CD19H);
  s.n := 0; s.total := 0
END Init;

PROCEDURE WriteChar*(VAR s: State; ch: CHAR);
BEGIN
  s.block[s.n] := ch; INC(s.n); INC(s.total);
  IF s.n = 64 THEN Compress(s); s.n := 0 END
END WriteChar;

PROCEDURE WriteBytes*(VAR s: State; VAR buf: ARRAY OF CHAR; start, len: LONGINT);
(* buf[start .. start+len-1], a block at a time (E8) *)
VAR i, m: LONGINT;
BEGIN
  INC(s.total, len);
  WHILE len > 0 DO
    m := 64 - s.n;
    IF m > len THEN m := len END;
    FOR i := 0 TO m - 1 DO s.block[s.n + i] := buf[start + i] END;
    INC(s.n, m); INC(start, m); DEC(len, m);
    IF s.n = 64 THEN Compress(s); s.n := 0 END
  END
END WriteBytes;

PROCEDURE WriteString*(VAR s: State; str: ARRAY OF CHAR);
(* str up to its 0X *)
VAR i: LONGINT;
BEGIN
  i := 0;
  WHILE (i < LEN(str)) & (str[i] # 0X) DO WriteChar(s, str[i]); INC(i) END
END WriteString;

PROCEDURE WriteRope*(VAR s: State; r: Ropes.Rope);
(* 4 KB at a time through Ropes.Blit, not a character at a time through
   an iterator: hashing was most of poclso's own time indexing (E8) *)
VAR buf: ARRAY 4096 OF CHAR; i, n, m: LONGINT;
BEGIN
  n := Ropes.Length(r); i := 0;
  WHILE i < n DO
    m := n - i;
    IF m > LEN(buf) THEN m := LEN(buf) END;
    Ropes.Blit(r, i, buf, 0, m);
    WriteBytes(s, buf, 0, m);
    INC(i, m)
  END
END WriteRope;

PROCEDURE Digest*(VAR s: State; VAR out: ARRAY OF CHAR);
(* The 32 bytes of the digest into out; s is spent. *)
VAR bits: LONGINT; i: INTEGER; x: LONGINT;
BEGIN
  bits := s.total * 8;
  WriteChar(s, 80X);
  WHILE s.n # 56 DO WriteChar(s, 0X) END;
  FOR i := 7 TO 0 BY -1 DO
    WriteChar(s, CHR(SYSTEM.LSH(bits, -8 * i) MOD 256))
  END;
  FOR i := 0 TO 7 DO
    x := Unsigned(s.h[i]);
    out[4*i] := CHR(x DIV 1000000H MOD 256);
    out[4*i+1] := CHR(x DIV 10000H MOD 256);
    out[4*i+2] := CHR(x DIV 100H MOD 256);
    out[4*i+3] := CHR(x MOD 256)
  END
END Digest;

PROCEDURE Hex*(VAR s: State): Ropes.Rope;
(* The digest as 64 lower-case hexadecimal digits, as hexdigest gives it. *)
CONST digits = "0123456789abcdef";
VAR d: ARRAY 32 OF CHAR; out: ARRAY 65 OF CHAR; i: INTEGER; hex: ARRAY 17 OF CHAR;
BEGIN
  hex := digits;
  Digest(s, d);
  FOR i := 0 TO 31 DO
    out[2*i] := hex[ORD(d[i]) DIV 16];
    out[2*i+1] := hex[ORD(d[i]) MOD 16]
  END;
  out[64] := 0X;
  RETURN Ropes.FromString(out)
END Hex;

PROCEDURE K(i: INTEGER; x: LONGINT);
BEGIN k[i] := Word(x)
END K;

BEGIN
  K(0, 0428A2F98H); K(1, 071374491H); K(2, 0B5C0FBCFH); K(3, 0E9B5DBA5H);
  K(4, 03956C25BH); K(5, 059F111F1H); K(6, 0923F82A4H); K(7, 0AB1C5ED5H);
  K(8, 0D807AA98H); K(9, 012835B01H); K(10, 0243185BEH); K(11, 0550C7DC3H);
  K(12, 072BE5D74H); K(13, 080DEB1FEH); K(14, 09BDC06A7H); K(15, 0C19BF174H);
  K(16, 0E49B69C1H); K(17, 0EFBE4786H); K(18, 00FC19DC6H); K(19, 0240CA1CCH);
  K(20, 02DE92C6FH); K(21, 04A7484AAH); K(22, 05CB0A9DCH); K(23, 076F988DAH);
  K(24, 0983E5152H); K(25, 0A831C66DH); K(26, 0B00327C8H); K(27, 0BF597FC7H);
  K(28, 0C6E00BF3H); K(29, 0D5A79147H); K(30, 006CA6351H); K(31, 014292967H);
  K(32, 027B70A85H); K(33, 02E1B2138H); K(34, 04D2C6DFCH); K(35, 053380D13H);
  K(36, 0650A7354H); K(37, 0766A0ABBH); K(38, 081C2C92EH); K(39, 092722C85H);
  K(40, 0A2BFE8A1H); K(41, 0A81A664BH); K(42, 0C24B8B70H); K(43, 0C76C51A3H);
  K(44, 0D192E819H); K(45, 0D6990624H); K(46, 0F40E3585H); K(47, 0106AA070H);
  K(48, 019A4C116H); K(49, 01E376C08H); K(50, 02748774CH); K(51, 034B0BCB5H);
  K(52, 0391C0CB3H); K(53, 04ED8AA4AH); K(54, 05B9CCA4FH); K(55, 0682E6FF3H);
  K(56, 0748F82EEH); K(57, 078A5636FH); K(58, 084C87814H); K(59, 08CC70208H);
  K(60, 090BEFFFAH); K(61, 0A4506CEBH); K(62, 0BEF9A3F7H); K(63, 0C67178F2H)
END PlsSha256.
