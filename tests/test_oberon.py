import unittest

from pocls import oberon

SOURCE = """\
MODULE Demo;  (* a (* nested *) comment *)
IMPORT Out, L := Lib;
CONST max* = 10; r = 1..5;
TYPE
  T* = RECORD a, b: INTEGER END;
  P = POINTER TO RECORD (T) c: CHAR END;
VAR x*, y: INTEGER; s: ARRAY 8 OF CHAR;

PROCEDURE^ Later(n: INTEGER);

PROCEDURE (t: P) Show*;
BEGIN
  IF t.c = "x" THEN Out.Char(t.c) END
END Show;

PROCEDURE Outer*(n: INTEGER): INTEGER;
  VAR k: INTEGER;
  PROCEDURE Inner(): INTEGER;
    VAR k: CHAR;
  BEGIN RETURN 1
  END Inner;
BEGIN
  WHILE n > 0 DO DEC(n); k := L.P(k) END;
  CASE n OF 1: x := 1 | 2: y := 2 ELSE END;
  RETURN k
END Outer;

PROCEDURE Later(n: INTEGER);
BEGIN
END Later;

BEGIN x := 0FFH; y := 1
END Demo.
"""


class Scanner(unittest.TestCase):
    def setUp(self):
        self.tokens = oberon.tokenize(SOURCE)
        self.module = oberon.outline(self.tokens)

    def test_tokens(self):
        texts = [t.text for t in self.tokens]
        self.assertNotIn("nested", texts)
        self.assertIn("0FFH", texts)
        i = texts.index("r")
        self.assertEqual(texts[i + 2:i + 5], ["1", "..", "5"])

    def test_header(self):
        h = oberon.parse_header(self.tokens)
        self.assertEqual(h.name, "Demo")
        self.assertEqual([(i.alias, i.module) for i in h.imports], [("Out", "Out"), ("L", "Lib")])

    def test_header_alone(self):
        # header scans only the header, and finds what parse_header does
        texts = [SOURCE, "", "MODULE", "MODULE M", "MODULE M;", "MODULE M; IMPORT",
                 "MODULE M; IMPORT A, B := C", "MODULE M IMPORT A; VAR x: INTEGER;",
                 "MODULE M; VAR x: INTEGER; IMPORT A;", "MODULE M;; IMPORT A, (* B, *) C END",
                 "IMPORT A; MODULE M;"]
        for text in texts:
            with self.subTest(text=text):
                self.assertEqual(oberon.header(text), oberon.parse_header(oberon.tokenize(text)))

    def test_find_member(self):
        text = ("MODULE M;\n"
                "CONST n = 2;\n"
                "TYPE Item* = INTEGER; Base = RECORD END;\n"
                "  List* = RECORD (Base) first*: Item; Item*, n-: INTEGER;\n"
                "    a: ARRAY n OF CHAR; h: PROCEDURE (x, y: INTEGER);\n"
                "    sub: RECORD g, y: CHAR END END;\n"
                "  P = POINTER TO RECORD x: INTEGER END;\n"
                "PROCEDURE (VAR l: List) Put*; END Put;\n"
                "END M.\n")
        tokens = oberon.tokenize(text)

        def at(record, name):
            t = oberon.find_member(tokens, record, name)
            return None if t is None else (t.line, t.column)

        line3, line4, line5 = text.splitlines()[3:6]
        self.assertEqual(at("List", "first"), (3, line3.index("first")))
        self.assertEqual(at("List", "Item"), (3, line3.index("Item*")))   # not the type
        self.assertEqual(at("List", "n"), (3, line3.index("n-")))
        self.assertEqual(at("List", "y"), None)          # a parameter, not a field
        self.assertEqual(at("List", "a"), (4, line4.index("a:")))
        self.assertEqual(at("List.sub", "y"), (5, line5.index("y:")))
        self.assertEqual(at("List.sub", "g"), (5, line5.index("g,")))
        self.assertEqual(at("P.base", "x"), (6, text.splitlines()[6].index("x:")))
        self.assertEqual(at("List", "Put"), (7, text.splitlines()[7].index("Put")))
        self.assertEqual(at("List", "Base"), None)

    def test_add_fields(self):
        def fields(text):
            tokens = oberon.tokenize(text)
            module = oberon.outline(tokens)
            if module is None:
                return []
            oberon.add_fields(module, tokens)

            def tree(s):
                return (s.name + s.mark, s.detail, [tree(c) for c in s.children])
            return [tree(c) for c in module.children]

        self.assertEqual(fields(
            "MODULE M;\n"
            "TYPE R* = RECORD (B) a*, b-: INTEGER;; s: RECORD c: CHAR END;\n"
            "    p: PROCEDURE (x: INTEGER; y: CHAR): R; q: ARRAY 2 OF RECORD d: SET END;\n"
            "    e, f: RECORD g: SET END END;\n"
            "  P = POINTER TO RECORD n: P END;\n"
            "VAR u, v: RECORD w: SET END; i: INTEGER;\n"
            "PROCEDURE Q(x: INTEGER);\n"
            "  VAR l: RECORD m: CHAR END;\n"
            "END Q;\n"
            "END M.\n"), [
                ("R*", "RECORD", [("a*", "INTEGER", []), ("b-", "INTEGER", []),
                                  ("s", "RECORD", [("c", "CHAR", [])]),
                                  ("p", "PROCEDURE (x: INTEGER; y: CHAR): R", []),
                                  ("q", "ARRAY 2 OF RECORD", [("d", "SET", [])]),
                                  ("e", "RECORD", []), ("f", "RECORD", [("g", "SET", [])])]),
                ("P", "POINTER TO RECORD", [("n", "P", [])]),
                ("u", "RECORD", []), ("v", "RECORD", [("w", "SET", [])]),
                ("i", "INTEGER", []),
                ("Q", "PROCEDURE Q(x: INTEGER)", [("l", "RECORD", [("m", "CHAR", [])])])])
        # a field's record, and the type's, end after their END
        text = "MODULE M; TYPE R = RECORD s: RECORD c: CHAR END END; END M."
        tokens = oberon.tokenize(text)
        module = oberon.outline(tokens)
        oberon.add_fields(module, tokens)
        r = module.children[0]
        self.assertEqual(r.end, (0, text.index("END END") + 7))
        self.assertEqual(r.children[0].end, (0, text.index("END END") + 3))
        # half-typed: the fields written so far, no END taken for theirs;
        # what is not a field passed over
        for half in ("MODULE M; VAR r: RECORD a: RECORD b: INTEGER\nBEGIN END M.",
                     "MODULE M; VAR r: RECORD a: INTEGER;\nBEGIN END M."):
            tokens = oberon.tokenize(half)
            module = oberon.outline(tokens)
            oberon.add_fields(module, tokens)
            r = module.children[0]
            self.assertEqual((r.end, r.children[0].end), ((0, 15), (0, 25)))
        self.assertEqual(fields("MODULE M; VAR r: RECORD a: RECORD b: INTEGER\nBEGIN END M."),
                         [("r", "RECORD", [("a", "RECORD", [("b", "INTEGER", [])])])])
        self.assertEqual(fields("MODULE M; TYPE R = RECORD POINTER x: INTEGER; 1 +; y: CHAR END; END M."),
                         [("R", "RECORD", [("x", "INTEGER", []), ("y", "CHAR", [])])])
        self.assertEqual(fields("MODULE M; TYPE R = RECORD x"), [("R", "RECORD", [])])
        for cut in range(len(text)):
            fields(text[:cut])      # never fails

    def test_with_record(self):
        text = ("MODULE M;\n"
                "TYPE R = RECORD (B)  \n"
                "\t\tx: INTEGER;  (* x *)\n"
                "\n"
                "\t\ty: RECORD z: CHAR END\n"
                "\tEND;\n"
                "VAR v: RECORD w: SET END; n: INTEGER;\n"
                "END M.\n")
        tokens = oberon.tokenize(text)

        def at(line, column):
            return next(k for k, t in enumerate(tokens) if (t.line, t.column) == (line, column))

        r, v, y = at(1, 5), at(6, 4), at(4, 2)
        ends = [k for k, t in enumerate(tokens) if t.text == "END"]
        decl = oberon.declaration_text(tokens, r, "type")
        self.assertEqual(decl, "TYPE R = RECORD")
        self.assertEqual(oberon.with_record(decl, text, tokens, r, ends[1]),
                         "TYPE R = RECORD (B)\n\tx: INTEGER;  (* x *)\n\n\ty: RECORD z: CHAR END\nEND")
        self.assertEqual(oberon.with_record("y: RECORD", text, tokens, y, ends[0]),
                         "y: RECORD z: CHAR END")
        self.assertEqual(oberon.with_record("VAR v: RECORD", text, tokens, v, ends[2]),
                         "VAR v: RECORD w: SET END")
        # not a record's END, or a declaration that does not end in RECORD
        self.assertEqual(oberon.with_record(decl, text, tokens, r, ends[1] + 1), decl)
        self.assertEqual(oberon.with_record("VAR n: INTEGER", text, tokens, v + 8, ends[2]),
                         "VAR n: INTEGER")
        self.assertEqual(oberon.with_record(decl, text, tokens, ends[1], ends[0]), decl)
        self.assertEqual(oberon.with_record("VAR v: SET", text, tokens, v, ends[2]), "VAR v: SET")

    def test_marks(self):
        module = oberon.outline(oberon.tokenize(
            "MODULE M; CONST c* = 1; VAR r-: INTEGER; v: CHAR;\n"
            "PROCEDURE P*; END P; PROCEDURE Q; END Q; END M."))
        self.assertEqual([(c.name, c.mark, c.exported) for c in module.children],
                         [("c", "*", True), ("r", "-", True), ("v", "", False),
                          ("P", "*", True), ("Q", "", False)])

    def test_outline(self):
        names = [(c.name, c.kind) for c in self.module.children]
        self.assertEqual(names, [
            ("max", oberon.CONSTANT_KIND), ("r", oberon.CONSTANT_KIND),
            ("T", oberon.STRUCT_KIND), ("P", oberon.CLASS_KIND),
            ("x", oberon.VARIABLE_KIND), ("y", oberon.VARIABLE_KIND), ("s", oberon.VARIABLE_KIND),
            ("Later", oberon.FUNCTION_KIND), ("Show", oberon.METHOD_KIND),
            ("Outer", oberon.FUNCTION_KIND), ("Later", oberon.FUNCTION_KIND)])
        outer = self.module.children[9]
        self.assertTrue(outer.exported)
        self.assertEqual(outer.detail, "PROCEDURE Outer*(n: INTEGER): INTEGER")
        self.assertEqual([c.name for c in outer.children], ["k", "Inner"])
        self.assertEqual(outer.end[0], SOURCE.splitlines().index("END Outer;"))
        self.assertEqual(self.module.children[4].detail, "INTEGER")
        self.assertEqual(self.module.end[0], len(SOURCE.splitlines()) - 1)

    def test_scope(self):
        lines = SOURCE.splitlines()
        inner_line = lines.index("  BEGIN RETURN 1")
        found = oberon.find_in_scope(self.module, "k", (inner_line, 5))
        self.assertEqual(found.detail, "CHAR")
        outer_line = next(i for i, ln in enumerate(lines) if "DEC(n)" in ln)
        self.assertEqual(oberon.find_in_scope(self.module, "k", (outer_line, 5)).detail, "INTEGER")
        self.assertEqual(oberon.find_in_scope(self.module, "x", (outer_line, 5)).kind, oberon.VARIABLE_KIND)

    def test_word_at(self):
        line = "  WHILE n > 0 DO DEC(n); k := L.P(k) END;"
        w = oberon.word_at(line, line.index("P("))
        self.assertEqual((w.qualifier, w.name), ("L", "P"))
        w = oberon.word_at(line, line.index("L."))
        self.assertEqual((w.qualifier, w.name, w.on_qualifier), ("L", "P", True))
        w = oberon.word_at(line, line.index("DEC") + 1)
        self.assertEqual((w.qualifier, w.name), (None, "DEC"))
        self.assertIsNone(oberon.word_at("x := 12", 6))

    def test_unfinished(self):
        text = "MODULE M;\nPROCEDURE P(x: INTEGER);\nBEGIN\n  IF x"
        m = oberon.outline(oberon.tokenize(text))
        self.assertEqual([c.name for c in m.children], ["P"])
        self.assertIsNone(oberon.outline(oberon.tokenize("")))
        oberon.tokenize('MODULE M; VAR s: ARRAY 4 OF CHAR; BEGIN s := "abc\n END M.')

    def test_end_by_name(self):
        """"END P" ends the open procedure P, whatever is left open in its
        body while being edited; an "END P" after an END too many ends
        P there; the procedures after it stay at their own level."""
        def ends(text):
            m = oberon.outline(oberon.tokenize(text))

            def tree(s):
                return (s.name, s.start[0], s.end, [tree(c) for c in s.children])
            return tree(m) if m is not None else None

        tail = "PROCEDURE Q;\nBEGIN END Q;\nEND M."
        # an IF not closed yet
        self.assertEqual(ends("MODULE M;\nPROCEDURE P(x: INTEGER);\nBEGIN\n  IF x > 0 THEN\nEND P;\n" + tail),
                         ("M", 0, (7, 5), [("P", 1, (4, 5), []), ("Q", 5, (6, 11), [])]))
        # an END too many
        self.assertEqual(ends("MODULE M;\nPROCEDURE P(x: INTEGER);\nBEGIN\n  x := 1 END;\n  x := 2\nEND P;\n" + tail),
                         ("M", 0, (8, 5), [("P", 1, (5, 5), []), ("Q", 6, (7, 11), [])]))
        # nested procedures, one ended by name past a WHILE left open,
        # one not ended: it ends before its holder's END
        self.assertEqual(ends("MODULE M;\nPROCEDURE P;\n  PROCEDURE In; BEGIN WHILE TRUE DO END In;\n"
                              "  PROCEDURE Open;\n  BEGIN x := 1\nEND P;\n" + tail),
                         ("M", 0, (8, 5), [("P", 1, (5, 5), [("In", 2, (2, 42), []), ("Open", 3, (4, 14), [])]),
                                           ("Q", 6, (7, 11), [])]))
        # a procedure being written before another, its END not yet: a
        # PROCEDURE is never in statements, so it ends before the next
        self.assertEqual(ends("MODULE M;\nPROCEDURE New;\nBEGIN\n  x := 1\n" + tail),
                         ("M", 0, (6, 5), [("New", 1, (3, 8), []), ("Q", 4, (5, 11), [])]))
        self.assertEqual(ends("MODULE M;\nPROCEDURE P;\n  PROCEDURE In; BEGIN END In;\nBEGIN x := 1\n" + tail),
                         ("M", 0, (6, 5), [("P", 1, (3, 12), [("In", 2, (2, 28), [])]),
                                           ("Q", 4, (5, 11), [])]))
        # the module, past a FOR the scanner took from a name like FOR$_X
        self.assertEqual(ends("MODULE M;\nCONST FOR$_X* = 1;\nEND M.")[2], (2, 5))
        # text that parses is as before: a statement's END is never followed by a name
        text = "MODULE M;\nPROCEDURE P;\nBEGIN IF TRUE THEN END; WHILE FALSE DO END\nEND P;\n" + tail
        self.assertEqual(ends(text), ("M", 0, (6, 5), [("P", 1, (3, 5), []), ("Q", 4, (5, 11), [])]))
        for cut in range(len(text)):
            ends(text[:cut])        # never fails

    def test_declaration_text(self):
        text = """MODULE M;
TYPE R* = RECORD a, b*: INTEGER; s: RECORD x: CHAR END; p: PROCEDURE (x: INTEGER): BOOLEAN END;
  P = POINTER TO RECORD (R) c: SET END;
CONST k* = 3 * 4;
PROCEDURE (VAR r: R) Do*(x, y: INTEGER; VAR z: ARRAY OF CHAR): BOOLEAN;
  VAR i, j: LONGINT; q: P;
BEGIN RETURN TRUE END Do;
PROCEDURE ^ F(a: INTEGER);
END M."""
        tokens = oberon.tokenize(text)

        def describe(name, kind, nth=0):
            k = [i for i, t in enumerate(tokens) if t.text == name][nth]
            return oberon.declaration_text(tokens, k, kind)

        for (name, kind, nth), want in (
                (("a", "field", 0), "a: INTEGER"),
                (("b", "field", 0), "b*: INTEGER"),
                (("s", "field", 0), "s: RECORD"),
                (("x", "field", 0), "x: CHAR"),
                (("p", "field", 0), "p: PROCEDURE (x: INTEGER): BOOLEAN"),
                (("c", "field", 0), "c: SET"),
                (("R", "type", 0), "TYPE R* = RECORD"),
                (("P", "type", 0), "TYPE P = POINTER TO RECORD"),
                (("k", "const", 0), "CONST k* = 3 * 4"),
                (("r", "param", 0), "VAR r: R"),
                (("x", "param", 2), "x: INTEGER"),
                (("y", "param", 0), "y: INTEGER"),
                (("z", "param", 0), "VAR z: ARRAY OF CHAR"),
                (("j", "var", 0), "VAR j: LONGINT"),
                (("q", "var", 0), "VAR q: P"),
                (("Do", "method", 0),
                 "PROCEDURE (VAR r: R) Do*(x, y: INTEGER; VAR z: ARRAY OF CHAR): BOOLEAN"),
                (("F", "proc", 0), "PROCEDURE ^ F(a: INTEGER)")):
            self.assertEqual(describe(name, kind, nth), want)
        self.assertIsNone(describe("TRUE", "var"))
        self.assertIsNone(describe("k", "var"))

    def test_parameters(self):
        p = oberon.parameters
        self.assertEqual(p("PROCEDURE (VAR b: Box) Draw*(VAR x, y: INTEGER; s: ARRAY OF CHAR; "
                           "f: PROCEDURE (a: INTEGER)): INTEGER"),
                         [("b", "VAR b: Box"), ("x", "VAR x: INTEGER"), ("y", "VAR y: INTEGER"),
                          ("s", "s: ARRAY OF CHAR"), ("f", "f: PROCEDURE (a: INTEGER)")])
        self.assertEqual(p("PROCEDURE P"), [])
        self.assertEqual(p("PROCEDURE P()"), [])
        self.assertEqual(p("PROCEDURE P(a: INT"), [])  # being written

    def test_formal_parameters(self):
        heading = "PROCEDURE (b: Box) Put*(VAR x, y: INTEGER; s: ARRAY OF CHAR)"
        got = oberon.formal_parameters(heading)
        self.assertEqual([(n, d) for n, d, _, _ in got],
                         [("x", "VAR x: INTEGER"), ("y", "VAR y: INTEGER"),
                          ("s", "s: ARRAY OF CHAR")])
        for name, _, start, end in got:
            self.assertEqual(heading[start:end], name)

    def test_open_call(self):
        def call(text):
            return oberon.open_call(oberon.tokenize(text))
        self.assertEqual(call("P("), ([("name", "P")], 0))
        self.assertEqual(call("x := M.P(a, f(b, c), "), ([("name", "M"), ("field", "P")], 2))
        self.assertEqual(call("r.Put(a[i, j"), ([("name", "r"), ("field", "Put")], 0))
        self.assertEqual(call("b.Draw^(x, {1, 2} "), ([("name", "b"), ("field", "Draw")], 1))
        self.assertEqual(call("IF P(x DIV 2"), ([("name", "P")], 0))
        self.assertIsNone(call("P(a); x := 1"))
        self.assertIsNone(call("P(a) THEN y"))
        self.assertIsNone(call("x := (a + "))
        # the callee over lines, but ending on the line of its "("
        self.assertEqual(call("x := r\n  .Put(a,\n  b"), ([("name", "r"), ("field", "Put")], 1))
        self.assertEqual(call("M.\n  P(a"), ([("name", "P")], 0))
        self.assertEqual(call("b.Draw^(x"), ([("name", "b"), ("field", "Draw")], 0))
        self.assertIsNone(call("x := P\n  (a"))
        self.assertIsNone(call("x := b.Draw^\n  (a"))
        self.assertIsNone(call("x :=\n  (a + "))

    def test_enclosing_record(self):
        tokens = oberon.tokenize("TYPE R = RECORD (B) a: RECORD b: INTEGER END;\n"
                                 "  h: PROCEDURE (x: INTEGER); c: INTEGER END;\n"
                                 "VAR v: INTEGER;")
        at = {t.text: k for k, t in enumerate(tokens)}
        records = [k for k, t in enumerate(tokens) if t.text == "RECORD"]
        self.assertEqual(oberon.enclosing_record(tokens, at["a"]), records[0])
        self.assertEqual(oberon.enclosing_record(tokens, at["b"]), records[1])
        self.assertEqual(oberon.enclosing_record(tokens, at["c"]), records[0])
        self.assertIsNone(oberon.enclosing_record(tokens, at["v"]))
        half = oberon.tokenize("TYPE R = RECORD a: INTEGER\nVAR v: INTEGER;")
        self.assertIsNone(oberon.enclosing_record(half, 8))   # v, after a record not ended

    def test_with_guard(self):
        text = ("PROCEDURE P(x: T);\n"
                "BEGIN\n"
                "  WITH x: M.A DO a1\n"
                "    IF c THEN WHILE d DO END; a2 END\n"
                "  | x: B DO b1;\n"
                "    WITH y: C DO c1 END; b2\n"
                "  | y: D DO d1\n"
                "  ELSE e1\n"
                "  END;\n"
                "  f1\n"
                "END P\n")
        tokens = oberon.tokenize(text)
        at = {t.text: k for k, t in enumerate(tokens)}

        def guard(word, name="x"):
            j = oberon.with_guard(tokens, at[word], name)
            return None if j is None else tokens[j].text + (
                "." + tokens[j + 2].text if tokens[j + 1].text == "." else "")
        self.assertEqual(guard("a1"), "M.A")
        self.assertEqual(guard("a2"), "M.A")
        self.assertEqual(guard("b1"), "B")
        self.assertEqual(guard("c1"), "B")
        self.assertEqual(guard("c1", "y"), "C")
        self.assertEqual(guard("b2"), "B")
        self.assertIsNone(guard("b2", "y"))      # after the inner WITH
        self.assertIsNone(guard("d1"))           # this clause guards y
        self.assertEqual(guard("d1", "y"), "D")
        self.assertIsNone(guard("e1"))
        self.assertIsNone(guard("e1", "y"))      # the ELSE part: no clause
        self.assertIsNone(guard("f1"))

    def test_in_import_list(self):
        def at(text):
            return oberon.in_import_list(oberon.tokenize(text))
        self.assertTrue(at("MODULE M; IMPORT "))
        self.assertTrue(at("MODULE M; IMPORT A, "))
        self.assertTrue(at("MODULE M;\nIMPORT A,\n  S := "))
        self.assertFalse(at("MODULE M; IMPORT A "))       # an alias's ":=" or a "," next
        self.assertFalse(at("MODULE M; IMPORT A; VAR x, "))
        self.assertFalse(at("MODULE M; VAR x := "))

    def test_in_code(self):
        self.assertTrue(oberon.in_code("x := y"))
        self.assertTrue(oberon.in_code("x (* c *) "))
        self.assertTrue(oberon.in_code('s := "a"; x'))
        self.assertFalse(oberon.in_code("x := (* c"))
        self.assertFalse(oberon.in_code("x := (* (* c *) d"))
        self.assertFalse(oberon.in_code('x := "ab'))


if __name__ == "__main__":
    unittest.main()
