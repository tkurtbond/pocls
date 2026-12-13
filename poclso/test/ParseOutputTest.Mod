MODULE ParseOutputTest; (* PlsPoc.ParseOutput: tests/test_poc_output.py's test_parse *)

IMPORT Ropes, PlsPoc, Check;

VAR text: Ropes.Rope; d: PlsPoc.Diagnostic; n: PlsPoc.Note; count: LONGINT;

PROCEDURE Line(s: ARRAY OF CHAR);
BEGIN text := Ropes.AppendString(text, s); text := Ropes.AppendChar(text, 0AX)
END Line;

BEGIN
  text := NIL;
  Line("Main.Mod:5:10: error: undeclared identifier: y");
  Line("Main.Mod:7:3: error: unknown imported module: Lib");
  Line("Main.Mod: note: looked in: .");
  Line("/x/Lib.Mod:3:1: note: declared here");
  Line("poc: reading Main.Mod");
  Line("poc: note: not a file's");
  Line("C:x:1:2: warning: odd: name");
  Line("2 error(s)");
  d := PlsPoc.ParseOutput(text);
  Check.Check(Ropes.EqualString(d.file, "Main.Mod") & (d.line = 5) & (d.column = 10)
    & Ropes.EqualString(d.severity, "error"), "first: place and severity");
  Check.Check(Ropes.EqualString(d.message, "undeclared identifier: y"), "first: message");
  Check.Check(d.notes = NIL, "first: no notes");
  d := d.next;
  count := 0; n := d.notes;
  WHILE n # NIL DO INC(count); n := n.next END;
  Check.Check(count = 2, "second: two notes");
  Check.Check((d.notes.line = 0) & Ropes.EqualString(d.notes.message, "looked in: ."), "note with no place");
  Check.Check(Ropes.EqualString(d.notes.next.file, "/x/Lib.Mod") & (d.notes.next.line = 3), "note's file");
  d := d.next;
  Check.Check(Ropes.EqualString(d.file, "C:x") & (d.line = 1) & Ropes.EqualString(d.severity, "warning")
    & Ropes.EqualString(d.message, "odd: name"), "shortest file name that matches");
  Check.Check(d.next = NIL, "three diagnostics");
  d := PlsPoc.ParseOutput(Ropes.FromString("Lib.Mod: note: alone"));
  Check.Check((d # NIL) & Ropes.EqualString(d.severity, "note") & (d.next = NIL), "a note with no error before");
  Check.Check(PlsPoc.ParseOutput(NIL) = NIL, "nothing");
  Check.Summary
END ParseOutputTest.
