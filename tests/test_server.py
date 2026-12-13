"""pocls end to end: the server run as the editor runs it, with the real
poc ($POCLS_TEST_POC, else poc on the PATH). Skipped when there is no
poc; the tests of the name index, when it does not write one (-index).
The server is $POCLS_TEST_SERVER, a command split as a shell would split
it (poclso, D4), else this pocls. These tests see only what a server
says and writes (LSP, its log, its cache), so any server can be held to
them; tests of pocls's Python are in test_internals.py."""

import os
import shlex
import shutil
import signal
import subprocess
import sys
import time
import unittest
from pathlib import Path

from pocls.rpc import Connection   # the test's side of the framing, not the server's

from .helpers import ROOT, temporary_directory

LIB = """\
MODULE Lib;
CONST max* = 10;
TYPE T* = RECORD a*: INTEGER END;
VAR count*: INTEGER;
PROCEDURE P*(x: INTEGER): INTEGER;
BEGIN RETURN x + 1
END P;
END Lib.
"""

MAIN = """\
MODULE Main;
IMPORT L := Lib;
VAR n: INTEGER;
BEGIN
  n := L.P(L.max);
  n := undeclared
END Main.
"""


POC = os.environ.get("POCLS_TEST_POC") or "poc"

SERVER = (shlex.split(os.environ.get("POCLS_TEST_SERVER") or "")
          or [sys.executable, os.path.join(ROOT, "bin", "pocls")])


def _has_index() -> bool:
    try:
        said = subprocess.run([POC, "-help"], capture_output=True, timeout=30)
    except OSError:
        return False
    return b"-index" in said.stdout + said.stderr


HAS_INDEX = bool(shutil.which(POC)) and _has_index()

USES = """\
MODULE Uses;
IMPORT L := Lib;
VAR n: INTEGER; total: INTEGER;
PROCEDURE Add*(n: INTEGER);
BEGIN total := total + n + L.P(L.max)
END Add;
BEGIN
  n := 1; Add(n)
END Uses.
"""

MEMBERS = """\
MODULE Members;
IMPORT L := Lib;
TYPE R = POINTER TO RD; RD = RECORD n: INTEGER END; E = POINTER TO RECORD (RD) END;
VAR t: L.T; r: R;
PROCEDURE (p: R) Get(): INTEGER;
BEGIN RETURN p.n + t.a
END Get; PROCEDURE (s: E) Get(): INTEGER; BEGIN RETURN s.Get^() END Get;
BEGIN
  NEW(r); r.n := r.Get()
END Members.
"""


WRAP = """\
MODULE Wrap;
IMPORT Lib;
VAR v*: Lib.T;
END Wrap.
"""

FAR = """\
MODULE Far;
IMPORT Wrap;
PROCEDURE Q;
  VAR i: SET;
BEGIN i := {}; Wrap.v.a := 1
END Q;
END Far.
"""

SHAPES = """\
MODULE Shapes;
TYPE Shape* = POINTER TO ShapeDesc; ShapeDesc* = RECORD x*: INTEGER END;
PROCEDURE (s: Shape) Draw*(): INTEGER; BEGIN RETURN s.x END Draw;
END Shapes.
"""

FILL = """\
MODULE Fill;
IMPORT S := Shapes;
TYPE Box* = POINTER TO RECORD (S.ShapeDesc) END;
VAR b: Box; n: INTEGER;
PROCEDURE (b: Box) Draw*(): INTEGER; BEGIN RETURN b.Draw^() + 1 END Draw;
BEGIN NEW(b); n := b.Draw(); b.x := 2
END Fill.
"""


@unittest.skipUnless(shutil.which(POC), "no poc")
class EndToEnd(unittest.TestCase):
    def setUp(self):
        self.begin()

    def begin(self, workspace=None, **options):
        """A project of Lib and Main, and pocls started on it with options
        (workspace: more of the client's workspace capabilities)."""
        self.tmp = temporary_directory()
        self.dir = os.path.join(self.tmp.name, "project")
        os.mkdir(self.dir)
        for name, text in (("Lib.Mod", LIB), ("Main.Mod", MAIN)):
            with open(os.path.join(self.dir, name), "w") as f:
                f.write(text)
        self.main_uri = Path(self.dir, "Main.Mod").as_uri()
        self.lib_uri = Path(self.dir, "Lib.Mod").as_uri()
        self.start(workspace, **options)

    def start(self, workspace=None, folders=None, **options):
        """folders: the workspace folders, if not just the project's."""
        env = dict(os.environ, POC_IMPORT_PATH="")
        self.proc = subprocess.Popen(SERVER + ["--log", os.path.join(self.tmp.name, "log")],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
        self.conn = Connection(self.proc.stdout.fileno(), self.proc.stdin.fileno())
        self.next_id = 0
        self.notifications = []
        more = {} if folders is None else {"workspaceFolders": [
            {"uri": Path(f).as_uri(), "name": os.path.basename(f)} for f in folders]}
        result = self.request("initialize", {
            "processId": os.getpid(), "rootUri": Path(self.dir).as_uri(), **more,
            "capabilities": {"general": {"positionEncodings": ["utf-8", "utf-16"]},
                             "workspace": {"applyEdit": True, "workspaceEdit": {
                                 "documentChanges": True, "changeAnnotationSupport": {}},
                                 **(workspace or {})}},
            "initializationOptions": {"cacheDir": os.path.join(self.tmp.name, "cache"),
                                      "debounceMs": 50, "poc": shutil.which(POC), **options}})
        self.assertEqual(result["capabilities"]["positionEncoding"], "utf-8")
        self.capabilities = result["capabilities"]
        self.server_name = result.get("serverInfo", {}).get("name")
        self.notify("initialized", {})

    def tearDown(self):
        try:
            self.stop()
        finally:
            self.tmp.cleanup()

    def stop(self):
        try:
            self.request("shutdown", None)
            self.notify("exit", None)
            self.assertEqual(self.proc.wait(10), 0)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
            self.proc.stdin.close()
            self.proc.stdout.close()

    def notify(self, method, params):
        self.conn.write_message({"jsonrpc": "2.0", "method": method, "params": params})

    def request(self, method, params):
        self.next_id += 1
        self.conn.write_message({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params})
        while True:
            m = self.conn.read_message(30)
            self.assertIsNotNone(m, "no answer to " + method)
            if m.get("id") == self.next_id:
                self.assertNotIn("error", m)
                return m["result"]
            self.notifications.append(m)

    def request_error(self, method, params):
        """The error answering a request that fails."""
        self.next_id += 1
        self.conn.write_message({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params})
        while True:
            m = self.conn.read_message(30)
            self.assertIsNotNone(m, "no answer to " + method)
            if m.get("id") == self.next_id:
                self.assertIn("error", m)
                return m["error"]
            self.notifications.append(m)

    def diagnostics(self, uri):
        """The next diagnostics published for uri."""
        while True:
            for i, m in enumerate(self.notifications):
                if m.get("method") == "textDocument/publishDiagnostics" and m["params"]["uri"] == uri:
                    del self.notifications[i]
                    return m["params"]["diagnostics"]
            m = self.conn.read_message(30)
            self.assertIsNotNone(m, "no diagnostics for " + uri)
            self.notifications.append(m)

    def open(self, uri, text):
        self.notify("textDocument/didOpen", {"textDocument": {
            "uri": uri, "languageId": "oberon", "version": 1, "text": text}})

    def test_everything(self):
        self.open(self.main_uri, MAIN)
        ds = self.diagnostics(self.main_uri)
        self.assertEqual(len(ds), 1, ds)
        self.assertIn("undeclared", ds[0]["message"])
        self.assertEqual(ds[0]["range"], {"start": {"line": 5, "character": 7},
                                          "end": {"line": 5, "character": 17}})

        # hover and definition on L.P
        pos = {"line": 4, "character": MAIN.splitlines()[4].index("P(")}
        doc = {"uri": self.main_uri}
        hover = self.request("textDocument/hover", {"textDocument": doc, "position": pos})
        # from Lib's interface, or with an index from its source, no ";"
        self.assertIn("PROCEDURE P*(x: INTEGER): INTEGER", hover["contents"]["value"])
        self.assertIn("(* Lib *)", hover["contents"]["value"])
        where = self.request("textDocument/definition", {"textDocument": doc, "position": pos})
        self.assertEqual(where["uri"], self.lib_uri)
        self.assertEqual(where["range"]["start"], {"line": 4, "character": 10})
        where = self.request("textDocument/definition", {"textDocument": doc, "position": {"line": 1, "character": 7}})
        self.assertEqual((where["uri"], where["range"]["start"]), (self.lib_uri, {"line": 0, "character": 7}))
        # the module's own name in "L := Lib" too
        at_lib = {"line": 1, "character": MAIN.splitlines()[1].index("Lib") + 1}
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at_lib})
        self.assertEqual((where["uri"], where["range"]["start"]), (self.lib_uri, {"line": 0, "character": 7}))
        hover = self.request("textDocument/hover", {"textDocument": doc, "position": at_lib})
        self.assertIn("PROCEDURE P*(x: INTEGER): INTEGER;", hover["contents"]["value"])
        hover = self.request("textDocument/hover", {"textDocument": doc, "position": {"line": 4, "character": 2}})
        self.assertIn("VAR n: INTEGER", hover["contents"]["value"])

        symbols = self.request("textDocument/documentSymbol", {"textDocument": doc})
        self.assertEqual(symbols[0]["name"], "Main")
        self.assertEqual([c["name"] for c in symbols[0]["children"]], ["n"])

        # an unsaved change to Lib reaches Main; Lib's own errors go to Lib
        self.open(self.lib_uri, LIB.replace("PROCEDURE P*", "PROCEDURE Q*").replace("END P;", "END Q;"))
        ds = self.diagnostics(self.main_uri)
        self.assertTrue(any("L.P" in d["message"] for d in ds), ds)
        qualified = next(d for d in ds if "L.P" in d["message"])
        self.assertEqual(qualified["range"], {"start": {"line": 4, "character": 7},
                                              "end": {"line": 4, "character": 10}})
        self.assertEqual(len(ds), 2, ds)

        broken = LIB.replace("RETURN x + 1", "RETURN y")
        self.notify("textDocument/didChange", {"textDocument": {"uri": self.lib_uri, "version": 2},
                                               "contentChanges": [{"text": broken}]})
        ds = self.diagnostics(self.lib_uri)
        self.assertEqual(len(ds), 1, ds)
        self.assertEqual(ds[0]["range"]["start"]["line"], 5)
        # Lib's last good interface is kept, so Main, which reads nothing
        # new, is not checked again
        self.settle(self.main_uri)
        self.assertEqual(self.unchanged()[-1:], [os.path.join(self.dir, "Main.Mod")])

        self.notify("textDocument/didClose", {"textDocument": {"uri": self.lib_uri}})
        self.assertEqual(self.diagnostics(self.lib_uri), [])
        ds = self.diagnostics(self.main_uri)
        self.assertEqual(len(ds), 1, ds)

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_index(self):
        uses = USES
        uri = Path(self.dir, "Uses.Mod").as_uri()
        self.open(self.lib_uri, LIB)
        self.open(uri, uses)
        self.settle(uri)
        self.assertFalse(any(m.get("method") == "textDocument/publishDiagnostics"
                             and m["params"]["uri"] == uri for m in self.notifications))
        lines = uses.splitlines()
        doc = {"uri": uri}

        def at(line, word, nth=0):
            column = -1
            for _ in range(nth + 1):
                column = lines[line].index(word, column + 1)
            return {"line": line, "character": column}

        def ranges(locations):
            return sorted((loc["range"]["start"]["line"], loc["range"]["start"]["character"],
                           loc["range"]["end"]["character"]) for loc in locations)

        # the n in Add is its parameter, which the scanner cannot tell
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at(4, "n ")})
        self.assertEqual((where["uri"], where["range"]["start"]), (uri, at(3, "n:")))
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at(7, "n")})
        self.assertEqual(where["range"]["start"], at(2, "n:"))
        # the module's n: declared, and used twice in the body; not Add's
        marks = self.request("textDocument/documentHighlight", {"textDocument": doc, "position": at(7, "n")})
        self.assertEqual(ranges(marks), [(2, 4, 5), (7, 2, 3), (7, 14, 15)])
        found = self.request("textDocument/references", {"textDocument": doc, "position": at(4, "total"),
                                                         "context": {"includeDeclaration": True}})
        self.assertEqual(ranges(found), [(2, 16, 21), (4, 6, 11), (4, 15, 20)])
        # L.P: Lib's declaration, Lib being open, the use in Uses, and the
        # one in Main, which is not open
        found = self.request("textDocument/references", {"textDocument": doc, "position": at(4, "P("),
                                                         "context": {"includeDeclaration": True}})
        self.assertEqual(sorted((loc["uri"], loc["range"]["start"]["line"]) for loc in found),
                         sorted([(self.lib_uri, 4), (self.main_uri, 4), (uri, 4)]))

        # rename
        edit = self.request("textDocument/rename", {"textDocument": doc, "position": at(2, "n:"),
                                                    "newName": "count"})
        self.assertEqual(ranges({"range": e["range"]} for e in edit["changes"][uri]),
                         [(2, 4, 5), (7, 2, 3), (7, 14, 15)])
        self.assertTrue(all(e["newText"] == "count" for e in edit["changes"][uri]))
        prepared = self.request("textDocument/prepareRename", {"textDocument": doc, "position": at(4, "n ")})
        self.assertEqual(prepared["placeholder"], "n")
        for position, name, why in ((at(2, "n:"), "total", "already a name"),
                                    (at(2, "n:"), "INTEGER", "predeclared"),
                                    (at(2, "n:"), "2x", "not an identifier"),
                                    (at(4, "P("), "Q", "another module"),
                                    (at(3, "Add"), "Sum", "exported")):
            error = self.request_error("textDocument/rename", {"textDocument": doc, "position": position,
                                                               "newName": name})
            self.assertIn(why, error["message"])

        # a request just after an edit is answered from the new text
        edited = uses.replace("  n := 1; Add(n)", "  Add(n); n := 1")
        self.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2},
                                               "contentChanges": [{"text": edited}]})
        lines = edited.splitlines()
        marks = self.request("textDocument/documentHighlight", {"textDocument": doc, "position": at(7, "n")})
        self.assertEqual(ranges(marks), [(2, 4, 5), (7, 6, 7), (7, 10, 11)])
        # a text that does not parse: no index from a poc before parser
        # recovery (Peaseblossom's PLAN.md item 25, step 3), and an index of
        # what parsed from one after it; either way no rename, and a
        # definition is still found
        self.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 3},
                                               "contentChanges": [{"text": edited.replace("VAR n", "VAR n,")}]})
        error = self.request_error("textDocument/rename", {"textDocument": doc, "position": at(7, "n"),
                                                           "newName": "m"})
        self.assertRegex(error["message"], "no index|errors")
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at(7, "n")})
        self.assertEqual(where["range"]["start"], {"line": 2, "character": 4})

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_members(self):
        uri = Path(self.dir, "Members.Mod").as_uri()
        self.open(uri, MEMBERS)
        self.settle(uri)
        lines = MEMBERS.splitlines()
        doc = {"uri": uri}

        def at(line, word, nth=0):
            column = -1
            for _ in range(nth + 1):
                column = lines[line].index(word, column + 1)
            return {"line": line, "character": column}

        def ranges(locations):
            return sorted((loc["range"]["start"]["line"], loc["range"]["start"]["character"],
                           loc["range"]["end"]["character"]) for loc in locations)

        # t.a: Lib's field, by the scanner while Lib is not open
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at(5, "a")})
        self.assertEqual((where["uri"], where["range"]["start"]),
                         (self.lib_uri, {"line": 2, "character": 17}))
        # p.n, r.n: the field n
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at(8, "n ")})
        self.assertEqual(where["range"]["start"], at(2, "n:"))
        marks = self.request("textDocument/documentHighlight", {"textDocument": doc, "position": at(2, "n:")})
        self.assertEqual(ranges(marks), [(2, 36, 37), (5, 15, 16), (8, 12, 13)])
        # r.Get(): the type-bound procedure
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at(8, "Get")})
        self.assertEqual(where["range"]["start"], at(4, "Get"))

        # renaming a field, and a receiver's type
        edit = self.request("textDocument/rename", {"textDocument": doc, "position": at(5, "n "),
                                                    "newName": "m"})
        self.assertEqual(ranges({"range": e["range"]} for e in edit["changes"][uri]),
                         [(2, 36, 37), (5, 15, 16), (8, 12, 13)])
        edit = self.request("textDocument/rename", {"textDocument": doc, "position": at(2, "R "),
                                                    "newName": "S"})
        self.assertEqual(ranges({"range": e["range"]} for e in edit["changes"][uri]),
                         [(2, 5, 6), (3, 15, 16), (4, 14, 15)])
        error = self.request_error("textDocument/rename", {"textDocument": doc, "position": at(5, "a"),
                                                           "newName": "zz"})
        self.assertIn("another module", error["message"])
        # a type-bound procedure, with the one that overrides it, from a
        # poc whose index says what overrides what (Peaseblossom's PLAN.md
        # item 25, step 2b), and each END's name
        said = subprocess.run([POC, "-check", "-index", "Lib.Mod"], cwd=self.dir,
                              capture_output=True, text=True, timeout=60)
        position = {"textDocument": doc, "position": at(6, "Get", 1), "newName": "Fetch"}
        if "poc-index 1\n" in said.stdout:
            error = self.request_error("textDocument/rename", position)
            self.assertIn("newer poc", error["message"])
        else:
            edit = self.request("textDocument/rename", position)
            self.assertEqual(ranges({"range": e["range"]} for e in edit["changes"][uri]),
                             sorted([(4, at(4, "Get")["character"], at(4, "Get")["character"] + 3)]
                                    + [(6, at(6, "Get", k)["character"], at(6, "Get", k)["character"] + 3)
                                       for k in range(4)]
                                    + [(8, at(8, "Get")["character"], at(8, "Get")["character"] + 3)]))

        # with Lib open, by its index; and its declaration among the references
        self.open(self.lib_uri, LIB)
        self.settle(self.lib_uri)
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at(5, "a")})
        self.assertEqual(where["range"]["start"], {"line": 2, "character": 17})
        found = self.request("textDocument/references", {"textDocument": doc, "position": at(5, "a"),
                                                         "context": {"includeDeclaration": True}})
        self.assertEqual(sorted((loc["uri"], loc["range"]["start"]["line"]) for loc in found),
                         [(self.lib_uri, 2), (uri, 5)])

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_rename_imported_base(self):
        """A field or type-bound procedure is not renamed to a member of
        an imported base type, one the module never names."""
        with open(os.path.join(self.dir, "Shapes.Mod"), "w") as f:
            f.write(SHAPES)
        text = ("MODULE Ext;\n"
                "IMPORT L := Lib, S := Shapes;\n"
                "TYPE R = RECORD (L.T) n: INTEGER; h: PROCEDURE; m: INTEGER END;\n"
                "  B* = POINTER TO RECORD (S.ShapeDesc) k*: INTEGER END;\n"
                "PROCEDURE (b: B) Size(): INTEGER; BEGIN RETURN b.k END Size;\n"
                "END Ext.\n")
        uri = Path(self.dir, "Ext.Mod").as_uri()
        self.open(uri, text)
        self.settle(uri)

        def rename(line, word, new):
            params = {"textDocument": {"uri": uri}, "newName": new, "position": {
                "line": line, "character": text.splitlines()[line].index(word)}}
            self.next_id += 1
            self.conn.write_message({"jsonrpc": "2.0", "id": self.next_id,
                                     "method": "textDocument/rename", "params": params})
            while True:
                m = self.conn.read_message(30)
                self.assertIsNotNone(m, "no answer to rename")
                if m.get("id") == self.next_id:
                    return m["error"]["message"] if "error" in m else m["result"]
                self.notifications.append(m)

        self.assertIn("base type of n's record", rename(2, "n:", "a"))
        self.assertIn("L.T", rename(2, "n:", "a"))
        self.assertIn("L.T", rename(2, "m:", "a"))      # after a field of a procedure type
        self.assertIsInstance(rename(2, "n:", "z"), dict)
        said = subprocess.run([POC, "-check", "-index", "Lib.Mod"], cwd=self.dir,
                              capture_output=True, text=True, timeout=60)
        if "poc-index 1\n" not in said.stdout:
            self.assertIn("S.ShapeDesc", rename(4, "Size", "Draw"))   # bound to S.Shape
            self.assertIn("S.ShapeDesc", rename(4, "Size", "x"))
            self.assertIsInstance(rename(4, "Size", "Area"), dict)
        # across the project, an exported field
        error = self.request_error("workspace/executeCommand", {
            "command": "pocls.renameAcrossProject", "arguments": [{
                "textDocument": {"uri": uri}, "newName": "x", "preview": True,
                "position": {"line": 3, "character": text.splitlines()[3].index("k*")}}]})
        self.assertIn("S.ShapeDesc", error["message"])

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_rename_extended_elsewhere(self):
        """Across the project, a new name is checked against the members
        of an extension in a module that never names the target."""
        plain = ("MODULE Plain;\n"
                 "IMPORT S := Shapes;\n"
                 "TYPE P = RECORD (S.ShapeDesc) y: INTEGER END; Q = POINTER TO P;\n"
                 "  A = S.ShapeDesc; E = RECORD (A) w: INTEGER END;\n"
                 "  U = RECORD v: INTEGER END; P2 = RECORD (P) z: INTEGER END;\n"
                 "PROCEDURE (q: Q) Area(): INTEGER; BEGIN RETURN 0 END Area;\n"
                 "END Plain.\n")
        for name, text in (("Shapes.Mod", SHAPES), ("Plain.Mod", plain)):
            with open(os.path.join(self.dir, name), "w") as f:
                f.write(text)
        uri = Path(self.dir, "Shapes.Mod").as_uri()
        self.open(uri, SHAPES)
        self.settle(uri)
        lines = SHAPES.splitlines()

        def across(line, word, new):
            params = {"command": "pocls.renameAcrossProject", "arguments": [{
                "textDocument": {"uri": uri}, "newName": new, "preview": True,
                "position": {"line": line, "character": lines[line].index(word)}}]}
            self.next_id += 1
            self.conn.write_message({"jsonrpc": "2.0", "id": self.next_id,
                                     "method": "workspace/executeCommand", "params": params})
            while True:
                m = self.conn.read_message(30)
                self.assertIsNotNone(m, "no answer")
                if m.get("id") == self.next_id:
                    return m["error"]["message"] if "error" in m else m["result"]
                self.notifications.append(m)

        error = across(1, "x*", "y")
        self.assertIn("Plain.Mod", error)
        self.assertIn("extends x's record", error)
        self.assertIn("Plain.Mod", across(1, "x*", "w"))     # through A = S.ShapeDesc
        self.assertIn("Plain.Mod", across(1, "x*", "z"))     # P2 extends P
        self.assertEqual(across(1, "x*", "v")["places"], 2)  # U extends nothing
        said = subprocess.run([POC, "-check", "-index", "Shapes.Mod"], cwd=self.dir,
                              capture_output=True, text=True, timeout=60)
        if "poc-index 1\n" not in said.stdout:
            self.assertIn("Plain.Mod", across(2, "Draw", "Area"))
            self.assertIsInstance(across(2, "Draw", "Paint"), dict)

    def log_lines(self, word):
        with open(os.path.join(self.tmp.name, "log"), encoding="utf-8") as f:
            return [line for line in f if word in line]

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_background_index(self):
        """While idle, the project's modules that are not open are indexed,
        so that references across them need no check; not when the
        setting says no."""
        main = os.path.join(self.dir, "Main.Mod")
        deadline = time.monotonic() + 60
        while not self.log_lines("indexed %s while idle" % main):
            self.assertLess(time.monotonic(), deadline, "Main.Mod not indexed")
            time.sleep(0.1)
        self.open(self.lib_uri, LIB)
        self.settle(self.lib_uri)
        found = self.request("textDocument/references", {
            "textDocument": {"uri": self.lib_uri}, "position": {"line": 1, "character": 6},
            "context": {"includeDeclaration": False}})
        self.assertEqual([loc["uri"] for loc in found], [self.main_uri])
        self.assertEqual(self.log_lines("for a request"), [])
        # turned off: nothing indexed while idle, the request does it
        self.stop()
        self.tmp.cleanup()
        self.begin(indexInBackground=False)
        time.sleep(1)
        self.open(self.lib_uri, LIB)
        self.settle(self.lib_uri)
        found = self.request("textDocument/references", {
            "textDocument": {"uri": self.lib_uri}, "position": {"line": 1, "character": 6},
            "context": {"includeDeclaration": False}})
        self.assertEqual([loc["uri"] for loc in found], [self.main_uri])
        self.assertEqual(self.log_lines("while idle"), [])
        main = os.path.join(self.dir, "Main.Mod")
        self.assertEqual(len(self.log_lines("indexing %s for a request" % main)), 1)

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_definition_member_indexed(self):
        """The definition of a member of a module that is not open, by that
        module's index, made for the request if need be: the field Item,
        not the type Item that the field before it has."""
        self.stop()
        self.tmp.cleanup()
        self.begin(indexInBackground=False)
        far = ("MODULE Far;\n"
               "TYPE Item* = INTEGER;\n"
               "  List* = RECORD first*: Item; Item*: INTEGER END;\n"
               "END Far.\n")
        with open(os.path.join(self.dir, "Far.Mod"), "w") as f:
            f.write(far)
        text = ("MODULE Main;\n"
                "IMPORT Far;\n"
                "VAR l: Far.List;\n"
                "BEGIN l.Item := 1\n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.settle(self.main_uri)
        where = self.request("textDocument/definition", {
            "textDocument": {"uri": self.main_uri},
            "position": {"line": 3, "character": text.splitlines()[3].index("Item")}})
        line = far.splitlines()[2]
        self.assertEqual(where["uri"], Path(self.dir, "Far.Mod").as_uri())
        self.assertEqual(where["range"]["start"], {"line": 2, "character": line.index("Item*")})
        far_path = os.path.join(self.dir, "Far.Mod")
        self.assertEqual(len(self.log_lines("indexing %s for a request" % far_path)), 1)

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_hover_external_indexed(self):
        """Hover on a name another module declares, that module not open:
        by its index, made for the request if need be, with the module
        named; a field of its records too, which has no other hover."""
        self.stop()
        self.tmp.cleanup()
        self.begin(indexInBackground=False)
        far = ("MODULE Far;\n"
               "TYPE List* = RECORD (* a list *)\n"
               "    first*: INTEGER;\n"
               "    sub*: RECORD g*: CHAR END\n"
               "  END;\n"
               "PROCEDURE P*(x: INTEGER): INTEGER;\n"
               "BEGIN RETURN x\n"
               "END P;\n"
               "END Far.\n")
        far_path = os.path.join(self.dir, "Far.Mod")
        with open(far_path, "w") as f:
            f.write(far)
        text = ("MODULE Main;\n"
                "IMPORT Far;\n"
                "VAR l: Far.List;\n"
                "BEGIN l.first := Far.P(1); l.sub.g := 0X\n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.settle(self.main_uri)
        lines = text.splitlines()

        def hover(line, word):
            position = {"line": line, "character": lines[line].index(word)}
            found = self.request("textDocument/hover", {"textDocument": {"uri": self.main_uri},
                                                        "position": position})
            return found["contents"]["value"] if found else None

        self.assertEqual(hover(3, "first"), "```oberon\nfirst*: INTEGER\n(* a field of Far.List *)\n```")
        self.assertEqual(hover(3, "g :"), "```oberon\ng*: CHAR\n(* a field of Far.List.sub *)\n```")
        self.assertEqual(hover(2, "List"), "```oberon\nTYPE List* = RECORD (* a list *)\n"
                         "  first*: INTEGER;\n  sub*: RECORD g*: CHAR END\nEND\n(* Far *)\n```")
        self.assertEqual(hover(3, "P("), "```oberon\nPROCEDURE P*(x: INTEGER): INTEGER\n(* Far *)\n```")
        self.assertEqual(len(self.log_lines("indexing %s for a request" % far_path)), 1)

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_background_index_open(self):
        """An open module is not indexed while idle, even one with no index
        (poc failed on it): the editor's checks are its."""
        self.stop()
        self.addCleanup(self.tmp.cleanup)   # the first pocls's, now the script's
        failing = os.path.join(self.tmp.name, "failing-poc")
        with open(failing, "w") as f:   # poc, but failing to check a text marked so
            f.write("#!%s\n"
                    "import os, sys\n"
                    "if '-check' in sys.argv:\n"
                    "    with open(sys.argv[-1]) as f:\n"
                    "        if '(* fail *)' in f.read():\n"
                    "            sys.exit(3)\n"
                    "os.execv(%r, [%r] + sys.argv[1:])\n"
                    % (sys.executable, shutil.which(POC), shutil.which(POC)))
        os.chmod(failing, 0o755)
        self.begin(poc=failing)
        lib = os.path.join(self.dir, "Lib.Mod")
        deadline = time.monotonic() + 60
        while len(self.log_lines("while idle in")) < 2:
            self.assertLess(time.monotonic(), deadline, "Lib.Mod and Main.Mod not indexed")
            time.sleep(0.1)
        self.open(self.lib_uri, "(* fail *)\n" + LIB)
        messages = [d["message"] for d in self.diagnostics(self.lib_uri)]
        self.assertTrue(messages[0].startswith("poc failed"), messages)
        for _ in range(3):
            self.request("textDocument/hover", {"textDocument": {"uri": self.lib_uri},
                                                "position": {"line": 2, "character": 6}})
        self.assertEqual(len(self.log_lines("module(s) while idle")), 1)
        self.assertEqual(len(self.log_lines("indexed %s while idle" % lib)), 1)

    def test_watched_files(self):
        """A client that can be asked is asked to tell of the sources changed
        on disk, those on the import path outside the workspace too; a
        change checks the open modules again, and indexes the module again."""
        self.stop()
        self.tmp.cleanup()
        self.begin({"didChangeWatchedFiles": {"dynamicRegistration": True,
                                              "relativePatternSupport": True}})
        self.open(self.main_uri, MAIN)
        before = self.diagnostics(self.main_uri)
        sent = [m for m in self.notifications if m.get("method").endswith("registerCapability")]
        self.assertEqual([m["method"] for m in sent], ["client/registerCapability"])
        [registration] = sent[0]["params"]["registrations"]
        self.assertEqual(registration["method"], "workspace/didChangeWatchedFiles")
        self.assertEqual(registration["registerOptions"]["watchers"], [{"globPattern": "**/*.{Mod,mod}"}])
        lib = os.path.join(self.dir, "Lib.Mod")
        if HAS_INDEX:
            deadline = time.monotonic() + 60
            while not self.log_lines("indexed %s while idle" % lib):
                self.assertLess(time.monotonic(), deadline, "Lib.Mod not indexed")
                time.sleep(0.1)
        with open(lib, "w") as f:
            f.write(LIB.replace("CONST max* = 10;", ""))
        self.notify("workspace/didChangeWatchedFiles", {"changes": [{"uri": self.lib_uri, "type": 2}]})
        after = self.diagnostics(self.main_uri)
        self.assertEqual(len(after), len(before) + 1)
        self.assertIn("max", after[0]["message"] + after[1]["message"])
        if HAS_INDEX:
            deadline = time.monotonic() + 60
            while len(self.log_lines("indexed %s while idle" % lib)) < 2:
                self.assertLess(time.monotonic(), deadline, "Lib.Mod not indexed again")
                time.sleep(0.1)
        # an import path: one directory in the workspace, one outside it
        elsewhere = os.path.join(self.tmp.name, "elsewhere")
        for d in (os.path.join(self.dir, "inside"), elsewhere):
            os.mkdir(d)
        self.notify("workspace/didChangeConfiguration", {"settings": {"pocls": {
            "importPath": ["inside", elsewhere]}}})
        self.request("textDocument/documentSymbol", {"textDocument": {"uri": self.main_uri}})
        sent = [m for m in self.notifications if m.get("method").endswith("registerCapability")]
        self.assertEqual([m["method"] for m in sent], ["client/registerCapability",
                                                     "client/unregisterCapability",
                                                     "client/registerCapability"])
        self.assertEqual(sent[2]["params"]["registrations"][0]["registerOptions"]["watchers"], [
            {"globPattern": "**/*.{Mod,mod}"},
            {"globPattern": {"baseUri": Path(elsewhere).as_uri(), "pattern": "*.{Mod,mod}"}}])
        self.diagnostics(self.main_uri)   # checked again for the settings
        # another setting: the same watchers, not asked again
        self.notify("workspace/didChangeConfiguration", {"settings": {"pocls": {
            "importPath": ["inside", elsewhere], "strict": True}}})
        self.settle(self.main_uri)
        self.assertEqual(len([m for m in self.notifications
                              if m.get("method").endswith("registerCapability")]), 3)
        # an open module's file, and a file that is not a source: nothing
        checks = len(self.log_lines("checked ")) + len(self.log_lines("unchanged "))
        with open(os.path.join(self.dir, "notes.txt"), "w") as f:
            f.write("notes\n")
        self.notify("workspace/didChangeWatchedFiles", {"changes": [
            {"uri": self.main_uri, "type": 2}, {"uri": Path(self.dir, "notes.txt").as_uri(), "type": 1}]})
        self.settle(self.main_uri)
        self.assertEqual(len(self.log_lines("checked ")) + len(self.log_lines("unchanged ")), checks)

    def test_no_watched_files(self):
        """A client that cannot be asked is not."""
        self.open(self.main_uri, MAIN)
        self.diagnostics(self.main_uri)
        self.assertEqual([m for m in self.notifications if m.get("method") == "client/registerCapability"], [])

    @unittest.skipIf(HAS_INDEX, "poc writes a name index")
    def test_no_background_index(self):
        """With a poc that writes no name index, nothing is done while idle."""
        self.open(self.lib_uri, LIB)
        self.settle(self.lib_uri)
        for _ in range(3):
            self.request("textDocument/hover", {"textDocument": {"uri": self.lib_uri},
                                                "position": {"line": 1, "character": 6}})
        self.assertEqual(self.log_lines("while idle"), [])

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_project(self):
        """References reach the project's modules that are not open, those
        that import the module through another too; hover and the outline
        from the index."""
        for name, text in (("Wrap.Mod", WRAP), ("Far.Mod", FAR)):
            with open(os.path.join(self.dir, name), "w") as f:
                f.write(text)
        far_uri = Path(self.dir, "Far.Mod").as_uri()
        self.open(self.lib_uri, LIB)
        self.settle(self.lib_uri)
        lines = LIB.splitlines()
        doc = {"uri": self.lib_uri}

        def at(line, word, text=LIB):
            return {"line": line, "character": text.splitlines()[line].index(word)}

        def places(found):
            return sorted((loc["uri"], loc["range"]["start"]["line"], loc["range"]["start"]["character"])
                          for loc in found)

        # T's field a: used in Far, through Wrap's v, Far not importing Lib
        found = self.request("textDocument/references", {"textDocument": doc, "position": at(2, "a*"),
                                                         "context": {"includeDeclaration": True}})
        self.assertEqual(places(found), sorted([(self.lib_uri, 2, at(2, "a*")["character"]),
                                       (far_uri, 4, at(4, "a :", FAR)["character"])]))
        found = self.request("textDocument/references", {"textDocument": doc, "position": at(2, "T*"),
                                                         "context": {"includeDeclaration": False}})
        self.assertEqual(places(found),
                         [(Path(self.dir, "Wrap.Mod").as_uri(), 2, at(2, "T;", WRAP)["character"])])
        # max: in Main, which is not open
        found = self.request("textDocument/references", {"textDocument": doc, "position": at(1, "max"),
                                                         "context": {"includeDeclaration": False}})
        self.assertEqual(places(found), [(self.main_uri, 4, at(4, "max", MAIN)["character"])])

        # hover on what the outline does not have: a parameter, a field
        hover = self.request("textDocument/hover", {"textDocument": doc, "position": at(5, "x ")})
        self.assertIn("x: INTEGER\n(* a parameter of P *)", hover["contents"]["value"])
        hover = self.request("textDocument/hover", {"textDocument": doc, "position": at(2, "a*")})
        self.assertIn("a*: INTEGER\n(* a field of T *)", hover["contents"]["value"])
        far = {"uri": far_uri}
        self.open(far_uri, FAR)
        self.settle(far_uri)
        hover = self.request("textDocument/hover", {"textDocument": far, "position": at(4, "i", FAR)})
        self.assertIn("VAR i: SET\n(* in Q *)", hover["contents"]["value"])

        # the outline: a procedure's range ends with the name after its END
        symbols = self.request("textDocument/documentSymbol", {"textDocument": far})
        q = next(c for c in symbols[0]["children"] if c["name"] == "Q")
        self.assertEqual(q["range"]["end"], {"line": 5, "character": 5})
        # and the module's after the name after its END, and a record
        # type's after the record's END, from a poc that gives their
        # ranges (Peaseblossom's PLAN item 25, step 4)
        said = subprocess.run([POC, "-check", "-index", "Lib.Mod"], cwd=self.dir,
                              capture_output=True, text=True, timeout=60)
        if "range 1 1 " in said.stdout:
            symbols = self.request("textDocument/documentSymbol", {"textDocument": doc})
            self.assertEqual(symbols[0]["range"]["end"], {"line": 7, "character": 7})
            t = next(c for c in symbols[0]["children"] if c["name"] == "T*")
            self.assertEqual(t["range"]["end"], {"line": 2, "character": len("TYPE T* = RECORD a*: INTEGER END")})

    @unittest.skipIf(os.geteuid() == 0, "root reads any file")
    def test_workspace_symbols_kept(self):
        """A module that is not open is read again only when its file has
        changed: one made unreadable, its time and size the same, still
        has its symbols; one rewritten has its new ones."""
        half = os.path.join(self.dir, "Half.Mod")
        old = time.time_ns() - 10 ** 10

        def write(text):
            with open(half, "w") as f:
                f.write(text)
            os.utime(half, ns=(old, old))

        def names():
            return {s["name"] for s in self.request("workspace/symbol", {"query": ""})
                    if s["location"]["uri"].endswith("/Half.Mod")}

        write("MODULE Half;\nVAR halfway*: INTEGER;\nEND Half.\n")
        self.assertEqual(names(), {"Half", "halfway"})
        os.chmod(half, 0)
        try:
            self.assertEqual(names(), {"Half", "halfway"})
            os.chmod(half, 0o644)
            write("MODULE Half;\nVAR halves*: INTEGER;\nEND Half.\n")
            self.assertEqual(names(), {"Half", "halves"})
            # written just now: its time cannot tell, so it is read
            with open(half, "w") as f:
                f.write("MODULE Half;\nVAR halvez*: INTEGER;\nEND Half.\n")
            self.assertEqual(names(), {"Half", "halvez"})
            # its time can tell now: kept, though its text is the same
            os.utime(half, ns=(old, old))
            self.assertEqual(names(), {"Half", "halvez"})
            os.chmod(half, 0)
            self.assertEqual(names(), {"Half", "halvez"})
            os.chmod(half, 0o644)
            # open, its editor text; closed unsaved, the file's again
            uri = Path(half).as_uri()
            self.open(uri, "MODULE Half;\nVAR edited*: INTEGER;\nEND Half.\n")
            self.assertEqual(names(), {"Half", "edited"})
            self.notify("textDocument/didClose", {"textDocument": {"uri": uri}})
            self.assertEqual(names(), {"Half", "halvez"})
        finally:
            os.chmod(half, 0o644)

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_outline_fields(self):
        """With the index, each record's fields under the type, variable
        or field declared with it, with their types; a field's own record
        ends where the index says. After an edit, the scanner's, the same,
        procedures' and the module's ranges too."""
        text = ("MODULE Main;\n"
                "TYPE R* = RECORD f*, e-: INTEGER; sub: RECORD g: CHAR END END;\n"
                "  P = POINTER TO RECORD n: P END;\n"
                "VAR v: RECORD h: SET END; a: ARRAY 2 OF RECORD x: CHAR END;\n"
                "PROCEDURE Outer;\n"
                "  TYPE L = RECORD m: INTEGER END;\n"
                "END Outer;\n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.settle(self.main_uri)
        symbols = self.request("textDocument/documentSymbol", {"textDocument": {"uri": self.main_uri}})

        def tree(s):
            return (s["name"], s["kind"], s.get("detail"),
                    [tree(c) for c in s.get("children", [])])

        self.assertEqual([tree(s) for s in symbols], [
            ("Main", 2, "MODULE", [
                ("R*", 23, "RECORD", [("f*", 8, "INTEGER", []), ("e-", 8, "INTEGER", []),
                                      ("sub", 8, "RECORD", [("g", 8, "CHAR", [])])]),
                ("P", 5, "POINTER TO RECORD", [("n", 8, "P", [])]),
                ("v", 13, "RECORD", [("h", 8, "SET", [])]),
                ("a", 13, "ARRAY 2 OF RECORD", [("x", 8, "CHAR", [])]),
                ("Outer", 12, "PROCEDURE Outer", [("L", 23, "RECORD", [("m", 8, "INTEGER", [])])])])])
        r = symbols[0]["children"][0]
        sub = r["children"][2]
        line = text.splitlines()[1]
        self.assertEqual(sub["range"], {"start": {"line": 1, "character": line.index("sub")},
                                        "end": {"line": 1, "character": line.index("END END") + 3}})
        self.assertEqual(sub["selectionRange"]["end"], {"line": 1, "character": line.index("sub") + 3})
        self.assertEqual(r["range"]["end"], {"line": 1, "character": len(line) - 1})

        def placed(s, down=0):
            """The tree with its ranges, down lines on."""
            def at(p):
                return (p["line"] + down, p["character"])
            rng = (at(s["range"]["start"]), at(s["range"]["end"]))
            return (s["name"], s["kind"], s.get("detail"), rng,
                    [placed(c, down) for c in s.get("children", [])])

        by_index = placed(symbols[0], 1)
        # an index of an older text has no say: the scanner's fields until
        # the check, the same as the index's
        self.notify("textDocument/didChange", {"textDocument": {"uri": self.main_uri, "version": 2},
                                               "contentChanges": [{"text": "\n" + text}]})
        symbols = self.request("textDocument/documentSymbol", {"textDocument": {"uri": self.main_uri}})
        self.assertEqual(placed(symbols[0]), by_index)
        self.settle(self.main_uri)
        symbols = self.request("textDocument/documentSymbol", {"textDocument": {"uri": self.main_uri}})
        self.assertEqual(placed(symbols[0]), by_index)

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_hover_record(self):
        """With the index, a record in a hover written out to its END, as
        it stands in the text, dedented; a long one cut short."""
        long = "".join("    f%d: INTEGER;\n" % i for i in range(50))
        text = ("MODULE Main;\n"
                "TYPE B = RECORD END;\n"
                "  R* = RECORD (B)  (* the R *)\n"
                "    f*: INTEGER;\n"
                "    sub: RECORD g: CHAR END\n"
                "  END;\n"
                "  P = POINTER TO RECORD n: P END;\n"
                "  Long = RECORD\n" + long + "    last: INTEGER\n  END;\n"
                "VAR v: RECORD h: SET END;\n"
                "BEGIN INCL(v.h, 1)\n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.settle(self.main_uri)
        lines = text.splitlines()

        def hover(line, word):
            position = {"line": line, "character": lines[line].index(word)}
            found = self.request("textDocument/hover", {"textDocument": {"uri": self.main_uri},
                                                        "position": position})
            return found["contents"]["value"]

        self.assertEqual(hover(2, "R*"), "```oberon\nTYPE R* = RECORD (B)  (* the R *)\n"
                         "  f*: INTEGER;\n  sub: RECORD g: CHAR END\nEND\n```")
        self.assertIn("sub: RECORD g: CHAR END\n(* a field of R *)", hover(4, "sub"))
        self.assertIn("TYPE P = POINTER TO RECORD n: P END", hover(6, "P ="))
        self.assertIn("VAR v: RECORD h: SET END", hover(len(lines) - 2, "v."))
        shown = hover(7, "Long").split("\n")
        self.assertEqual(shown[1:3], ["TYPE Long = RECORD", "  f0: INTEGER;"])
        self.assertEqual(shown[-4:-1], ["  f37: INTEGER;", "  ...", "END"])

    def test_workspace_symbols(self):
        """The top-level declarations of the project's modules, by the
        scanner: an open module's text, and a module that does not parse."""
        for name, text in (("Shapes.Mod", SHAPES), ("Fill.Mod", FILL),
                           ("Half.Mod", "MODULE Half;\nVAR halfway*: INTEGER;\nPROCEDURE P")):
            with open(os.path.join(self.dir, name), "w") as f:
                f.write(text)
        shapes_uri = Path(self.dir, "Shapes.Mod").as_uri()
        fill_uri = Path(self.dir, "Fill.Mod").as_uri()

        def query(q):
            return sorted((s["name"], s.get("containerName"), s["location"]["uri"],
                           s["location"]["range"]["start"]["line"],
                           s["location"]["range"]["start"]["character"])
                          for s in self.request("workspace/symbol", {"query": q}))

        everything = query("")
        names = {(n, c) for n, c, _, _, _ in everything}
        self.assertTrue({("Lib", None), ("Main", None), ("Half", None), ("max", "Lib"),
                         ("T", "Lib"), ("P", "Lib"), ("n", "Main"), ("halfway", "Half"),
                         ("Box", "Fill"), ("b", "Fill")} <= names, names)
        self.assertEqual(query("draw"), [("Draw", "Fill.Box", fill_uri, 4, 19),
                                         ("Draw", "Shapes.Shape", shapes_uri, 2, 21)])
        # the query's letters in order, any case
        self.assertEqual([n for n, *_ in query("shdsc")], ["ShapeDesc"])
        self.assertEqual(query("zzz"), [])
        # an open module's text, not the file's
        self.open(fill_uri, FILL.replace("BEGIN NEW", "PROCEDURE Extra*; END Extra;\nBEGIN NEW"))
        self.assertEqual(query("extra"), [("Extra", "Fill", fill_uri, 5, 10)])
        # fields, and what procedures declare but their variables and
        # parameters: from the index of the text, and by the scanner
        # when there is none (a poc without -index; an edit not checked)
        inner = ("MODULE Inner;\n"
                 "TYPE R* = RECORD f*: INTEGER; sub: RECORD g: CHAR END END;\n"
                 "VAR v: RECORD h: INTEGER END;\n"
                 "PROCEDURE Outer*(p: INTEGER);\n"
                 "  CONST k = 1;\n"
                 "  TYPE L = RECORD m: INTEGER END; A = ARRAY 3 OF INTEGER;\n"
                 "  VAR i: INTEGER;\n"
                 "  PROCEDURE Nested; VAR j: INTEGER; BEGIN END Nested;\n"
                 "BEGIN END Outer;\n"
                 "END Inner.\n")
        inner_uri = Path(self.dir, "Inner.Mod").as_uri()
        self.open(inner_uri, inner)
        expected = sorted([
            ("Inner", None, 2, 0, 7), ("R", "Inner", 23, 1, 5), ("v", "Inner", 13, 2, 4),
            ("Outer", "Inner", 12, 3, 10), ("f", "Inner.R", 8, 1, 17), ("sub", "Inner.R", 8, 1, 30),
            ("g", "Inner.R.sub", 8, 1, 42), ("h", "Inner.v", 8, 2, 14), ("k", "Inner.Outer", 14, 4, 8),
            ("L", "Inner.Outer", 23, 5, 7), ("m", "Inner.Outer.L", 8, 5, 18), ("A", "Inner.Outer", 5, 5, 34),
            ("Nested", "Inner.Outer", 12, 7, 12)])

        def found():
            return sorted((s["name"], s.get("containerName"), s["kind"],
                           s["location"]["range"]["start"]["line"], s["location"]["range"]["start"]["character"])
                          for s in self.request("workspace/symbol", {"query": ""})
                          if s["location"]["uri"] == inner_uri)

        self.assertEqual(found(), expected)
        self.settle(inner_uri)
        self.assertEqual(found(), expected)
        # an edit, not checked yet: the scanner's; checked: the index's again
        self.notify("textDocument/didChange", {"textDocument": {"uri": inner_uri, "version": 2},
                                               "contentChanges": [{"text": inner + "\n"}]})
        self.assertEqual(found(), expected)
        self.settle(inner_uri)
        self.assertEqual(found(), expected)

    def test_completion(self):
        """After "L." the names Lib exports, from its interface; else the
        names in scope, the innermost first; nothing in a comment."""
        text = ("MODULE Main;\n"
                "IMPORT L := Lib, SYSTEM;\n"
                "CONST limit = 3;\n"
                "TYPE Rec = RECORD f: INTEGER; t: L.T END;\n"
                "VAR n: INTEGER; r: Rec;\n"
                "PROCEDURE (VAR r: Rec) Hidden; END Hidden;\n"
                "PROCEDURE Sum(VAR a, b: INTEGER; s: ARRAY OF CHAR): INTEGER;\n"
                "  VAR inner: INTEGER;\n"
                "BEGIN\n"
                "  RETURN L.\n"
                "END Sum;\n"
                "BEGIN\n"
                "  n := L.m (* L. *) + SYSTEM.\n"
                "  r.t.a := r.f\n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.diagnostics(self.main_uri)

        def complete(line, word, offset=0):
            column = text.splitlines()[line].index(word) + len(word) + offset
            return {i["label"]: i for i in self.request("textDocument/completion", {
                "textDocument": {"uri": self.main_uri},
                "position": {"line": line, "character": column}})["items"]}

        lib = complete(9, "L.")
        self.assertEqual(set(lib), {"max", "T", "count", "P"})
        self.assertEqual((lib["max"]["kind"], lib["max"]["detail"]), (21, "CONST max* = 10"))
        self.assertEqual((lib["T"]["kind"], lib["P"]["kind"], lib["count"]["kind"]), (22, 3, 6))
        self.assertEqual(lib["P"]["detail"], "PROCEDURE P*(x: INTEGER): INTEGER")
        self.assertEqual(set(complete(12, "L.m")), {"max"})     # the part written
        self.assertEqual(complete(12, "(* L."), {})
        system = complete(12, "SYSTEM.")
        self.assertTrue({"ADR", "INT32", "VAL"} <= set(system), system)
        # in Sum: its parameters and locals first, then the module's names
        inside = complete(9, "RETURN ")
        for name, kind, rank in (("a", 6, "0"), ("s", 6, "0"), ("inner", 6, "0"),
                                 ("limit", 21, "1"), ("n", 6, "1"), ("Sum", 3, "1"),
                                 ("L", 9, "2"), ("INTEGER", 7, "3"), ("WHILE", 14, "4")):
            self.assertEqual((inside[name]["kind"], inside[name]["sortText"][0]), (kind, rank), name)
        self.assertEqual(inside["b"]["detail"], "VAR b: INTEGER\n(* a parameter of Sum *)")
        self.assertNotIn("Hidden", inside)  # bound to a type
        # in the module's body, Sum's names are not in scope
        body = complete(12, "n := ", -1)
        self.assertNotIn("inner", body)
        self.assertNotIn("a", body)
        self.assertIn("limit", body)
        # a record's fields, and those of Lib's T, from Lib's interface
        self.assertEqual({k: v["kind"] for k, v in complete(13, "r.").items()},
                         {"f": 5, "t": 5, "Hidden": 2})
        self.assertEqual(complete(13, "r.t.")["a"]["detail"], "a*: INTEGER")
        self.assertEqual(set(complete(13, "r.t.")), {"a"})
        self.assertEqual(set(complete(13, "r.t.a")), {"a"})  # part of the name written

    def test_signature_help(self):
        """The heading of the procedure whose arguments the position is
        in, from the text, from Lib's interface, through a record, and of
        a procedure type."""
        text = ("MODULE Main;\n"
                "IMPORT L := Lib;\n"
                "TYPE Handler = PROCEDURE (x: INTEGER; VAR y: CHAR): BOOLEAN;\n"
                "  Rec = POINTER TO RECORD h: Handler END;\n"
                "VAR r: Rec; h: Handler; n: INTEGER; c: CHAR;\n"
                "PROCEDURE (r: Rec) Put(a, b: INTEGER; s: ARRAY OF CHAR); END Put;\n"
                "PROCEDURE Local(VAR k: INTEGER); END Local;\n"
                "BEGIN\n"
                "  Local(n);\n"
                "  n := L.P(n);\n"
                "  r.Put(1, 2, \"x\");\n"
                "  IF r.h(1, c) & h(n, c) THEN END;\n"
                "  n := (* Local( *) 1\n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.settle(self.main_uri)

        def help_at(line, word):
            column = text.splitlines()[line].index(word) + len(word)
            got = self.request("textDocument/signatureHelp", {
                "textDocument": {"uri": self.main_uri},
                "position": {"line": line, "character": column}})
            if got is None:
                return None
            sig = got["signatures"][0]
            return (sig["label"], got["activeParameter"],
                    [(sig["label"][a:b], p["documentation"])
                     for (a, b), p in ((p["label"], p) for p in sig["parameters"])])

        self.assertEqual(help_at(8, "Local("),
                         ("PROCEDURE Local(VAR k: INTEGER)", 0, [("k", "VAR k: INTEGER")]))
        self.assertEqual(help_at(9, "L.P("),
                         ("PROCEDURE P*(x: INTEGER): INTEGER", 0, [("x", "x: INTEGER")]))
        put = help_at(10, "r.Put(1, 2, ")
        self.assertEqual(put[:2], ("PROCEDURE (r: Rec) Put(a, b: INTEGER; s: ARRAY OF CHAR)", 2))
        self.assertEqual([n for n, _ in put[2]], ["a", "b", "s"])  # not the receiver
        handler = "PROCEDURE h(x: INTEGER; VAR y: CHAR): BOOLEAN"
        self.assertEqual(help_at(11, "r.h(1, ")[:2], (handler, 1))
        self.assertEqual(help_at(11, "& h(")[:2], (handler, 0))
        self.assertIsNone(help_at(12, "Local("))   # in a comment
        self.assertIsNone(help_at(12, "n := "))

    def test_signature_help_predeclared(self):
        """A predeclared procedure's forms, the one with the parameter
        being typed active; SYSTEM's; a type-bound procedure through a
        WITH guard; nothing for a name the module declares itself."""
        text = ("MODULE Main;\n"
                "IMPORT S := SYSTEM;\n"
                "TYPE R = RECORD END; P = POINTER TO R;\n"
                "  Q = POINTER TO RECORD (R) END;\n"
                "VAR n: INTEGER; p: P;\n"
                "PROCEDURE (q: Q) Put(k: INTEGER); END Put;\n"
                "PROCEDURE HALT; END HALT;\n"
                "BEGIN\n"
                "  INC(n); INC(n, 2); S.MOVE(0, 0, n);\n"
                "  WITH p: Q DO p.Put(n) END;\n"
                "  HALT()\n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.settle(self.main_uri)

        def help_at(line, word):
            column = text.splitlines()[line].index(word) + len(word)
            return self.request("textDocument/signatureHelp", {
                "textDocument": {"uri": self.main_uri},
                "position": {"line": line, "character": column}})

        one = help_at(8, "INC(")
        self.assertEqual([s["label"] for s in one["signatures"]],
                         ["PROCEDURE INC(VAR v: integer type)",
                          "PROCEDURE INC(VAR v: integer type; n: integer type)"])
        self.assertEqual((one["activeSignature"], one["activeParameter"]), (0, 0))
        two = help_at(8, "INC(n, ")
        self.assertEqual((two["activeSignature"], two["activeParameter"]), (1, 1))
        move = help_at(8, "S.MOVE(0, 0, ")
        self.assertEqual(move["signatures"][0]["label"],
                         "PROCEDURE MOVE(a0, a1: ADDRESS; n: integer type)")
        self.assertEqual(move["activeParameter"], 2)
        self.assertEqual(help_at(9, "p.Put(")["signatures"][0]["label"],
                         "PROCEDURE (q: Q) Put(k: INTEGER)")
        self.assertEqual(help_at(10, "HALT(")["signatures"][0]["label"], "PROCEDURE HALT")

    def test_across_lines(self):
        """Completion and signature help read a designator over lines,
        but a "." left at the end of the line above is not joined; after
        an index, the element's members."""
        text = ("MODULE Main;\n"
                "IMPORT S := SYSTEM;\n"
                "TYPE R = POINTER TO RECORD f: INTEGER; next, S: R END;\n"
                "VAR r: R; a: ARRAY 3 OF R; n: INTEGER;\n"
                "PROCEDURE (p: R) Put(k, m: INTEGER); END Put;\n"
                "BEGIN\n"
                "  r\n"
                "    .next.next\n"
                "    .Put(1,\n"
                "         n);\n"
                "  n := a[1].S.f;\n"
                "  r.\n"
                "  n := 1\n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.settle(self.main_uri)

        def at(method, line, word):
            column = text.splitlines()[line].index(word) + len(word)
            return self.request("textDocument/" + method, {
                "textDocument": {"uri": self.main_uri},
                "position": {"line": line, "character": column}})

        def labels(line, word):
            return {i["label"] for i in at("completion", line, word)["items"]}

        fields = {"f", "next", "S", "Put"}
        self.assertEqual(labels(7, "."), fields)
        self.assertEqual(labels(7, ".next.n"), {"next"})
        self.assertEqual(labels(8, "."), fields)
        self.assertEqual(labels(10, "a[1]."), fields)
        self.assertEqual(labels(10, "a[1].S."), fields)   # a field, not SYSTEM
        help = at("signatureHelp", 9, "n")
        self.assertEqual((help["signatures"][0]["label"], help["activeParameter"]),
                         ("PROCEDURE (p: R) Put(k, m: INTEGER)", 1))
        # the "n" does not join the "r." above it: names in scope
        self.assertIn("n", labels(12, "  n"))
        self.assertNotIn("r", labels(12, "  n"))

    def test_completion_import(self):
        """In the IMPORT list, the modules that can be imported, but the
        module itself and those it imports already."""
        text = "MODULE Main;\nIMPORT A := Li, Lib, \nEND Main.\n"
        self.open(self.main_uri, text)
        self.settle(self.main_uri)

        def complete(word):
            column = text.splitlines()[1].index(word) + len(word)
            return {i["label"]: i for i in self.request("textDocument/completion", {
                "textDocument": {"uri": self.main_uri},
                "position": {"line": 1, "character": column}})["items"]}

        after = complete("Lib, ")
        self.assertIn("SYSTEM", after)
        self.assertNotIn("Main", after)
        self.assertNotIn("Lib", after)                # imported already
        self.assertNotIn("INTEGER", complete("A := "))
        # Lib, the name being typed, is not taken for an import
        text = "MODULE Main;\nIMPORT A := Lib\nEND Main.\n"
        self.notify("textDocument/didChange", {"textDocument": {"uri": self.main_uri, "version": 2},
                                               "contentChanges": [{"text": text}]})
        self.assertEqual(complete("A := Lib")["Lib"]["kind"], 9)

    def test_completion_filtered(self):
        """Only the names with the letters written, in order, in any case;
        the list incomplete when some were left out."""
        text = ("MODULE Main;\n"
                "VAR countAll, total, Counter: INTEGER;\n"
                "BEGIN\n"
                "  cal := \n"
                "END Main.\n")
        self.open(self.main_uri, text)
        self.settle(self.main_uri)

        def complete(column):
            return self.request("textDocument/completion", {
                "textDocument": {"uri": self.main_uri},
                "position": {"line": 3, "character": column}})

        written = complete(5)                     # "cal"
        self.assertTrue(written["isIncomplete"])
        self.assertEqual({i["label"] for i in written["items"]}, {"countAll", "CARDINAL"})
        self.assertEqual({i["label"] for i in complete(3)["items"]} & {"countAll", "total", "Counter"},
                         {"countAll", "Counter"})  # "c"
        every = complete(9)                       # after ":= "
        self.assertFalse(every["isIncomplete"])
        self.assertTrue({"countAll", "total", "Counter", "WHILE"} <= {i["label"] for i in every["items"]})

    @unittest.skipUnless(HAS_INDEX, "poc writes no name index")
    def test_rename_across_project(self):
        """An exported name, renamed in every module of the project that
        names it, by a command of its own."""
        for name, text in (("Shapes.Mod", SHAPES), ("Fill.Mod", FILL)):
            with open(os.path.join(self.dir, name), "w") as f:
                f.write(text)
        shapes_uri = Path(self.dir, "Shapes.Mod").as_uri()
        fill_uri = Path(self.dir, "Fill.Mod").as_uri()
        self.open(self.lib_uri, LIB)
        self.settle(self.lib_uri)

        def at(text, line, word, nth=0):
            column = -1
            for _ in range(nth + 1):
                column = text.splitlines()[line].index(word, column + 1)
            return {"line": line, "character": column}

        def across(uri, position, new, **more):
            return dict({"command": "pocls.renameAcrossProject",
                         "arguments": [dict({"textDocument": {"uri": uri}, "position": position,
                                             "newName": new}, **more)]})

        def places(answer):
            return sorted((c["textDocument"]["uri"], e["range"]["start"]["line"],
                           e["range"]["start"]["character"], e["newText"])
                          for c in answer["edit"]["documentChanges"] for e in c["edits"])

        error = self.request_error("workspace/executeCommand", {"command": "nonesuch"})
        self.assertIn("no command", error["message"])
        # ordinary rename refuses an exported name, naming the other action
        error = self.request_error("textDocument/rename", {"textDocument": {"uri": self.lib_uri},
                                                           "position": at(LIB, 1, "max"), "newName": "top"})
        self.assertIn("across the project", error["message"])
        # Main, which names max, has an error
        error = self.request_error("workspace/executeCommand",
                                   across(self.lib_uri, at(LIB, 1, "max"), "top", preview=True))
        self.assertIn("errors in Main.Mod", error["message"])
        # names Main does not have: its error does not matter
        for line, word, new in ((3, "count", "total"), (3, "count", "n"), (2, "a", "b")):
            answer = self.request("workspace/executeCommand",
                                  across(self.lib_uri, at(LIB, line, word), new, preview=True))
            self.assertEqual([m["uri"] for m in answer["modules"]], [self.lib_uri])
        # a field's new name that Main has (n): Main may declare it in an extension
        error = self.request_error("workspace/executeCommand",
                                   across(self.lib_uri, at(LIB, 2, "a"), "n", preview=True))
        self.assertIn("errors in Main.Mod", error["message"])
        fixed = MAIN.replace("n := undeclared", "n := 0")
        self.open(self.main_uri, fixed)
        self.settle(self.main_uri)
        # from a use in Main: Lib's declaration and Main's use
        answer = self.request("workspace/executeCommand",
                              across(self.main_uri, at(fixed, 4, "max"), "top", preview=True))
        self.assertEqual((answer["name"], answer["newName"], answer["places"]), ("max", "top", 2))
        self.assertEqual([(m["uri"], m["count"]) for m in answer["modules"]],
                         sorted([(self.lib_uri, 1), (self.main_uri, 1)]))
        preview = answer["edit"]
        self.assertEqual(places(answer), sorted([(self.lib_uri, 1, 6, "top"), (self.main_uri, 4, at(fixed, 4, "max")["character"], "top")]))
        note = answer["edit"]["changeAnnotations"]["pocls.renameAcrossProject"]
        self.assertTrue(note["needsConfirmation"])
        self.assertIn("outside the project", note["description"])
        self.assertTrue(all(e["annotationId"] == "pocls.renameAcrossProject"
                            for c in answer["edit"]["documentChanges"] for e in c["edits"]))
        # applied: sent to the editor as workspace/applyEdit
        self.notifications.clear()
        answer = self.request("workspace/executeCommand",
                              across(self.main_uri, at(fixed, 4, "max"), "top", expect=2))
        self.assertNotIn("edit", answer)
        sent = [m for m in self.notifications if m.get("method") == "workspace/applyEdit"]
        self.assertEqual(len(sent), 1)
        self.assertEqual(sent[0]["params"]["edit"], preview)
        self.conn.write_message({"jsonrpc": "2.0", "id": sent[0]["id"], "result": {"applied": True}})
        error = self.request_error("workspace/executeCommand",
                                   across(self.main_uri, at(fixed, 4, "max"), "top", expect=3))
        self.assertIn("changed", error["message"])
        for new, why in (("P", "already a name in Lib.Mod"), ("INTEGER", "predeclared"),
                         ("2x", "not an identifier")):
            error = self.request_error("workspace/executeCommand",
                                       across(self.lib_uri, at(LIB, 1, "max"), new, preview=True))
            self.assertIn(why, error["message"])

        # a type-bound procedure and the one another module's overrides it with
        said = subprocess.run([POC, "-check", "-index", "Lib.Mod"], cwd=self.dir,
                              capture_output=True, text=True, timeout=60)
        if "poc-index 1\n" in said.stdout:
            return
        self.open(fill_uri, FILL)
        self.settle(fill_uri)
        answer = self.request("workspace/executeCommand",
                              across(fill_uri, at(FILL, 5, "Draw"), "Paint", preview=True))
        draw = [(fill_uri, 4, at(FILL, 4, "Draw", k)["character"], "Paint") for k in range(3)]
        draw += [(fill_uri, 5, at(FILL, 5, "Draw")["character"], "Paint")]
        draw += [(shapes_uri, 2, at(SHAPES, 2, "Draw", k)["character"], "Paint") for k in range(2)]
        self.assertEqual(places(answer), sorted(draw))
        self.assertEqual([(m["uri"], m["count"]) for m in answer["modules"]],
                         sorted([(fill_uri, 4), (shapes_uri, 2)]))
        # from b.Draw^, which names Shapes's, Shapes not being open
        answer = self.request("workspace/executeCommand",
                              across(fill_uri, at(FILL, 4, "Draw", 1), "Paint", preview=True))
        self.assertEqual(places(answer), sorted(draw))
        # a field: x, not to a name a record that extends it has
        error = self.request_error("workspace/executeCommand",
                                   across(fill_uri, at(FILL, 5, "x"), "Draw", preview=True))
        self.assertIn("already a", error["message"])

    def checked(self, what="checked"):
        """The paths of the log's checks, one for each check."""
        with open(os.path.join(self.tmp.name, "log")) as f:
            return [line.split()[2] for line in f if line.split()[1:2] == [what]]

    def unchanged(self):
        """The paths of the checks skipped since nothing they read changed."""
        return self.checked("unchanged")

    def settle(self, uri):
        """Waits until the server is past its pause and has answered."""
        time.sleep(0.5)  # the pause is 50 ms
        self.request("textDocument/documentSymbol", {"textDocument": {"uri": uri}})

    def test_many_opens(self):
        # opening files as they are on disk, in a burst, checks each once,
        # not every open file again at each open (30 gave 465 checks)
        n = 30
        docs = []
        for i in range(n):
            name = "M%d" % i
            text = "MODULE %s;\nIMPORT Lib;\nVAR n: INTEGER;\nBEGIN n := Lib.max\nEND %s.\n" % (name, name)
            path = os.path.join(self.dir, name + ".Mod")
            with open(path, "w") as f:
                f.write(text)
            docs.append((Path(path).as_uri(), text))
        for uri, text in docs:
            self.open(uri, text)
        deadline = time.monotonic() + 60
        while len(set(self.checked())) < n and time.monotonic() < deadline:
            self.settle(docs[0][0])
        self.settle(docs[0][0])
        self.assertEqual(len(self.checked()), n)

        # closing one as it is on disk checks nothing
        self.notify("textDocument/didClose", {"textDocument": {"uri": docs[0][0]}})
        self.settle(docs[1][0])
        self.assertEqual(len(self.checked()), n)

        # opening one with unsaved changes looks at the others again, as it
        # may change what they see; none imports it, so none is checked
        changed = docs[0][1].replace("VAR n", "VAR m, n")
        self.open(docs[0][0], changed)
        while len(self.unchanged()) < n - 1 and time.monotonic() < deadline:
            self.settle(docs[1][0])
        self.settle(docs[1][0])
        self.assertEqual(len(self.checked()), n + 1)
        self.assertEqual(len(self.unchanged()), n - 1)

    def test_only_what_changed(self):
        # after an edit, an open module that imports the edited one is
        # checked again only if the edited one's interface has changed
        lib_path = os.path.join(self.dir, "Lib.Mod")
        main_path = os.path.join(self.dir, "Main.Mod")
        self.open(self.lib_uri, LIB)
        self.open(self.main_uri, MAIN)
        self.assertEqual(len(self.diagnostics(self.main_uri)), 1)
        self.settle(self.main_uri)
        base = len(self.checked())

        def edit(text, version):
            self.notify("textDocument/didChange", {"textDocument": {"uri": self.lib_uri, "version": version},
                                                   "contentChanges": [{"text": text}]})
            self.settle(self.main_uri)
            self.settle(self.main_uri)

        edit(LIB.replace("x + 1", "x + 2"), 2)  # a procedure's body
        self.assertEqual(self.checked()[base:], [lib_path])
        self.assertEqual(self.unchanged()[-1:], [main_path])
        edit(LIB.replace("max* = 10", "max* = 11"), 3)  # an exported constant
        self.assertEqual(self.checked()[base:], [lib_path, lib_path, main_path])
        self.assertEqual(self.diagnostics(self.main_uri)[0]["range"]["start"]["line"], 5)

        # closed and opened again, it is checked and its messages published
        self.notify("textDocument/didClose", {"textDocument": {"uri": self.main_uri}})
        self.assertEqual(self.diagnostics(self.main_uri), [])
        self.open(self.main_uri, MAIN)
        self.assertEqual(len(self.diagnostics(self.main_uri)), 1)

    def interfaces(self):
        """The interfaces written at each check in the log."""
        with open(os.path.join(self.tmp.name, "log")) as f:
            return [line.split("(interfaces: ")[1].rstrip(")\n") for line in f
                    if line.split()[1:2] == ["checked"]]

    def test_restart(self):
        # a pocls started again does not write again the interfaces an
        # earlier one wrote, unless what they were written from changed
        self.open(self.main_uri, MAIN)
        self.diagnostics(self.main_uri)
        self.assertEqual(self.interfaces(), ["Lib.Mod"])
        self.stop()
        self.start()
        self.open(self.main_uri, MAIN)
        self.assertEqual(len(self.diagnostics(self.main_uri)), 1)
        self.assertEqual(self.interfaces(), ["Lib.Mod", "none"])

        # an interface replaced since (by another pocls) is written again
        sym = next(Path(self.tmp.name, "cache").glob("*/sym/Lib.sym"))
        sym.write_bytes(sym.read_bytes() + b"\n")
        self.stop()
        self.start()
        self.open(self.main_uri, MAIN)
        self.diagnostics(self.main_uri)
        self.assertEqual(self.interfaces()[-1], "Lib.Mod")

        # as is one whose source changed while no pocls was running
        self.stop()
        with open(os.path.join(self.dir, "Lib.Mod"), "w") as f:
            f.write(LIB.replace("max* = 10", "max* = 11"))
        self.start()
        self.open(self.main_uri, MAIN)
        self.diagnostics(self.main_uri)
        self.assertEqual(self.interfaces()[-1], "Lib.Mod")

    def test_workspace_folders(self):
        # each workspace folder is a root of the import path, and folders
        # come and go (E4)
        self.stop()
        other = os.path.join(self.tmp.name, "other")
        os.mkdir(other)
        os.rename(os.path.join(self.dir, "Lib.Mod"), os.path.join(other, "Lib.Mod"))
        other_lib = Path(other, "Lib.Mod").as_uri()
        self.start(folders=[self.dir, other])
        self.assertEqual(self.capabilities["workspace"]["workspaceFolders"],
                         {"supported": True, "changeNotifications": True})
        self.open(self.main_uri, MAIN)
        ds = self.diagnostics(self.main_uri)
        self.assertEqual(len(ds), 1, ds)
        self.assertIn("undeclared", ds[0]["message"])
        pos = {"line": 4, "character": MAIN.splitlines()[4].index("P(")}
        where = self.request("textDocument/definition",
                             {"textDocument": {"uri": self.main_uri}, "position": pos})
        self.assertEqual(where["uri"], other_lib)
        names = self.request("workspace/symbol", {"query": "max"})
        self.assertIn(other_lib, [s["location"]["uri"] for s in names])

        folder = {"uri": Path(other).as_uri(), "name": "other"}
        self.notify("workspace/didChangeWorkspaceFolders",
                    {"event": {"added": [], "removed": [folder]}})
        ds = self.diagnostics(self.main_uri)   # checked again, without Lib (B9)
        self.assertTrue(any("unknown imported module: Lib" in d["message"] for d in ds), ds)
        names = self.request("workspace/symbol", {"query": "max"})
        self.assertNotIn(other_lib, [s["location"]["uri"] for s in names])
        self.notify("workspace/didChangeWorkspaceFolders",
                    {"event": {"added": [folder], "removed": []}})
        ds = self.diagnostics(self.main_uri)
        self.assertEqual(len(ds), 1, ds)
        names = self.request("workspace/symbol", {"query": "max"})
        self.assertIn(other_lib, [s["location"]["uri"] for s in names])

        # the first folder left is the root
        self.notify("workspace/didChangeWorkspaceFolders", {"event": {
            "added": [], "removed": [{"uri": Path(self.dir).as_uri(), "name": "project"}]}})
        ds = self.diagnostics(self.main_uri)
        self.assertEqual(len(ds), 1, ds)
        self.assertEqual(len(list(Path(self.tmp.name, "cache").glob("*/sym"))), 2)

    def test_library_module(self):
        # a module a library on the library path has is taken from the
        # library, as poc takes it, even with a source of it on the import
        # path: no interface is written from that source, and definition
        # goes to that source only when it is the library's (a source of
        # it in the workspace is another matter: test_library_project)
        greet = "MODULE Greet;\nPROCEDURE Hello*;\nEND Hello;\nEND Greet.\n"
        other = greet.replace("END Greet.", "PROCEDURE Bye*;\nEND Bye;\nEND Greet.")
        libdir = os.path.join(self.tmp.name, "greet")
        os.mkdir(libdir)
        vendor = os.path.join(self.tmp.name, "vendor")
        os.mkdir(vendor)

        def build(text):
            with open(os.path.join(libdir, "Greet.Mod"), "w") as f:
                f.write(text)
            subprocess.run([POC, "-library", "greet", "Greet.Mod"], cwd=libdir, check=True,
                           env=dict(os.environ, POC_IMPORT_PATH=""))

        build(greet)
        with open(os.path.join(vendor, "Greet.Mod"), "w") as f:
            f.write(other)
        mid = "MODULE Mid;\nIMPORT Greet;\nPROCEDURE Hi*;\nBEGIN Greet.Hello\nEND Hi;\nEND Mid.\n"
        with open(os.path.join(self.dir, "Mid.Mod"), "w") as f:
            f.write(mid)
        app = "MODULE App;\nIMPORT Greet, Mid;\nBEGIN Mid.Hi; Greet.Bye\nEND App.\n"
        uri = Path(self.dir, "App.Mod").as_uri()
        self.notify("workspace/didChangeConfiguration",
                    {"settings": {"pocls": {"arguments": ["-library-path", libdir],
                                              "importPath": [vendor]}}})
        self.open(uri, app)
        ds = self.diagnostics(uri)
        self.assertEqual(len(ds), 1, ds)
        self.assertIn("Bye", ds[0]["message"])
        self.assertEqual(self.interfaces(), ["Mid.Mod"])

        # Greet's source on the import path is not the library's: go to its interface
        doc = {"uri": uri}
        at_greet = {"line": 1, "character": 8}
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at_greet})
        self.assertTrue(where["uri"].endswith("/Greet.Def"), where)
        with open(os.path.join(vendor, "Greet.Mod"), "w") as f:
            f.write(greet.replace("PROCEDURE", "(* the same *)\nPROCEDURE"))
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at_greet})
        self.assertEqual(where["uri"], Path(vendor, "Greet.Mod").as_uri())

        # the library rebuilt: Mid, which imports it, is written again
        build(other)
        self.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2},
                                               "contentChanges": [{"text": app}]})
        self.assertEqual(self.diagnostics(uri), [])
        self.assertEqual(self.interfaces(), ["Mid.Mod", "Mid.Mod"])

    def test_library_project(self):
        # the workspace holds the sources of every module of a library on
        # the library path, its own checkout: they are taken from there,
        # not from the library, so that an edit to one reaches the modules
        # that import it (E5); a library of which it holds only some is
        # still taken from the library
        greet = "MODULE Greet;\nPROCEDURE Hello*;\nEND Hello;\nEND Greet.\n"
        mid = "MODULE Mid;\nIMPORT Greet;\nPROCEDURE Hi*;\nBEGIN Greet.Hello\nEND Hi;\nEND Mid.\n"
        far = "MODULE Far;\nPROCEDURE Away*;\nEND Away;\nEND Far.\n"
        far2 = "MODULE Far2;\nEND Far2.\n"
        libdir = os.path.join(self.tmp.name, "libs")
        os.mkdir(libdir)
        for name, text in (("Greet", greet), ("Mid", mid), ("Far", far), ("Far2", far2)):
            with open(os.path.join(libdir, name + ".Mod"), "w") as f:
                f.write(text)
        for library, modules in (("greet", ["Greet.Mod", "Mid.Mod"]), ("far", ["Far.Mod", "Far2.Mod"])):
            subprocess.run([POC, "-library", library] + modules, cwd=libdir, check=True,
                           env=dict(os.environ, POC_IMPORT_PATH=""), stdout=subprocess.DEVNULL)
        newer = greet.replace("END Greet.", "PROCEDURE Bye*;\nEND Bye;\nEND Greet.")
        with open(os.path.join(self.dir, "Greet.Mod"), "w") as f:
            f.write(newer)
        with open(os.path.join(self.dir, "Mid.Mod"), "w") as f:
            f.write(mid)
        with open(os.path.join(self.dir, "Far.Mod"), "w") as f:
            f.write(far.replace("PROCEDURE Away", "PROCEDURE Gone"))
        # (with an error of its own, so that its messages are published)
        test = "MODULE Test;\nIMPORT Greet, Mid, Far;\nBEGIN Mid.Hi; Greet.Bye; Far.Away; z := 1\nEND Test.\n"
        uri = Path(self.dir, "Test.Mod").as_uri()
        self.notify("workspace/didChangeConfiguration",
                    {"settings": {"pocls": {"arguments": ["-library-path", libdir]}}})
        self.open(uri, test)
        ds = self.diagnostics(uri)
        self.assertEqual([d["message"] for d in ds], ["undeclared identifier: z"])
        self.assertEqual(self.interfaces(), ["Greet.Mod, Mid.Mod"])
        self.assertTrue(self.log_lines("libraries from source: greet\n"))

        # an edit to Greet reaches Test (checked again, as it imports it)
        greet_uri = Path(self.dir, "Greet.Mod").as_uri()
        self.open(greet_uri, newer)
        self.notify("textDocument/didChange", {"textDocument": {"uri": greet_uri, "version": 2},
                                               "contentChanges": [{"text": greet}]})
        ds = self.diagnostics(uri)
        self.assertEqual(len(ds), 2, ds)
        self.assertIn("Bye", ds[0]["message"])

        # definition goes to the workspace's source of Greet, and to Far's
        # interface (its source here is not the library's)
        doc = {"uri": uri}
        where = self.request("textDocument/definition",
                             {"textDocument": doc, "position": {"line": 1, "character": 8}})
        self.assertEqual(where["uri"], greet_uri)
        where = self.request("textDocument/definition",
                             {"textDocument": doc, "position": {"line": 1, "character": 20}})
        self.assertTrue(where["uri"].endswith("/Far.Def"), where)

    def test_deleted_source(self):
        # the interface written from a source since deleted is not read
        # again: the module is unknown (B9)
        self.open(self.main_uri, MAIN)
        ds = self.diagnostics(self.main_uri)
        self.assertEqual(len(ds), 1, ds)
        self.assertIn("undeclared", ds[0]["message"])
        os.remove(os.path.join(self.dir, "Lib.Mod"))
        self.notify("textDocument/didChange", {"textDocument": {"uri": self.main_uri, "version": 2},
                                               "contentChanges": [{"text": "\n" + MAIN}]})
        ds = self.diagnostics(self.main_uri)
        self.assertTrue(any("unknown imported module: Lib" in d["message"] for d in ds), ds)
        [sym_dir] = Path(self.tmp.name, "cache").glob("*/sym")
        self.assertFalse(Path(sym_dir, "Lib.sym").exists())

    def test_hover_tries_again(self):
        # a module poc could not show is asked for again at the next hover,
        # not remembered as having nothing: here its interface appears
        # without this pocls writing it, as another pocls sharing the cache
        # writes it
        text = "MODULE Use;\nIMPORT Later;\nEND Use.\n"
        uri = Path(self.dir, "Use.Mod").as_uri()
        self.open(uri, text)
        pos = {"textDocument": {"uri": uri}, "position": {"line": 1, "character": 8}}
        hover = self.request("textDocument/hover", pos)
        self.assertEqual(hover["contents"]["value"], "```oberon\nMODULE Later\n```")
        elsewhere = os.path.join(self.tmp.name, "elsewhere")
        os.mkdir(elsewhere)
        with open(os.path.join(elsewhere, "Later.Mod"), "w") as f:
            f.write("MODULE Later;\nVAR k*: INTEGER;\nEND Later.\n")
        [sym_dir] = Path(self.tmp.name, "cache").glob("*/sym")
        subprocess.run([POC, "-output-dir", str(sym_dir), "-emit-interface", "Later.Mod"],
                       cwd=elsewhere, check=True, stdout=subprocess.DEVNULL)
        hover = self.request("textDocument/hover", pos)
        self.assertIn("k*: INTEGER", hover["contents"]["value"])
        # the first line, all eglot shows in the echo area, says what it exports
        self.assertEqual(hover["contents"]["value"].splitlines()[1],
                         "MODULE Later;  (* 1 variable *)")

    def test_stray_interface(self):
        # Given has no source, and its interface is in the cache. A Given.sym
        # next to the module that imports it is never read by poc, so pocls
        # must not key what it remembers on it.
        def emit(text, out):
            src = os.path.join(self.tmp.name, "given")
            os.makedirs(src, exist_ok=True)
            with open(os.path.join(src, "Given.Mod"), "w") as f:
                f.write(text)
            subprocess.run([POC, "-output-dir", out, "-emit-interface", "Given.Mod"],
                           cwd=src, check=True, stdout=subprocess.DEVNULL)
            os.remove(os.path.join(src, "Given.Mod"))

        text = "MODULE Use;\nIMPORT Given;\nEND Use.\n"
        uri = Path(self.dir, "Use.Mod").as_uri()
        self.open(uri, text)
        pos = {"textDocument": {"uri": uri}, "position": {"line": 1, "character": 8}}
        [sym_dir] = Path(self.tmp.name, "cache").glob("*/sym")
        emit("MODULE Given;\nVAR stray*: INTEGER;\nEND Given.\n", self.dir)
        emit("MODULE Given;\nVAR a*: INTEGER;\nEND Given.\n", str(sym_dir))
        self.assertIn("a*: INTEGER", self.request("textDocument/hover", pos)["contents"]["value"])
        emit("MODULE Given;\nVAR b*: INTEGER;\nEND Given.\n", str(sym_dir))
        self.assertIn("b*: INTEGER", self.request("textDocument/hover", pos)["contents"]["value"])

    def test_cancel(self):
        # a check that an edit has made useless is stopped, and the edited
        # text checked (E6): poc is a wrapper whose -check, while the file
        # slow is there, takes it away and sleeps 10 s first
        self.stop()
        slow, started = os.path.join(self.tmp.name, "slow"), os.path.join(self.tmp.name, "started")
        wrapper = os.path.join(self.tmp.name, "poc")
        with open(wrapper, "w") as f:
            f.write('#!/bin/sh\n'
                    'for a in "$@"; do\n'
                    '  if [ "$a" = -check ] && [ -e %s ]; then\n'
                    '    rm -f %s; touch %s; sleep 10 </dev/null >/dev/null 2>&1\n'
                    '  fi\n'
                    'done\n'
                    'exec %s "$@"\n' % (shlex.quote(slow), shlex.quote(slow), shlex.quote(started),
                                        shlex.quote(shutil.which(POC))))
        os.chmod(wrapper, 0o755)
        self.start(poc=wrapper, indexInBackground=False)   # its checks are not stopped

        def slow_check(uri, text):
            """Opens uri and waits until its check is sleeping."""
            open(slow, "w").close()
            self.open(uri, text)
            deadline = time.monotonic() + 30
            while not os.path.exists(started) and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertTrue(os.path.exists(started))
            os.remove(started)

        def cancelled():
            with open(os.path.join(self.tmp.name, "log")) as f:
                return [line.split()[2] for line in f if line.split()[1:2] == ["cancelled"]]

        # an edit of the module checked
        main_path = os.path.join(self.dir, "Main.Mod")
        slow_check(self.main_uri, MAIN)
        begun = time.monotonic()
        self.notify("textDocument/didChange", {"textDocument": {"uri": self.main_uri, "version": 2},
                                               "contentChanges": [{"text": MAIN.replace("n := L", "n := x")}]})
        self.assertEqual(len(self.diagnostics(self.main_uri)), 2)
        self.assertLess(time.monotonic() - begun, 8)
        self.assertEqual(cancelled(), [main_path])

        # an edit of a module it imports
        self.notify("textDocument/didClose", {"textDocument": {"uri": self.main_uri}})
        self.assertEqual(self.diagnostics(self.main_uri), [])
        slow_check(self.main_uri, MAIN)
        begun = time.monotonic()
        self.open(self.lib_uri, LIB.replace("max* = 10", "maximum* = 10"))
        self.assertEqual(len(self.diagnostics(self.main_uri)), 2)
        self.assertLess(time.monotonic() - begun, 8)
        self.assertEqual(cancelled(), [main_path, main_path])

    def test_answer_while_checking(self):
        # poclso's alone (D4.9): while a check runs, a request that needs
        # no poc is answered at once, and one that does waits for the
        # check. poc is a wrapper whose -check, while the file slow is
        # there, takes it away and sleeps 10 s first, as in test_cancel
        if self.server_name != "poclso":
            self.skipTest("only poclso answers while poc runs")
        self.stop()
        slow, started = os.path.join(self.tmp.name, "slow"), os.path.join(self.tmp.name, "started")
        wrapper = os.path.join(self.tmp.name, "poc")
        with open(wrapper, "w") as f:
            f.write('#!/bin/sh\n'
                    'for a in "$@"; do\n'
                    '  if [ "$a" = -check ] && [ -e %s ]; then\n'
                    '    rm -f %s; touch %s; sleep 10 </dev/null >/dev/null 2>&1\n'
                    '  fi\n'
                    'done\n'
                    'exec %s "$@"\n' % (shlex.quote(slow), shlex.quote(slow), shlex.quote(started),
                                        shlex.quote(shutil.which(POC))))
        os.chmod(wrapper, 0o755)
        self.start(poc=wrapper, indexInBackground=False)
        self.open(self.main_uri, MAIN)
        self.diagnostics(self.main_uri)
        # Lib's check sleeps
        open(slow, "w").close()
        self.open(self.lib_uri, LIB)
        deadline = time.monotonic() + 30
        while not os.path.exists(started) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(os.path.exists(started))
        begun = time.monotonic()

        def checked_lib():
            with open(os.path.join(self.tmp.name, "log")) as f:
                return any(line.split()[1:2] == ["checked"] and line.split()[2].endswith("Lib.Mod")
                           for line in f)

        # n in Main, by Main's index, and Main's outline: answered at once
        hover = self.request("textDocument/hover", {"textDocument": {"uri": self.main_uri},
                                                    "position": {"line": 4, "character": 2}})
        self.assertIn("INTEGER", hover["contents"]["value"])
        symbols = self.request("textDocument/documentSymbol", {"textDocument": {"uri": self.main_uri}})
        self.assertIn("n", [s["name"] for s in symbols[0].get("children", symbols)])
        self.assertLess(time.monotonic() - begun, 8)
        self.assertFalse(checked_lib())
        # L.P needs Lib's index, which its check is making: answered after it
        hover = self.request("textDocument/hover", {"textDocument": {"uri": self.main_uri},
                                                    "position": {"line": 4, "character": 9}})
        self.assertTrue(checked_lib())
        self.assertIn("PROCEDURE P", hover["contents"]["value"])

    def test_strict(self):
        # Ext uses an extension (a variable initializer) and imports Lib2,
        # which uses one too
        lib2 = "MODULE Lib2;\nVAR k*: INTEGER := 1;\nEND Lib2.\n"
        ext = "MODULE Ext;\nIMPORT Lib2;\nVAR n: INTEGER := 0;\nBEGIN n := Lib2.k\nEND Ext.\n"
        with open(os.path.join(self.dir, "Lib2.Mod"), "w") as f:
            f.write(lib2)
        uri = Path(self.dir, "Ext.Mod").as_uri()
        self.open(uri, ext)
        self.request("textDocument/documentSymbol", {"textDocument": {"uri": uri}})
        self.notify("workspace/didChangeConfiguration", {"settings": {"pocls": {"strict": True}}})
        ds = self.diagnostics(uri)
        self.assertEqual(len(ds), 1, ds)
        self.assertIn("-strict", ds[0]["message"])
        self.assertEqual(ds[0]["range"]["start"]["line"], 2)
        # Lib2 is not open: its interface is still written, and no message
        # about it is published
        self.assertFalse(any(m.get("method") == "textDocument/publishDiagnostics"
                             and m["params"]["uri"].endswith("Lib2.Mod") for m in self.notifications))
        self.notify("workspace/didChangeConfiguration", {"settings": {"pocls": {"strict": False}}})
        self.assertEqual(self.diagnostics(uri), [])

    def test_library_interface(self):
        # Out comes from poc's library, which has no source: definition goes
        # to a file holding its interface, which is never checked
        hello = 'MODULE Hello;\nIMPORT Out;\nBEGIN Out.String("hi"); Out.Ln\nEND Hello.\n'
        uri = Path(self.dir, "Hello.Mod").as_uri()
        self.open(uri, hello)
        doc = {"uri": uri}
        where = self.request("textDocument/definition", {"textDocument": doc,
                                                         "position": {"line": 1, "character": 8}})
        path = Path(where["uri"][len("file://"):])
        self.assertEqual(path.name, "Out.Def")
        self.assertTrue(str(path).startswith(os.path.join(self.tmp.name, "cache")), path)
        text = path.read_text()
        lines = text.splitlines()
        self.assertFalse(os.access(path, os.W_OK))
        start = where["range"]["start"]
        self.assertEqual(lines[start["line"]][start["character"]:].split(";")[0], "Out")
        self.assertTrue(lines[start["line"]].startswith("MODULE"))

        where = self.request("textDocument/definition", {"textDocument": doc,
                                                         "position": {"line": 2, "character": 11}})
        self.assertEqual(Path(where["uri"][len("file://"):]), path)
        start, end = where["range"]["start"], where["range"]["end"]
        self.assertEqual(lines[start["line"]][start["character"]:end["character"]], "String")
        self.assertIn("PROCEDURE String*", lines[start["line"]])

        # opening it checks nothing and publishes nothing
        self.open(where["uri"], text)
        self.request("textDocument/documentSymbol", {"textDocument": {"uri": where["uri"]}})
        self.assertFalse(any(m.get("method") == "textDocument/publishDiagnostics"
                             and m["params"]["uri"] == where["uri"] for m in self.notifications))


@unittest.skipUnless(shutil.which(POC), "no poc")
class Scratch(unittest.TestCase):
    def start(self, cache):
        proc = subprocess.Popen(SERVER,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                env=dict(os.environ, POC_IMPORT_PATH=""))
        conn = Connection(proc.stdout.fileno(), proc.stdin.fileno())
        conn.write_message({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "processId": os.getpid(), "rootUri": Path(self.tmp.name).as_uri(), "capabilities": {},
            "initializationOptions": {"cacheDir": cache, "poc": shutil.which(POC)}}})
        self.assertEqual(conn.read_message(30)["id"], 1)
        return proc

    def scratch_dirs(self, cache):
        return sorted(p.name for p in Path(cache).glob("*/scratch-*"))

    def test_killed_and_stale(self):
        self.tmp = temporary_directory()
        try:
            cache = os.path.join(self.tmp.name, "cache")
            # SIGTERM or SIGHUP, as an editor that exits may send (D4.4h)
            for sig in (signal.SIGTERM, signal.SIGHUP):
                proc = self.start(cache)
                self.assertEqual(self.scratch_dirs(cache), ["scratch-%d" % proc.pid])
                proc.send_signal(sig)
                proc.wait(10)
                proc.stdin.close()
                proc.stdout.close()
                self.assertEqual(self.scratch_dirs(cache), [], sig)

            # a scratch directory left by a pocls that is gone is removed
            dead = subprocess.Popen(["true"])
            dead.wait()
            base = next(Path(cache).iterdir())
            (base / ("scratch-%d" % dead.pid)).mkdir()
            # as is one under another of the cache's keys (another project)
            (Path(cache) / "0123456789abcdef" / ("scratch-%d" % dead.pid)).mkdir(parents=True)
            proc = self.start(cache)
            self.assertEqual(self.scratch_dirs(cache), ["scratch-%d" % proc.pid])
            proc.kill()
            proc.wait(10)
            proc.stdin.close()
            proc.stdout.close()
        finally:
            self.tmp.cleanup()


if __name__ == "__main__":
    unittest.main()
