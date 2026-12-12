import unittest

from pocls import members, oberon

SHAPES = """\
MODULE Shapes;
  TYPE
    Shape* = POINTER TO ShapeDesc;
    ShapeDesc* = RECORD x*: INTEGER; y-: INTEGER END;
  VAR
    origin*: ShapeDesc;
  PROCEDURE (self: Shape) Draw*(): INTEGER;
END Shapes.
"""

FILL = """\
MODULE Fill;
IMPORT S := Shapes;
TYPE
  Proc = PROCEDURE (x: INTEGER);
  Box* = POINTER TO RECORD (S.ShapeDesc) w*: INTEGER; inner: RECORD a, b: CHAR END END;
  Grid = ARRAY 3, 4 OF Box;
  Rows = ARRAY 3 OF ARRAY 4 OF Box;
  List = POINTER TO ListDesc;
  ListDesc = RECORD next: List; box: Box END;
VAR b: Box; g: Grid; rows: Rows; l: List; s: S.Shape; p: POINTER TO ARRAY OF Box;
PROCEDURE (b: Box) Area*(): INTEGER; BEGIN RETURN b.w END Area;
PROCEDURE (l: List) Len(): INTEGER; BEGIN RETURN 0 END Len;
PROCEDURE P(VAR q: ListDesc; r: S.Shape);
  VAR local: Box;
BEGIN
END P;
END Fill.
"""


def members_of(prefix, pos=(15, 0)):
    """The member names after prefix, an expression ending in ".", in
    Fill's procedure P."""
    here = members.Context.of("Fill", FILL, own=True)
    shapes = members.Context.of("Shapes", SHAPES, own=False)
    resolver = members.Resolver(lambda m: shapes if m == "Shapes" else None)
    found = oberon.designator(oberon.tokenize(prefix))
    if found is None:
        return None
    record = resolver.record(resolver.designator_type(found, here, pos))
    return sorted(m.name for m in resolver.members(record)) if record else None


class Members(unittest.TestCase):
    def test_designator(self):
        d = lambda text: oberon.designator(oberon.tokenize(text))
        self.assertEqual(d("x := a.b[i, j]^(M.T)."),
                         [("name", "a"), ("field", "b"), ("index", 2), ("deref",),
                          ("guard", "M", "T")])
        self.assertEqual(d("x."), [("name", "x")])
        self.assertIsNone(d("(a + b)."))
        self.assertIsNone(d("x"))
        # over lines, but a name does not join a "." at the end of the line above
        self.assertEqual(d("SYSTEM.\n  r."), [("name", "r")])
        self.assertEqual(d("a.\nb.c."), [("name", "b"), ("field", "c")])
        self.assertEqual(d("x\n  .f\n  .g."), [("name", "x"), ("field", "f"), ("field", "g")])
        self.assertEqual(d("a[i,\n  j]\n  ^."), [("name", "a"), ("index", 2), ("deref",)])
        self.assertEqual(d("s(\n  M.T)."), [("name", "s"), ("guard", "M", "T")])

    def test_members(self):
        # its own fields, the base's exported ones, the procedures bound to
        # it and to its base
        self.assertEqual(members_of("b."), ["Area", "Draw", "inner", "w", "x", "y"])
        self.assertEqual(members_of("b.inner."), ["a", "b"])
        self.assertEqual(members_of("g[1, 2]."), members_of("b."))
        self.assertEqual(members_of("rows[1][2]."), members_of("b."))
        self.assertEqual(members_of("rows[1, 2]."), members_of("b."))
        self.assertIsNone(members_of("g[1]."))       # still an array
        self.assertEqual(members_of("l.next.next^."), ["Len", "box", "next"])
        self.assertEqual(members_of("l.box."), members_of("b."))
        self.assertEqual(members_of("p[0]."), members_of("b."))
        self.assertEqual(members_of("s."), ["Draw", "x", "y"])
        self.assertEqual(members_of("s(Box)."), members_of("b."))
        self.assertEqual(members_of("S.origin."), ["Draw", "x", "y"])
        # parameters and locals of the procedure around the position
        self.assertEqual(members_of("q."), ["Len", "box", "next"])
        self.assertEqual(members_of("r."), ["Draw", "x", "y"])
        self.assertEqual(members_of("local."), members_of("b."))
        self.assertIsNone(members_of("local.", pos=(10, 0)))   # outside P
        self.assertIsNone(members_of("b.w."))   # an INTEGER
        self.assertIsNone(members_of("nothing."))

    def test_with(self):
        """In a WITH clause a variable has the clause's type."""
        text = ("MODULE W;\n"
                "IMPORT S := Shapes;\n"
                "TYPE B = POINTER TO RECORD (S.ShapeDesc) w: INTEGER END;\n"
                "PROCEDURE P(s: S.Shape);\n"
                "BEGIN\n"
                "  WITH s: S.Shape DO s.\n"
                "  | s: B DO s.\n"
                "  END; s.\n"
                "END P;\n"
                "END W.\n")
        here = members.Context.of("W", text, own=True)
        shapes = members.Context.of("Shapes", SHAPES, own=False)
        resolver = members.Resolver(lambda m: shapes if m == "Shapes" else None)

        def names(line):
            pos = (line, text.splitlines()[line].rindex("s.") + 2)
            record = resolver.record(resolver.designator_type([("name", "s")], here, pos))
            return sorted(m.name for m in resolver.members(record))
        self.assertEqual(names(5), ["Draw", "x", "y"])
        self.assertEqual(names(6), ["Draw", "w", "x", "y"])
        self.assertEqual(names(7), ["Draw", "x", "y"])   # after the WITH

    def test_cycle(self):
        here = members.Context.of("C", "MODULE C;\nTYPE A = B; B = A;\n"
                                  "  R = POINTER TO RD; RD = RECORD (R) f: INTEGER END;\n"
                                  "VAR a: A; r: R;\nEND C.\n", own=True)
        resolver = members.Resolver(lambda m: None)
        self.assertIsNone(resolver.record(resolver.designator_type([("name", "a")], here, (4, 0))))
        record = resolver.record(resolver.designator_type([("name", "r")], here, (4, 0)))
        self.assertEqual([m.name for m in resolver.members(record)], ["f"])


if __name__ == "__main__":
    unittest.main()
