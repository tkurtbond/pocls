import os
import unittest
from unittest import mock

from pocls import poc

from .helpers import temporary_directory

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


class Listings(unittest.TestCase):
    def test_kept_while_unchanged(self):
        """A directory is listed again only when it has changed, and a
        listing made just after a change is not kept."""
        with temporary_directory() as d:
            open(os.path.join(d, "A.Mod"), "w").close()
            old = 1_000_000_000_000_000_000
            os.utime(d, ns=(old, old))
            real = os.listdir
            with mock.patch("os.listdir", side_effect=real) as listed:
                self.assertEqual(poc._listdir(d), ["A.Mod"])
                self.assertEqual(poc._listdir(d), ["A.Mod"])
                self.assertEqual(listed.call_count, 1)
                open(os.path.join(d, "B.Mod"), "w").close()
                self.assertEqual(poc._listdir(d), ["A.Mod", "B.Mod"])
                self.assertEqual(poc._listdir(d), ["A.Mod", "B.Mod"])
                self.assertEqual(listed.call_count, 3)
                os.utime(d, ns=(old, old))
                self.assertEqual(poc._listdir(d), ["A.Mod", "B.Mod"])
                self.assertEqual(poc._listdir(d), ["A.Mod", "B.Mod"])
                self.assertEqual(listed.call_count, 4)
        self.assertEqual(poc._listdir(d), [])


class Stamps(unittest.TestCase):
    def test_file_stamp(self):
        """A file's stamp changes with it; none for one changed just now,
        or one that is not there."""
        with temporary_directory() as d:
            path = os.path.join(d, "A.Mod")
            with open(path, "w") as f:
                f.write("MODULE A; END A.")
            self.assertIsNone(poc.file_stamp(path))
            old = 1_000_000_000_000_000_000
            os.utime(path, ns=(old, old))
            first = poc.file_stamp(path)
            self.assertEqual(first[:2], (old, len("MODULE A; END A.")))
            with open(path, "a") as f:
                f.write("\n")
            os.utime(path, ns=(old, old))
            self.assertNotEqual(poc.file_stamp(path), first)
            self.assertIsNone(poc.file_stamp(os.path.join(d, "B.Mod")))
