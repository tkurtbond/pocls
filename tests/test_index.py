"""Reading poc's name index (index.py), from what poc printed for
Peaseblossom's test/conformance/poc-index/Index.mod."""

import unittest

from pocls import index

SOURCE = """\
MODULE Index;
  IMPORT L := Lib, SYSTEM;
  CONST Max* = 10;
  TYPE
    Shape* = POINTER TO ShapeDesc;
    ShapeDesc* = RECORD x-: INTEGER END;
    Circle = POINTER TO CircleDesc;
    CircleDesc = RECORD (ShapeDesc) r: INTEGER END;
  VAR total-: INTEGER; s: Shape; n: L.Node;

  PROCEDURE ^ Later(k: INTEGER);
  PROCEDURE ^ (sh: Shape) Area*(): INTEGER;

  PROCEDURE (sh: Shape) Area*(): INTEGER;
  BEGIN RETURN 0
  END Area;

  PROCEDURE Twice(n: INTEGER; VAR out: INTEGER);
    VAR k: INTEGER;
    PROCEDURE Inner(): INTEGER;
    BEGIN RETURN n
    END Inner;
  BEGIN
    k := Inner(); out := 2 * k + Max
  END Twice;

  PROCEDURE Show(sh: Shape): INTEGER;
  BEGIN
    WITH sh: Circle DO RETURN sh.r
    ELSE RETURN sh.x
    END
  END Show;

  PROCEDURE Later(k: INTEGER);
  BEGIN total := k + L.count
  END Later;

BEGIN
  Twice(total, total); Later(Show(s)); L.Add(n);
  IF SYSTEM.ADR(total) # 0 THEN INC(total) END
END Index.
"""

OUTPUT = """\
poc-index 1
decl 2 10 module L . - Lib
decl 2 20 module SYSTEM . - SYSTEM
decl 3 9 const Max * -
decl 5 5 type Shape * -
use 5 25 ShapeDesc @6:5
decl 6 5 type ShapeDesc * -
decl 7 5 type Circle . -
use 7 25 CircleDesc @8:5
decl 8 5 type CircleDesc . -
use 8 18 ShapeDesc @6:5
decl 9 7 var total - -
decl 9 24 var s . -
use 9 27 Shape @5:5
decl 9 34 var n . -
use 9 37 L.Node Lib.Node
use 11 15 Later @34:13
decl 14 13 param sh . @14:25
decl 18 13 proc Twice . -
decl 18 19 param n . @18:13
decl 18 35 param out . @18:13
decl 19 9 var k . @18:13
decl 20 15 proc Inner . @18:13
use 21 18 n @18:19
use 24 5 k @19:9
use 24 10 Inner @20:15
use 24 19 out @18:35
use 24 30 k @19:9
use 24 34 Max @3:9
decl 27 13 proc Show . -
decl 27 18 param sh . @27:13
use 27 22 Shape @5:5
use 29 5 sh @27:18
use 29 5 Circle @7:5
use 29 31 sh @27:18
use 30 17 sh @27:18
decl 34 13 proc Later . -
decl 34 19 param k . @34:13
use 35 9 total @9:7
use 35 18 k @34:19
use 35 22 L.count Lib.count
use 39 3 Twice @18:13
use 39 9 total @9:7
use 39 16 total @9:7
use 39 24 Later @34:13
use 39 30 Show @27:13
use 39 35 s @9:24
use 39 40 L.Add Lib.Add
use 39 46 n @9:34
use 40 6 SYSTEM.ADR SYSTEM.ADR
use 40 17 total @9:7
use 40 37 total @9:7
decl 14 25 method Shape.Area * -
range 14 25 16 3
range 18 13 25 3
range 20 15 22 5
range 27 13 32 3
range 34 13 36 3
"""


class Reading(unittest.TestCase):
    def setUp(self):
        self.index = index.parse(OUTPUT, SOURCE, "/p/Index.mod")
        self.lines = SOURCE.splitlines()

    def text(self, span):
        return self.lines[span.line][span.start:span.end]

    def test_names_found(self):
        for d in self.index.decls.values():
            self.assertEqual(self.text(d.span), d.name, d)
        for u in self.index.uses:
            self.assertEqual(self.text(u.span), u.name, u)
        # a receiver's "(" and a WITH guard's WITH come before their names
        sh = self.index.decls[(14, 13)]
        self.assertEqual((sh.kind, sh.span.line, sh.span.start), ("param", 13, 13))
        circle = [u for u in self.index.uses if u.text == "Circle"][0]
        self.assertEqual((circle.at, circle.span.start), ((29, 5), 13))
        node = [u for u in self.index.uses if u.text == "L.Node"][0]
        self.assertEqual(self.text(node.qualifier), "L")

    def test_declarations(self):
        area = self.index.decls[(14, 25)]
        self.assertEqual((area.kind, area.receiver, area.name, area.mark), ("method", "Shape", "Area", "*"))
        self.assertEqual(area.end, (15, 2))
        lib = self.index.decls[(2, 10)]
        self.assertEqual((lib.kind, lib.name, lib.module), ("module", "L", "Lib"))
        self.assertEqual(self.index.decls[(19, 9)].scope, (18, 13))

    def test_targets(self):
        ix = self.index
        k_use = ix.entry_at(23, 4)
        self.assertEqual(ix.target(k_use), ("local", "/p/Index.mod", 19, 9))
        total = ix.entry_at(34, 9)
        self.assertEqual(ix.target(total), ("ext", "Index", "total"))
        self.assertEqual(ix.target(ix.entry_at(8, 39)), ("ext", "Lib", "Node"))
        self.assertIsNone(ix.entry_at(8, 37))  # L of L.Node: the qualifier
        found = ix.occurrences(("ext", "Index", "total"))
        self.assertEqual([(s.line, s.start, d) for s, d in found],
                         [(8, 6, True), (34, 8, False), (38, 8, False), (38, 15, False),
                          (39, 16, False), (39, 36, False)])
        self.assertIsNone(ix.declaration(("ext", "Lib", "Node")))

    def test_forward(self):
        uses = [u for u in self.index.uses if u.text == "Later"]
        self.assertEqual([self.index.is_forward(u) for u in uses], [True, False])

    def test_no_index(self):
        self.assertIsNone(index.parse("", SOURCE))
        self.assertIsNone(index.parse("decl 1 1 var a . -\n", SOURCE))

    def test_unknown_lines(self):
        ix = index.parse("poc-index 1\nsomething new 1 2\ndecl x y\ndecl 3 9 const Max * -\n", SOURCE)
        self.assertEqual(list(ix.decls), [(3, 9)])
        self.assertEqual(ix.decls[(3, 9)].span.start, 8)

    def test_moved_text(self):
        # a name not where poc said, as in a text other than the one
        # checked, gets no place
        ix = index.parse("poc-index 1\ndecl 3 9 const Nowhere * -\n", SOURCE)
        self.assertIsNone(ix.decls[(3, 9)].span)


if __name__ == "__main__":
    unittest.main()
