"""Reading poc's name index (index.py), from what poc printed for
Peaseblossom's test/conformance/poc-index/Index.mod and Members.mod."""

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
decl 6 25 field x - - ShapeDesc
decl 7 5 type Circle . -
use 7 25 CircleDesc @8:5
decl 8 5 type CircleDesc . -
use 8 18 ShapeDesc @6:5
decl 8 37 field r . - CircleDesc
decl 9 7 var total - -
decl 9 24 var s . -
use 9 27 Shape @5:5
decl 9 34 var n . -
use 9 37 L.Node Lib.Node
use 11 15 Later @34:13
use 12 15 Shape @5:5
use 12 27 Area @14:25
decl 14 13 param sh . @14:25
use 14 13 Shape @5:5
decl 14 25 method Area * - ShapeDesc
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
use 29 33 r @8:37
use 30 17 sh @27:18
use 30 19 x @6:25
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
range 14 25 16 3
range 18 13 25 3
range 20 15 22 5
range 27 13 32 3
range 34 13 36 3
"""

MEMBERS = """\
MODULE Members;
  IMPORT Lib;
  TYPE
    Node = POINTER TO NodeDesc;
    NodeDesc = RECORD (Lib.NodeDesc) next: Node; pos: RECORD x, y: INTEGER END END;
    List* = POINTER TO RECORD head-: Node END;
    Pt = RECORD x, y: INTEGER END;
  CONST origin = Pt{x := 0, y := 1};
  VAR n: Node; l: List; v: Lib.Node; p: Pt;

  PROCEDURE ^ (m: Node) Size(): INTEGER;

  PROCEDURE (m: Node) Size(): INTEGER;
  BEGIN
    IF m.next = NIL THEN RETURN 1 ELSE RETURN 1 + m.next.Size() END
  END Size;

  PROCEDURE (m: Node) Show*;
  BEGIN m.Show^; m.pos.x := m.value
  END Show;

  PROCEDURE Local;
    TYPE R = RECORD a: INTEGER END;
    VAR r: R;
  BEGIN r.a := 1
  END Local;

  PROCEDURE Leaves;
    TYPE Leaf = POINTER TO RECORD (NodeDesc) END;
    PROCEDURE (m: Leaf) Size(): INTEGER;
    BEGIN RETURN 0
    END Size;
    PROCEDURE (m: Leaf) Show*;
    END Show;
  END Leaves;

BEGIN
  NEW(n); n.value := n.Size(); l.head := n; v.Show; Lib.global.f := 2; p := origin
END Members.
"""

MEMBERS_OUTPUT = """\
poc-index 2
decl 2 10 module Lib . - Lib
decl 4 5 type Node . -
use 4 23 NodeDesc @5:5
decl 5 5 type NodeDesc . -
use 5 16 Lib.NodeDesc Lib.NodeDesc
decl 5 38 field next . - NodeDesc
use 5 44 Node @4:5
decl 5 50 field pos . - NodeDesc
decl 5 62 field x . - NodeDesc.pos
decl 5 65 field y . - NodeDesc.pos
decl 6 5 type List * -
decl 6 31 field head - - List.base
use 6 38 Node @4:5
decl 7 5 type Pt . -
decl 7 17 field x . - Pt
decl 7 20 field y . - Pt
decl 8 9 const origin . -
use 8 18 Pt @7:5
use 8 21 x @7:17
use 8 29 y @7:20
decl 9 7 var n . -
use 9 10 Node @4:5
decl 9 16 var l . -
use 9 19 List @6:5
decl 9 25 var v . -
use 9 28 Lib.Node Lib.Node
decl 9 38 var p . -
use 9 41 Pt @7:5
use 11 15 Node @4:5
use 11 25 Size @13:23
decl 13 13 param m . @13:23
use 13 13 Node @4:5
decl 13 23 method Size . - NodeDesc
use 15 8 m @13:13
use 15 9 next @5:38
use 15 51 m @13:13
use 15 52 next @5:38
use 15 57 Size @13:23
decl 18 13 param m . @18:23
use 18 13 Node @4:5
decl 18 23 method Show * - NodeDesc overrides Lib.NodeDesc.Show
use 19 9 m @18:13
use 19 10 Show Lib.NodeDesc.Show
use 19 18 m @18:13
use 19 19 pos @5:50
use 19 23 x @5:62
use 19 29 m @18:13
use 19 30 value Lib.NodeDesc.value
decl 22 13 proc Local . -
decl 23 10 type R . @22:13
decl 23 21 field a . @22:13 -
decl 24 9 var r . @22:13
use 24 12 R @23:10
use 25 9 r @24:9
use 25 10 a @23:21
decl 28 13 proc Leaves . -
decl 29 10 type Leaf . @28:13
use 29 28 NodeDesc @5:5
decl 30 15 param m . @30:25
use 30 15 Leaf @29:10
decl 30 25 method Size . - - overrides @13:23
decl 33 15 param m . @33:25
use 33 15 Leaf @29:10
decl 33 25 method Show * - - overrides @18:23
use 38 7 n @9:7
use 38 11 n @9:7
use 38 12 value Lib.NodeDesc.value
use 38 22 n @9:7
use 38 23 Size @13:23
use 38 32 l @9:16
use 38 33 head @6:31
use 38 42 n @9:7
use 38 45 v @9:25
use 38 46 Show Lib.NodeDesc.Show
use 38 53 Lib.global Lib.global
use 38 72 p @9:38
use 38 77 origin @8:9
range 1 1 39 1
range 13 23 16 3
range 18 23 20 3
range 22 13 26 3
range 28 13 35 3
range 30 25 32 5
range 33 25 34 5
range 5 5 5 80
range 5 50 5 76
range 6 5 6 43
range 7 5 7 31
range 23 10 23 32
range 29 10 29 46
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
        self.assertEqual((area.kind, area.record, area.name, area.mark), ("method", "ShapeDesc", "Area", "*"))
        x = self.index.decls[(6, 25)]
        self.assertEqual((x.kind, x.record, x.name, x.mark, x.scope), ("field", "ShapeDesc", "x", "-", None))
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
        area = [u for u in self.index.uses if u.text == "Area"]
        self.assertEqual([self.index.is_forward(u) for u in area], [True])

    def test_members(self):
        ix = self.index
        # sh.x: the use is at the ".", the name after it
        x = ix.entry_at(29, 19)
        self.assertEqual((x.at, x.text, x.span.start), ((30, 19), "x", 19))
        self.assertEqual(ix.target(x), ("ext", "Index", "ShapeDesc.x"))
        self.assertEqual(ix.declaration(ix.target(x)), ix.decls[(6, 25)])
        self.assertEqual([(s.line, s.start, d) for s, d in ix.occurrences(ix.target(x))],
                         [(5, 24, True), (29, 19, False)])
        r = ix.entry_at(28, 33)
        self.assertEqual(ix.target(r), ("ext", "Index", "CircleDesc.r"))
        # the receiver's type, in the forward declaration and the body
        shape = [(s.line, s.start) for s, _ in ix.occurrences(("ext", "Index", "Shape"))]
        self.assertIn((11, 19), shape)
        self.assertIn((13, 17), shape)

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


class Members(unittest.TestCase):
    def setUp(self):
        self.index = index.parse(MEMBERS_OUTPUT, MEMBERS, "/p/Members.mod")
        self.lines = MEMBERS.splitlines()

    def text(self, span):
        return self.lines[span.line][span.start:span.end]

    def test_names_found(self):
        for d in self.index.decls.values():
            self.assertEqual(self.text(d.span), d.name, d)
        for u in self.index.uses:
            self.assertEqual(self.text(u.span), u.name, u)

    def test_imported_members(self):
        ix = self.index
        value = [u for u in ix.uses if u.text == "value"]
        self.assertEqual({ix.target(u) for u in value}, {("ext", "Lib", "NodeDesc.value")})
        # m.Show^ calls the base type's Show
        self.assertEqual(ix.target(ix.entry_at(18, 12)), ("ext", "Lib", "NodeDesc.Show"))
        self.assertIsNone(ix.declaration(("ext", "Lib", "NodeDesc.Show")))

    def test_record_paths(self):
        ix = self.index
        head = ix.decls[(6, 31)]
        self.assertEqual(ix.target(head), ("ext", "Members", "List.base.head"))
        pos_x = ix.decls[(5, 62)]
        self.assertEqual(ix.target(pos_x), ("ext", "Members", "NodeDesc.pos.x"))
        # the literal's x is Pt's, not pos's
        self.assertEqual(ix.target(ix.entry_at(7, 20)), ("ext", "Members", "Pt.x"))
        # a procedure's own record: no path, local to this module
        a = ix.decls[(23, 21)]
        self.assertEqual((a.record, ix.target(a)), (None, ("local", "/p/Members.mod", 23, 21)))
        self.assertEqual([(s.line, s.start) for s, _ in ix.occurrences(ix.target(a))],
                         [(22, 20), (24, 10)])

    def test_methods(self):
        ix = self.index
        size = ix.decls[(13, 23)]
        target = ix.target(size)
        self.assertEqual(target, ("ext", "Members", "NodeDesc.Size"))
        self.assertEqual([(s.line, s.start, d) for s, d in ix.occurrences(target)],
                         [(10, 24, False), (12, 22, True), (14, 57, False), (15, 6, False), (37, 23, False)])

    def test_overrides(self):
        ix = self.index
        self.assertEqual(ix.format, 2)
        size, show = ix.decls[(13, 23)], ix.decls[(18, 23)]
        leaf_size, leaf_show = ix.decls[(30, 25)], ix.decls[(33, 25)]
        self.assertEqual((size.overrides, size.overrides_external), (None, None))
        self.assertEqual((show.overrides, show.overrides_external), (None, "Lib.NodeDesc.Show"))
        self.assertEqual((leaf_size.overrides, leaf_show.overrides), ((13, 23), (18, 23)))
        # from either end, and only those connected
        self.assertEqual(ix.override_family(size), [size, leaf_size])
        self.assertEqual(ix.override_family(leaf_size), [size, leaf_size])
        self.assertEqual(ix.override_family(leaf_show), [show, leaf_show])
        # format 1 does not say: a method there overrides nothing
        old = index.parse(MEMBERS_OUTPUT.replace("poc-index 2", "poc-index 1", 1), MEMBERS)
        self.assertEqual(old.format, 1)


if __name__ == "__main__":
    unittest.main()
