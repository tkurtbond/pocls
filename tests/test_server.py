"""pocls end to end: the server run as the editor runs it, with the real
poc. Skipped when there is no poc."""

import os
import shutil
import subprocess
import sys
import time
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
        self.start()

    def start(self):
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

    def test_library_module(self):
        # a module a library on the library path has is taken from the
        # library, as poc takes it, even with a source of it beside the
        # importer: no interface is written from that source, and
        # definition goes to that source only when it is the library's
        greet = "MODULE Greet;\nPROCEDURE Hello*;\nEND Hello;\nEND Greet.\n"
        other = greet.replace("END Greet.", "PROCEDURE Bye*;\nEND Bye;\nEND Greet.")
        libdir = os.path.join(self.tmp.name, "greet")
        os.mkdir(libdir)

        def build(text):
            with open(os.path.join(libdir, "Greet.Mod"), "w") as f:
                f.write(text)
            subprocess.run(["poc", "-library", "greet", "Greet.Mod"], cwd=libdir, check=True,
                           env=dict(os.environ, POC_IMPORT_PATH=""))

        build(greet)
        with open(os.path.join(self.dir, "Greet.Mod"), "w") as f:
            f.write(other)
        mid = "MODULE Mid;\nIMPORT Greet;\nPROCEDURE Hi*;\nBEGIN Greet.Hello\nEND Hi;\nEND Mid.\n"
        with open(os.path.join(self.dir, "Mid.Mod"), "w") as f:
            f.write(mid)
        app = "MODULE App;\nIMPORT Greet, Mid;\nBEGIN Mid.Hi; Greet.Bye\nEND App.\n"
        uri = Path(self.dir, "App.Mod").as_uri()
        self.notify("workspace/didChangeConfiguration",
                    {"settings": {"pocls": {"arguments": ["-library-path", libdir]}}})
        self.open(uri, app)
        ds = self.diagnostics(uri)
        self.assertEqual(len(ds), 1, ds)
        self.assertIn("Bye", ds[0]["message"])
        self.assertEqual(self.interfaces(), ["Mid.Mod"])

        # Greet's source beside App is not the library's: go to its interface
        doc = {"uri": uri}
        at_greet = {"line": 1, "character": 8}
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at_greet})
        self.assertTrue(where["uri"].endswith("/Greet.Def"), where)
        with open(os.path.join(self.dir, "Greet.Mod"), "w") as f:
            f.write(greet.replace("PROCEDURE", "(* the same *)\nPROCEDURE"))
        where = self.request("textDocument/definition", {"textDocument": doc, "position": at_greet})
        self.assertEqual(where["uri"], Path(self.dir, "Greet.Mod").as_uri())

        # the library rebuilt: Mid, which imports it, is written again
        build(other)
        self.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2},
                                               "contentChanges": [{"text": app}]})
        self.assertEqual(self.diagnostics(uri), [])
        self.assertEqual(self.interfaces(), ["Mid.Mod", "Mid.Mod"])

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
        subprocess.run(["poc", "-output-dir", str(sym_dir), "-emit-interface", "Later.Mod"],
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
            subprocess.run(["poc", "-output-dir", out, "-emit-interface", "Given.Mod"],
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


@unittest.skipUnless(shutil.which("poc"), "no poc")
class Scratch(unittest.TestCase):
    def start(self, cache):
        proc = subprocess.Popen([sys.executable, os.path.join(ROOT, "bin", "pocls")],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                env=dict(os.environ, POC_IMPORT_PATH=""))
        conn = Connection(proc.stdout.fileno(), proc.stdin.fileno())
        conn.write_message({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "processId": os.getpid(), "rootUri": Path(self.tmp.name).as_uri(), "capabilities": {},
            "initializationOptions": {"cacheDir": cache}}})
        self.assertEqual(conn.read_message(30)["id"], 1)
        return proc

    def scratch_dirs(self, cache):
        return sorted(p.name for p in Path(cache).glob("*/scratch-*"))

    def test_killed_and_stale(self):
        self.tmp = temporary_directory()
        try:
            cache = os.path.join(self.tmp.name, "cache")
            proc = self.start(cache)
            self.assertEqual(self.scratch_dirs(cache), ["scratch-%d" % proc.pid])
            proc.terminate()  # SIGTERM, as an editor that exits may send
            proc.wait(10)
            proc.stdin.close()
            proc.stdout.close()
            self.assertEqual(self.scratch_dirs(cache), [])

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
