"""pocls end to end: the server run as the editor runs it, with the real
poc. Skipped when there is no poc."""

import os
import shutil
import subprocess
import sys
import unittest
from pathlib import Path

from pocls.rpc import Connection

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


@unittest.skipUnless(shutil.which("poc"), "no poc")
class EndToEnd(unittest.TestCase):
    def setUp(self):
        self.tmp = temporary_directory()
        self.dir = os.path.join(self.tmp.name, "project")
        os.mkdir(self.dir)
        for name, text in (("Lib.Mod", LIB), ("Main.Mod", MAIN)):
            with open(os.path.join(self.dir, name), "w") as f:
                f.write(text)
        self.main_uri = Path(self.dir, "Main.Mod").as_uri()
        self.lib_uri = Path(self.dir, "Lib.Mod").as_uri()
        env = dict(os.environ, POC_IMPORT_PATH="")
        self.proc = subprocess.Popen([sys.executable, os.path.join(ROOT, "bin", "pocls"),
                                      "--log", os.path.join(self.tmp.name, "log")],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
        self.conn = Connection(self.proc.stdout.fileno(), self.proc.stdin.fileno())
        self.next_id = 0
        self.notifications = []
        result = self.request("initialize", {
            "processId": os.getpid(), "rootUri": Path(self.dir).as_uri(),
            "capabilities": {"general": {"positionEncodings": ["utf-8", "utf-16"]}},
            "initializationOptions": {"cacheDir": os.path.join(self.tmp.name, "cache"),
                                      "debounceMs": 50}})
        self.assertEqual(result["capabilities"]["positionEncoding"], "utf-8")
        self.notify("initialized", {})

    def tearDown(self):
        try:
            self.request("shutdown", None)
            self.notify("exit", None)
            self.assertEqual(self.proc.wait(10), 0)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
            self.proc.stdin.close()
            self.proc.stdout.close()
            self.tmp.cleanup()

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
        self.assertIn("PROCEDURE P*(x: INTEGER): INTEGER;", hover["contents"]["value"])
        where = self.request("textDocument/definition", {"textDocument": doc, "position": pos})
        self.assertEqual(where["uri"], self.lib_uri)
        self.assertEqual(where["range"]["start"], {"line": 4, "character": 10})
        where = self.request("textDocument/definition", {"textDocument": doc, "position": {"line": 1, "character": 7}})
        self.assertEqual((where["uri"], where["range"]["start"]), (self.lib_uri, {"line": 0, "character": 7}))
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
        self.diagnostics(self.main_uri)  # Lib's last good interface is kept

        self.notify("textDocument/didClose", {"textDocument": {"uri": self.lib_uri}})
        self.assertEqual(self.diagnostics(self.lib_uri), [])
        ds = self.diagnostics(self.main_uri)
        self.assertEqual(len(ds), 1, ds)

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


if __name__ == "__main__":
    unittest.main()
