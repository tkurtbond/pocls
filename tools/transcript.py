"""Write a transcript of a scripted session with a language server.

    python3 tools/transcript.py [--server CMD] [--poc POC] [--every N]
                                [--encoding E] [--out FILE] [ROOT MODULE...]

Every message both ways is written as one JSON line, normalized so that
two runs can be diffed: keys sorted, the ids of the server's requests
renumbered, the project's root and the cache written as $ROOT and
$CACHE, the cache's hashed directory names and the process id replaced.
The log lines `test_server.py` reads (AGENTS.md, "What the tests read
besides LSP") are written too, without their times. Diffing pocls's
transcript and another server's (poclso, D4.1e) shows the differences
the tests do not assert: order, number formatting, what a hover says.

The server is CMD (split as a shell splits it; default: this pocls),
started as the tests start it: CMD --log FILE. Without ROOT, the session
is on the modules of `tests/test_server.py`, written to a new directory.
With ROOT, on each MODULE (a path under ROOT; the files are never
changed), e.g. Peaseblossom's source.

For each module the script opens it, asks for its outline, then at each
identifier (or each Nth, --every) for hover, definition, references,
highlights and prepareRename, for signature help after each "(" that
follows a name and completion after each "." that does; renames the
first name it may; breaks the module's last END and mends it again
(each followed by an outline); closes it; and asks for workspace symbols
named as the module is. Background indexing is off, so the session does
not depend on how fast the server is.

The cache and log are in a new directory under ./build, removed at the
end (--keep keeps it), never in /tmp.
"""

from __future__ import annotations

import argparse
import bisect
import json
import os
import queue
import re
import shlex
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent

RESERVED = set("""ARRAY BEGIN BY CASE CONST DIV DO ELSE ELSIF END EXIT FOR IF IMPORT
IN IS LOOP MOD MODULE NIL OF OR POINTER PROCEDURE RECORD REPEAT RETURN THEN
TO TYPE UNTIL VAR WHILE WITH""".split())

# the log lines the tests read (AGENTS.md); their times are dropped
LOG_LINE = re.compile(r"^\S+ ((?:checked|unchanged|indexing|indexed|libraries from source:) .*)$")
SECONDS = re.compile(r" in [0-9.]+ s\b")


def tokens(text: str):
    """(kind, start, end) of the identifiers ("name") and of the "(" and
    "." (as themselves) in text, outside comments and strings."""
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("(*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if text.startswith("(*", i):
                    depth, i = depth + 1, i + 2
                elif text.startswith("*)", i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
        elif c in "\"'":
            end = text.find(c, i + 1)
            i = n if end < 0 else end + 1
        elif c.isalpha():
            j = i + 1
            while j < n and (text[j].isalnum() or text[j] == "_"):
                j += 1
            yield "name", i, j
            i = j
        elif c.isdigit():
            j = i + 1
            while j < n and (text[j].isalnum() or (text[j] == "." and not text.startswith("..", j))):
                j += 1
            i = j
        elif c == "." and text.startswith("..", i):
            i += 2
        elif c in "(.":
            yield c, i, i + 1
            i += 1
        else:
            i += 1


class Positions:
    """LSP positions of offsets in a text, in the encoding agreed."""

    def __init__(self, text: str, encoding: str):
        self.text, self.encoding = text, encoding
        self.starts = [0] + [m.end() for m in re.finditer("\n", text)]

    def at(self, offset: int) -> dict:
        line = bisect.bisect_right(self.starts, offset) - 1
        before = self.text[self.starts[line]:offset]
        if self.encoding == "utf-8":
            column = len(before.encode("utf-8"))
        elif self.encoding == "utf-16":
            column = len(before.encode("utf-16-le")) // 2
        else:
            column = len(before)
        return {"line": line, "character": column}


class Session:
    def __init__(self, args, root: str, work: str):
        self.root, self.cache = root, os.path.join(work, "cache")
        self.log = os.path.join(work, "log")
        self.poc = args.poc
        self.out = open(args.out, "w", encoding="utf-8") if args.out else sys.stdout
        self.timeout = args.timeout
        server = shlex.split(args.server or "") or [sys.executable, str(HERE / "bin" / "pocls")]
        open(self.log, "w").close()
        self.log_seen = 0
        try:
            self.proc = subprocess.Popen(server + ["--log", self.log], stdin=subprocess.PIPE,
                                         stdout=subprocess.PIPE,
                                         env=dict(os.environ, POC_IMPORT_PATH=""))
        except OSError as e:
            sys.exit("transcript: cannot start %s: %s" % (server[0], e.strerror))
        self.lock = threading.Lock()
        self.received: list = []      # server messages (and replies) since the last send
        self.answers: queue.Queue = queue.Queue()
        self.server_ids: dict = {}
        self.next_id = 0
        threading.Thread(target=self._read, daemon=True).start()

    # -- normalizing

    def _string(self, s: str) -> str:
        for path, name in ((self.cache, "$CACHE"), (self.root, "$ROOT")):
            s = s.replace(Path(path).as_uri(), "file://" + name).replace(path, name)
        s = re.sub(r"\$CACHE/[0-9a-f]{16}\b", "$CACHE/KEY", s)
        s = re.sub(r"/interfaces/[0-9a-f]{16}\b", "/interfaces/DIR", s)
        if self.poc and s == self.poc:
            s = "$POC"
        return s

    def _normal(self, value):
        if isinstance(value, str):
            return self._string(value)
        if isinstance(value, list):
            return [self._normal(v) for v in value]
        if isinstance(value, dict):   # keys too: a WorkspaceEdit's changes are keyed by URI
            return {self._string(k): (0 if k == "processId" else self._normal(v))
                    for k, v in value.items()}
        return value

    def _write(self, direction: str, message: dict) -> None:
        message = dict(self._normal(message))
        if direction == "<" and "method" in message and "id" in message:
            message["id"] = self.server_ids.setdefault(message["id"], len(self.server_ids) + 1)
        elif direction == ">" and "method" not in message and "id" in message:
            message["id"] = self.server_ids.get(message["id"], message["id"])
        message.pop("jsonrpc", None)
        self.out.write(direction + " " + json.dumps(message, sort_keys=True, ensure_ascii=False) + "\n")

    def _flush(self) -> None:
        """Writes what the server sent since the last message to it, then
        the log lines written since."""
        with self.lock:
            received, self.received = self.received, []
        for direction, message in received:
            self._write(direction, message)
        with open(self.log, "rb") as f:
            f.seek(self.log_seen)
            data = f.read()
        complete = data[:data.rfind(b"\n") + 1]
        self.log_seen += len(complete)
        for line in complete.decode("utf-8", "replace").splitlines():
            m = LOG_LINE.match(line)
            if m:
                self.out.write("# " + self._string(SECONDS.sub("", m.group(1))) + "\n")

    # -- the connection

    def _read(self) -> None:
        out = self.proc.stdout
        while True:
            length = None
            while True:
                line = out.readline()
                if not line:
                    self.answers.put(None)
                    return
                line = line.strip()
                if not line:
                    break
                if line.lower().startswith(b"content-length:"):
                    length = int(line.split(b":")[1])
            message = json.loads(out.read(length))
            with self.lock:
                self.received.append(("<", message))
            if "method" in message and "id" in message:   # a request from the server
                result = {"applied": False} if message["method"] == "workspace/applyEdit" else None
                reply = {"jsonrpc": "2.0", "id": message["id"], "result": result}
                with self.lock:
                    self.received.append((">", reply))
                self._send(reply)
            elif "id" in message:
                self.answers.put(message)

    def _send(self, message: dict) -> None:
        body = json.dumps(message).encode("utf-8")
        self.proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.proc.stdin.flush()

    def notify(self, method: str, params) -> None:
        self._flush()
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        self._write(">", message)
        self._send(message)

    def request(self, method: str, params, barrier: bool = False):
        """The answer to a request. A barrier follows a notification whose
        effects (the diagnostics of a check, the server's own requests)
        may come before or after it is sent: it is written in the same
        group as the notification, and what the server sends in answer
        to both after them, so that how fast the server is does not
        change the transcript."""
        if not barrier:
            self._flush()
        self.next_id += 1
        message = {"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params}
        self._write(">", message)
        self._send(message)
        while True:
            try:
                answer = self.answers.get(timeout=self.timeout)
            except queue.Empty:
                sys.exit("transcript: no answer to %s after %d s" % (method, self.timeout))
            if answer is None:
                sys.exit("transcript: the server stopped")
            if answer.get("id") == self.next_id:
                return answer.get("result")

    def checks(self, path: str) -> int:
        """How many checks of path the log tells of."""
        rx = re.compile(r"^\S+ (checked|unchanged) %s in " % re.escape(path))
        with open(self.log, encoding="utf-8", errors="replace") as f:
            return sum(1 for line in f if rx.match(line))

    def wait_check(self, path: str, before: int) -> None:
        deadline = time.monotonic() + self.timeout
        while self.checks(path) <= before:
            if time.monotonic() > deadline or self.proc.poll() is not None:
                sys.exit("transcript: no \"checked %s\" in the log after %d s" % (path, self.timeout))
            time.sleep(0.02)

    def close(self) -> None:
        self.request("shutdown", None)
        self.notify("exit", None)
        try:
            self.proc.wait(timeout=60)
        finally:
            self._flush()
            if self.out is not sys.stdout:
                self.out.close()


def session(s: Session, modules: list[str], every: int, encoding: str | None) -> None:
    options = {"cacheDir": s.cache, "debounceMs": 50, "indexInBackground": False}
    if s.poc:
        options["poc"] = s.poc
    encodings = [encoding] if encoding else ["utf-8", "utf-16"]
    agreed = s.request("initialize", {
        "processId": os.getpid(), "rootUri": Path(s.root).as_uri(),
        "capabilities": {"general": {"positionEncodings": encodings},
                         "workspace": {"applyEdit": True, "symbol": {},
                                       "workspaceEdit": {"documentChanges": True,
                                                         "changeAnnotationSupport": {}},
                                       "didChangeWatchedFiles": {"dynamicRegistration": True,
                                                                 "relativePatternSupport": True}}},
        "initializationOptions": options})
    encoding = (agreed or {}).get("capabilities", {}).get("positionEncoding", "utf-16")
    s.notify("initialized", {})
    s.request("workspace/symbol", {"query": ""}, barrier=True)

    for path in modules:
        text = Path(path).read_text(encoding="utf-8")
        uri = Path(path).as_uri()
        doc = {"uri": uri}
        at = Positions(text, encoding).at
        before = s.checks(path)
        s.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "oberon",
                                                           "version": 1, "text": text}})
        s.wait_check(path, before)
        s.request("textDocument/documentSymbol", {"textDocument": doc}, barrier=True)

        found = list(tokens(text))
        renamable = None
        names = [t for t in found if t[0] == "name" and text[t[1]:t[2]] not in RESERVED]
        for start, end in [(a, b) for _, a, b in names][::every]:
            pos = {"textDocument": doc, "position": at(start)}
            s.request("textDocument/hover", pos)
            s.request("textDocument/definition", pos)
            s.request("textDocument/references", dict(pos, context={"includeDeclaration": True}))
            s.request("textDocument/documentHighlight", pos)
            if s.request("textDocument/prepareRename", pos) and renamable is None and names \
                    and start != names[0][1]:
                renamable = (start, text[start:end])
        for (k1, _, e1), (k2, s2, e2) in zip(found, found[1:]):
            if k1 == "name" and e1 == s2 and k2 == "(":
                s.request("textDocument/signatureHelp", {"textDocument": doc, "position": at(e2)})
            if k1 == "name" and e1 == s2 and k2 == "." and e2 < len(text.rstrip()):
                s.request("textDocument/completion", {"textDocument": doc, "position": at(e2),
                                                      "context": {"triggerKind": 2,
                                                                  "triggerCharacter": "."}})
        if renamable:
            s.request("textDocument/rename", {"textDocument": doc, "position": at(renamable[0]),
                                              "newName": renamable[1] + "X"})

        m = re.search(r"\bMODULE\s+([A-Za-z]\w*)", text)
        name = m.group(1) if m else Path(path).stem
        end = text.rfind("END %s." % name)
        if end >= 0:
            version = 1
            broken = text[:end] + text[end:].replace("END %s." % name, "END %s" % name, 1)
            for changed in (broken, text):
                version += 1
                before = s.checks(path)
                s.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": version},
                                                    "contentChanges": [{"text": changed}]})
                s.wait_check(path, before)
                s.request("textDocument/documentSymbol", {"textDocument": doc}, barrier=True)
        s.notify("textDocument/didClose", {"textDocument": doc})
        s.request("workspace/symbol", {"query": name}, barrier=True)
    s.close()


def builtin_project(directory: str) -> list[str]:
    """Writes the modules of test_server.py to directory: their paths, in
    the order the session opens them."""
    sys.path.insert(0, str(HERE))
    from tests import test_server as t
    os.makedirs(directory)
    paths = []
    for name, text in (("Lib", t.LIB), ("Main", t.MAIN), ("Uses", t.USES),
                       ("Members", t.MEMBERS), ("Wrap", t.WRAP), ("Far", t.FAR),
                       ("Shapes", t.SHAPES), ("Fill", t.FILL)):
        path = os.path.join(directory, name + ".Mod")
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        paths.append(path)
    return paths[1:] + paths[:1]   # Lib last, after Main has written its interface


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("root", nargs="?", help="the project's root (default: test_server.py's modules)")
    parser.add_argument("modules", nargs="*", help="modules under ROOT to open, in order")
    parser.add_argument("--server", help="the server's command (default: this pocls)")
    parser.add_argument("--poc", help="the poc to run (default: the project's setting, else poc)")
    parser.add_argument("--every", type=int, default=1, help="ask at every Nth identifier only")
    parser.add_argument("--encoding", choices=["utf-8", "utf-16", "utf-32"],
                        help="the one position encoding to offer (default: utf-8 and utf-16)")
    parser.add_argument("--out", help="the transcript (default: standard output)")
    parser.add_argument("--timeout", type=int, default=300, help="seconds to wait for an answer")
    parser.add_argument("--keep", action="store_true", help="keep the work directory (under build)")
    args = parser.parse_args()
    if args.root and not args.modules:
        parser.error("ROOT needs at least one MODULE")
    if args.every < 1:
        parser.error("--every must be 1 or more")
    work = os.path.join(HERE, "build", "transcript-%d" % os.getpid())
    os.makedirs(work)
    try:
        if args.root:
            root = os.path.abspath(os.path.expanduser(args.root))
            modules = [os.path.join(root, m) for m in args.modules]
        else:
            root = os.path.join(work, "project")
            modules = builtin_project(root)
        session(Session(args, root, work), modules, args.every, args.encoding)
    finally:
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)
        else:
            print("transcript: work directory kept: %s" % work, file=sys.stderr)


if __name__ == "__main__":
    main()
