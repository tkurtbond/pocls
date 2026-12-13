MODULE PlsSymbols; (* What the outline and workspace symbols take from poc's name index *)

(* Ported from pocls/server.py at 8b9110c (D4.7): _inner_declarations,
   _add_fields, and the part of Server._ends that reads the index. The
   index gives each record's fields and where each procedure and record
   ends, which the scanner can only guess; the scanner gives the rest.
   Positions are poclso's, as in PlsScanner and PlsIndex. *)

IMPORT Ropes, RopeTables, PlsScanner, PlsIndex;

TYPE
  Rope = Ropes.Rope;

  (* _inner_declarations: a declaration, its symbol kind and container *)
  Inner* = RECORD
    decl*: PlsIndex.Decl;
    kind*: INTEGER;
    container*: Rope
  END;
  InnerArray* = POINTER TO ARRAY OF Inner;
  Inners* = RECORD i*: InnerArray; n*: LONGINT END;

  Around = RECORD start, end: LONGINT; name: Rope END;   (* Key'd *)
  AroundArray = POINTER TO ARRAY OF Around;

  Place = POINTER TO RECORD (RopeTables.EntryDesc) symbol: PlsScanner.Symbol END;
  Ending = POINTER TO RECORD (RopeTables.EntryDesc) end: PlsScanner.Pos END;

PROCEDURE Arounds(ix: PlsIndex.Index; VAR a: AroundArray; VAR n: LONGINT);
(* the declarations with a place and an end, (start, end, name), sorted *)
VAR i, j: LONGINT; d: PlsIndex.Decl; t: Around;
BEGIN
  NEW(a, ix.nd + 1); n := 0;
  FOR i := 0 TO ix.nd - 1 DO
    d := ix.decls[i];
    IF (d.span # NIL) & d.hasEnd THEN
      a[n].start := PlsIndex.Key(d.span.line, d.span.start);
      a[n].end := PlsIndex.Key(d.endLine, d.endCol);
      a[n].name := d.name;
      j := n; INC(n);
      WHILE (j > 0) & ((a[j - 1].start > a[j].start)
                       OR (a[j - 1].start = a[j].start) & (a[j - 1].end > a[j].end)) DO
        t := a[j]; a[j] := a[j - 1]; a[j - 1] := t; DEC(j)
      END
    END
  END
END Arounds;

PROCEDURE AddInner(VAR r: Inners; d: PlsIndex.Decl; kind: INTEGER; container: Rope);
VAR more: InnerArray; i: LONGINT;
BEGIN
  IF r.i = NIL THEN NEW(r.i, 16); r.n := 0
  ELSIF r.n = LEN(r.i^) THEN
    NEW(more, 2 * r.n);
    FOR i := 0 TO r.n - 1 DO more[i] := r.i[i] END;
    r.i := more
  END;
  r.i[r.n].decl := d; r.i[r.n].kind := kind; r.i[r.n].container := container; INC(r.n)
END AddInner;

PROCEDURE InnerDeclarations*(ix: PlsIndex.Index; module: Rope; VAR r: Inners);
(* _inner_declarations: each field in ix, and each procedure, constant
   and type declared in a procedure, with its symbol kind and container:
   the module, then each procedure and record it is in, by the name of
   the procedure, or of the type, variable or field declared with the
   record (as the index gives where they end), joined by "." *)
VAR a: AroundArray; n, i, j, at: LONGINT; d: PlsIndex.Decl; kind: INTEGER; b: Ropes.Builder;
BEGIN
  r.n := 0;
  Arounds(ix, a, n);
  FOR i := 0 TO ix.nd - 1 DO
    d := ix.decls[i];
    kind := -1;
    IF d.span = NIL THEN
    ELSIF d.kind = "field" THEN kind := PlsScanner.fieldKind
    ELSIF d.scope # PlsIndex.none THEN
      IF d.kind = "proc" THEN kind := PlsScanner.functionKind
      ELSIF d.kind = "const" THEN kind := PlsScanner.constantKind
      ELSIF d.kind = "type" THEN
        IF d.hasEnd THEN kind := PlsScanner.structKind   (* a record type *)
        ELSE kind := PlsScanner.classKind
        END
      END
    END;
    IF kind >= 0 THEN
      at := PlsIndex.Key(d.span.line, d.span.start);
      Ropes.StartBuilder(b); Ropes.PutRope(b, module);
      FOR j := 0 TO n - 1 DO
        IF (a[j].start < at) & (at < a[j].end) THEN
          Ropes.PutChar(b, "."); Ropes.PutRope(b, a[j].name)
        END
      END;
      AddInner(r, d, kind, Ropes.Built(b))
    END
  END
END InnerDeclarations;

PROCEDURE PlaceKey(line, col: LONGINT): Rope;
BEGIN RETURN Ropes.FromInt(PlsIndex.Key(line, col))
END PlaceKey;

PROCEDURE Collect(places: RopeTables.Table; s: PlsScanner.Symbol);
VAR p: Place; c: PlsScanner.Symbol;
BEGIN
  NEW(p); p.symbol := s; RopeTables.Put(places, PlaceKey(s.nameStart.line, s.nameStart.col), p);
  c := s.children;
  WHILE c # NIL DO Collect(places, c); c := c.next END
END Collect;

PROCEDURE AddFields*(module: PlsScanner.Symbol; ix: PlsIndex.Index);
(* _add_fields: put the fields ix declares into the outline module, each
   under the symbol of the type, variable or field whose record has it
   (where the index says the record ends), with its type as written; a
   field whose record has no symbol (a record of a pointer type's, a
   parameter's) is left out *)
VAR places: RopeTables.Table; a: AroundArray; n, i, j, at, holder, k: LONGINT;
    fields: PlsIndex.Decls; nf: LONGINT; d, t: PlsIndex.Decl; e: RopeTables.Entry;
    parent, field: PlsScanner.Symbol; tl: PlsScanner.TokenList; decl, detail: Rope; p: Place;
BEGIN
  places := RopeTables.New(NIL); Collect(places, module);
  Arounds(ix, a, n);
  tl := PlsIndex.Tokens(ix);
  NEW(fields, ix.nd + 1); nf := 0;
  FOR i := 0 TO ix.nd - 1 DO
    d := ix.decls[i];
    IF (d.kind = "field") & (d.span # NIL) THEN
      fields[nf] := d; j := nf; INC(nf);
      WHILE (j > 0) & ((fields[j - 1].span.line > d.span.line)
                       OR (fields[j - 1].span.line = d.span.line) & (fields[j - 1].span.start > d.span.start)) DO
        t := fields[j]; fields[j] := fields[j - 1]; fields[j - 1] := t; DEC(j)
      END
    END
  END;
  FOR i := 0 TO nf - 1 DO
    d := fields[i];
    at := PlsIndex.Key(d.span.line, d.span.start);
    holder := -1;
    FOR j := 0 TO n - 1 DO
      IF (a[j].start < at) & (at < a[j].end) & ((holder < 0) OR (a[j].start > holder)) THEN
        holder := a[j].start
      END
    END;
    parent := NIL;
    IF holder >= 0 THEN
      e := RopeTables.Find(places, Ropes.FromInt(holder));
      IF e # NIL THEN parent := e(Place).symbol END
    END;
    IF parent # NIL THEN
      k := PlsIndex.TokenAt(ix, d.span.line, d.span.start);
      decl := NIL;
      IF k >= 0 THEN decl := PlsScanner.DeclarationText(tl, k, "field") END;
      detail := NIL;
      IF decl # NIL THEN
        j := Ropes.Find(decl, ": ", 0);
        IF j >= 0 THEN detail := Ropes.Substring(decl, j + 2, Ropes.Length(decl) - j - 2) END
      END;
      IF (detail # NIL) & (Ropes.Length(detail) = 0) THEN detail := NIL END;
      NEW(field);
      field.name := d.name; field.kind := PlsScanner.fieldKind; field.detail := detail;
      field.start.line := d.span.line; field.start.col := d.span.start;
      field.end.line := d.span.line; field.end.col := d.span.end;
      field.nameStart := field.start; field.nameEnd := field.end;
      field.exported := (d.mark = "*") OR (d.mark = "-");
      field.mark := NIL;
      IF field.exported THEN field.mark := Ropes.AppendChar(NIL, d.mark) END;
      field.children := NIL; field.next := NIL; field.count := 0;
      PlsScanner.AddChild(parent, field);   (* the fields in order: no sort *)
      NEW(p); p.symbol := field; RopeTables.Put(places, Ropes.FromInt(at), p)
    END
  END
END AddFields;

PROCEDURE After(ix: PlsIndex.Index; line, col: LONGINT; named: BOOLEAN; VAR end: PlsScanner.Pos): BOOLEAN;
(* _ends' after: the END at (line, col), and the name after it if
   named, ends where *)
VAR k: LONGINT; tl: PlsScanner.TokenList;
BEGIN
  tl := PlsIndex.Tokens(ix);
  k := PlsIndex.TokenAt(ix, line, col);
  IF (k < 0) OR ~PlsScanner.IsKeyword(tl.t[k], "END") THEN RETURN FALSE END;
  IF named & (k + 1 < tl.n) & PlsScanner.IsName(tl.t[k + 1]) THEN INC(k) END;
  end.line := tl.t[k].endLine; end.col := tl.t[k].endColumn;
  RETURN TRUE
END After;

PROCEDURE SetEnds(s: PlsScanner.Symbol; ends: RopeTables.Table);
VAR e: RopeTables.Entry; c: PlsScanner.Symbol;
BEGIN
  e := RopeTables.Find(ends, PlaceKey(s.nameStart.line, s.nameStart.col));
  IF e # NIL THEN s.end := e(Ending).end END;
  c := s.children;
  WHILE c # NIL DO SetEnds(c, ends); c := c.next END
END SetEnds;

PROCEDURE ApplyEnds*(module: PlsScanner.Symbol; ix: PlsIndex.Index);
(* Server._ends, applied: where each declaration under module ends, by
   ix, a procedure after its END and the name that follows it, a type,
   variable or field declared with a record of its own after the
   record's END; the module after its END and name *)
VAR ends: RopeTables.Table; i: LONGINT; d: PlsIndex.Decl; end: PlsScanner.Pos; en: Ending;
    c: PlsScanner.Symbol;
BEGIN
  ends := RopeTables.New(NIL);
  FOR i := 0 TO ix.nd - 1 DO
    d := ix.decls[i];
    IF ((d.kind = "proc") OR (d.kind = "method") OR (d.kind = "type") OR (d.kind = "var")
        OR (d.kind = "field")) & (d.span # NIL) & d.hasEnd
       & After(ix, d.endLine, d.endCol, (d.kind = "proc") OR (d.kind = "method"), end) THEN
      NEW(en); en.end := end; RopeTables.Put(ends, PlaceKey(d.span.line, d.span.start), en)
    END
  END;
  c := module.children;
  WHILE c # NIL DO SetEnds(c, ends); c := c.next END;
  IF ix.hasModuleEnd & After(ix, ix.moduleEndLine, ix.moduleEndCol, TRUE, end) THEN
    module.end := end
  END
END ApplyEnds;

END PlsSymbols.
