import unittest

from pocls import poc

OUTPUT = """\
Main.Mod:5:10: error: undeclared identifier: y
Main.Mod:7:3: error: unknown imported module: Lib
Main.Mod: note: looked in: .
/x/Lib.Mod:3:1: note: declared here
poc: reading Main.Mod
2 error(s)
"""

INTERFACE = """\
MODULE Lib;
  CONST
    max* = 10;
  TYPE
    T* = RECORD a*: INTEGER END;
  VAR
    count-: INTEGER;
    a*: CHAR;
    b*: CHAR;
  PROCEDURE (VAR self: T) M*();
  PROCEDURE P*(x: INTEGER): INTEGER;
END Lib.
"""


class Output(unittest.TestCase):
    def test_parse(self):
        ds = poc.parse_output(OUTPUT)
        self.assertEqual(len(ds), 2)
        self.assertEqual((ds[0].file, ds[0].line, ds[0].column, ds[0].severity), ("Main.Mod", 5, 10, "error"))
        self.assertEqual(ds[0].message, "undeclared identifier: y")
        self.assertEqual(len(ds[1].notes), 2)
        self.assertEqual((ds[1].notes[0].line, ds[1].notes[0].message), (0, "looked in: ."))
        self.assertEqual(ds[1].notes[1].file, "/x/Lib.Mod")

    def test_declaration(self):
        d = poc.declaration_in_interface
        self.assertEqual(d(INTERFACE, "P"), "PROCEDURE P*(x: INTEGER): INTEGER;")
        self.assertEqual(d(INTERFACE, "max"), "CONST max* = 10;")
        self.assertEqual(d(INTERFACE, "T"), "TYPE T* = RECORD a*: INTEGER END;")
        self.assertEqual(d(INTERFACE, "count"), "VAR count-: INTEGER;")
        self.assertEqual(d(INTERFACE, "a"), "VAR a*: CHAR;")
        self.assertEqual(d(INTERFACE, "M"), "PROCEDURE (VAR self: T) M*();")
        self.assertIsNone(d(INTERFACE, "nothing"))

    def test_summary(self):
        self.assertEqual(poc.summarize_interface(INTERFACE),
                         INTERFACE.rstrip("\n").replace(
                             "MODULE Lib;",
                             "MODULE Lib;  (* 1 constant, 1 type, 3 variables, 2 procedures *)", 1))
        self.assertEqual(poc.summarize_interface("MODULE E;\nEND E.\n"),
                         "MODULE E;  (* nothing exported *)\nEND E.")
        consts = ["    c%d* = %d;" % (i, i) for i in range(30)]
        procs = ["  PROCEDURE P%d*(x: INTEGER);" % i for i in range(poc.SUMMARY_PROCEDURES + 3)]
        long = "\n".join(["MODULE Big;", "  IMPORT Lib;", "  CONST"] + consts
                         + ["  TYPE", "    T* = RECORD a*: INTEGER END;", "    U* = POINTER TO T;",
                            "  VAR", "    n-: INTEGER;"] + procs + ["END Big.", ""])
        names = ", ".join("c%d" % i for i in range(poc.SUMMARY_NAMES))
        self.assertEqual(poc.summarize_interface(long).splitlines(),
                         ["MODULE Big;  (* 30 constants, 2 types, 1 variable, %d procedures *)"
                          % (poc.SUMMARY_PROCEDURES + 3), "  IMPORT Lib;",
                          "  CONST %s, … (* 30 in all *)" % names,
                          "  TYPE T, U", "  VAR n"] + procs[:poc.SUMMARY_PROCEDURES]
                         + ["  (* and 3 more procedures *)", "END Big."])

    def test_declaration_position(self):
        d = poc.declaration_position
        lines = INTERFACE.splitlines()
        for name in ("P", "max", "T", "count", "a", "M"):
            line, column = d(INTERFACE, name)
            self.assertEqual(lines[line][column:column + len(name)], name, name)
        self.assertIsNone(d(INTERFACE, "nothing"))

    def test_interface_names(self):
        # the type-bound M is left out
        self.assertEqual(poc.interface_names(INTERFACE), [
            ("max", "CONST", "max* = 10"), ("T", "TYPE", "T* = RECORD a*: INTEGER END"),
            ("count", "VAR", "count-: INTEGER"), ("a", "VAR", "a*: CHAR"),
            ("b", "VAR", "b*: CHAR"), ("P", "PROCEDURE", "PROCEDURE P*(x: INTEGER): INTEGER")])


if __name__ == "__main__":
    unittest.main()
