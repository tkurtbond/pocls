"""Time a language server on a real project, driving it as an editor would.

    python3 tools/measure.py [--server CMD] [--poc POC] [--cache DIR] [--log FILE]
                             [--debounce MS] [--soak N] ROOT MODULE IMPORTED

The server is CMD, split as a shell splits it and started as the tests
start it, CMD --log FILE (poclso, D4.1f); without --server, this
pocls (python3 -m pocls --stdio, run from this checkout). ROOT is the
project's root; the server reads its .pocls.json as for an editor.
MODULE (a path under ROOT) is opened and edited in a procedure body;
IMPORTED, a module MODULE imports, is opened, an exported constant is
added to it in the editor and taken away again, and the references to
its first exported procedure are asked for across the project. Each time
runs from the request, or the edit, to the server's answer or to the
line in its log that says the work is done (a module without errors gets
no diagnostics, so the log is the only sign; its lines are those
AGENTS.md lists). The "poc" figures are the server's own, from its log.
The peak memory is the server process's (VmHWM), not its poc runs': CMD
must be the server, or exec it, not a wrapper that stays.

With --soak N (D4.8d), N more edits follow the requests, each waited
for until its check is logged: nine in ten add or take away the blank
line in MODULE's body, and every tenth adds or takes away IMPORTED's
constant, waiting for MODULE's check too; every hundredth is followed
by a references request. The server's memory (VmRSS and VmHWM) is
reported ten times along the way, so that a leak shows as growth.
--debounce MS gives the server's pause before a check (debounceMs),
which would otherwise be most of each edit's time.

Run it twice with the same --cache to see a cold cache, then the server
started again on a warm one. Its files go in the cache directory given
(default: a new one under ./build, kept for the second run), never in
/tmp. The text on disk is never changed.
"""

from __future__ import annotations

import argparse
import json
import os
import queue
import re
import shlex
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
from pocls import oberon  # noqa: E402

TIMEOUT = 600


class Client:
    def __init__(self, server: list[str] | None, root: str, poc: str | None, cache: str, log: str,
                 debounce: int | None = None):
        self.log = log
        open(log, "w").close()
        options = {"cacheDir": cache}
        if poc:
            options["poc"] = poc
        if debounce is not None:
            options["debounceMs"] = debounce
        command = server or [sys.executable, "-m", "pocls", "--stdio"]
        try:
            self.proc = subprocess.Popen(command + ["--log", log], cwd=None if server else HERE,
                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        except OSError as e:
            sys.exit("measure: cannot start %s: %s" % (command[0], e.strerror))
        self.messages: queue.Queue = queue.Queue()
        self.next_id = 0
        threading.Thread(target=self._read, daemon=True).start()
        self.request("initialize", {"processId": os.getpid(), "rootUri": Path(root).as_uri(),
                                    "capabilities": {}, "initializationOptions": options})
        self.notify("initialized", {})

    def _read(self) -> None:
        out = self.proc.stdout
        while True:
            length = None
            while True:
                line = out.readline()
                if not line:
                    self.messages.put(None)
                    return
                line = line.strip()
                if not line:
                    break
                if line.lower().startswith(b"content-length:"):
                    length = int(line.split(b":")[1])
            msg = json.loads(out.read(length))
            if "method" in msg and "id" in msg:   # a request from the server
                self.send({"id": msg["id"], "result": None})
            elif "id" in msg:
                self.messages.put(msg)

    def send(self, msg: dict) -> None:
        body = json.dumps(msg).encode()
        self.proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.proc.stdin.flush()

    def notify(self, method: str, params) -> None:
        self.send({"method": method, "params": params})

    def request(self, method: str, params):
        self.next_id += 1
        self.send({"id": self.next_id, "method": method, "params": params})
        while True:
            msg = self.messages.get(timeout=TIMEOUT)
            if msg is None:
                sys.exit("the server stopped")
            if msg.get("id") == self.next_id:
                return msg.get("result")

    def log_size(self) -> int:
        return os.path.getsize(self.log)

    def wait_log(self, since: int, pattern: str, count: int = 1) -> list[re.Match]:
        """The first count lines of the log written after offset since
        that match pattern, once there are that many."""
        rx = re.compile(pattern)
        deadline = time.monotonic() + TIMEOUT
        while True:
            with open(self.log, encoding="utf-8", errors="replace") as f:
                f.seek(since)
                found = [m for m in map(rx.search, f.read().splitlines()) if m]
            if len(found) >= count:
                return found[:count]
            if time.monotonic() > deadline:
                sys.exit("no %r in the log after %d s" % (pattern, TIMEOUT))
            time.sleep(0.005)

    def wait_indexed(self, since: int):
        """Once the server has indexed while idle all it last listed after
        offset since (each list replaces the one before): how many, and
        the matches of their "indexed" lines."""
        listing = re.compile(r"indexing (\d+) module\(s\) while idle")
        indexed = re.compile(r"indexed (.*) while idle in ([0-9.]+) s")
        deadline = time.monotonic() + TIMEOUT
        while True:
            count, done = None, []
            with open(self.log, encoding="utf-8", errors="replace") as f:
                f.seek(since)
                for line in f.read().splitlines():
                    m = listing.search(line)
                    if m:
                        count, done = int(m.group(1)), []
                    elif count is not None:
                        m = indexed.search(line)
                        if m:
                            done.append(m)
            if count is not None and len(done) >= count:
                return count, done
            if time.monotonic() > deadline:
                sys.exit("indexing not finished after %d s" % TIMEOUT)
            time.sleep(0.05)

    def memory(self, field: str = "VmHWM") -> str:
        """The server process's field of /proc/PID/status: VmHWM, its
        peak memory, or VmRSS, what it holds now."""
        try:
            with open("/proc/%d/status" % self.proc.pid) as f:
                for line in f:
                    if line.startswith(field + ":"):
                        return line.split(":", 1)[1].strip()
        except OSError:
            pass
        return "?"

    def peak_memory(self) -> str:
        return self.memory("VmHWM")

    def close(self) -> None:
        self.request("shutdown", None)
        self.notify("exit", None)
        self.proc.wait(timeout=60)


def report(label: str, seconds: float, note: str = "") -> None:
    print("%-60s %7.2f s%s" % (label, seconds, "  " + note if note else ""), flush=True)


def soak(c: Client, n: int, version: dict, main_uri: str, main_path: str, main_text: str,
         edited: str, lib_uri: str, lib_path: str, lib_text: str, probe: str, params: dict) -> None:
    """n more edits, each waited for until its check is logged (and its
    importer's, for an interface edit), with memory reported ten times."""
    texts = {main_uri: (main_text, edited), lib_uri: (lib_text, probe)}
    changed = {main_uri: False, lib_uri: False}
    start = time.monotonic()
    every = max(1, n // 10)
    print("soak: %d edits; at the start VmRSS %s, VmHWM %s" % (n, c.memory("VmRSS"), c.memory("VmHWM")),
          flush=True)
    for i in range(1, n + 1):
        uri = lib_uri if i % 10 == 0 else main_uri
        changed[uri] = not changed[uri]
        version[uri] += 1
        since = c.log_size()
        c.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": version[uri]},
                                            "contentChanges": [{"text": texts[uri][changed[uri]]}]})
        path = lib_path if uri == lib_uri else main_path
        check = r"(checked|unchanged) %s in "
        c.wait_log(since, check % re.escape(path))
        if uri == lib_uri:
            c.wait_log(since, check % re.escape(main_path))
        if i % 100 == 0:
            c.request("textDocument/references", params)
        if i % every == 0 or i == n:
            print("soak: %6d edits in %7.1f s; VmRSS %s, VmHWM %s" % (
                i, time.monotonic() - start, c.memory("VmRSS"), c.memory("VmHWM")), flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("root")
    parser.add_argument("module")
    parser.add_argument("imported")
    parser.add_argument("--server", help="the server's command (default: this pocls)")
    parser.add_argument("--poc", help="the poc to run (default: the project's setting, else poc)")
    parser.add_argument("--cache", help="the server's cache directory (default: build/measure-cache)")
    parser.add_argument("--log", help="the server's log (default: build/measure.log)")
    parser.add_argument("--debounce", type=int, metavar="MS",
                        help="the server's pause before a check (default: the server's)")
    parser.add_argument("--soak", type=int, metavar="N", default=0,
                        help="then N more edits, each checked, reporting memory (D4.8d)")
    args = parser.parse_args()
    root = os.path.abspath(os.path.expanduser(args.root))
    cache = os.path.abspath(args.cache or HERE / "build" / "measure-cache")
    log = os.path.abspath(args.log or HERE / "build" / "measure.log")
    os.makedirs(os.path.dirname(log), exist_ok=True)
    main_path = os.path.join(root, args.module)
    lib_path = os.path.join(root, args.imported)
    main_text = Path(main_path).read_text(encoding="utf-8")
    lib_text = Path(lib_path).read_text(encoding="utf-8")
    main_uri, lib_uri = Path(main_path).as_uri(), Path(lib_path).as_uri()
    whole = time.monotonic()
    c = Client(shlex.split(args.server or "") or None, root, args.poc, cache, log, args.debounce)
    version = {main_uri: 1, lib_uri: 1}

    def checked(path: str, since: int):
        m = c.wait_log(since, r"(checked|unchanged) %s in ([0-9.]+) s \(interfaces: (.*)\)" % re.escape(path))[0]
        interfaces = m.group(3).split(", ") if m.group(3) != "none" else []
        return "[poc %s s, %d interface(s) written]" % (m.group(2), len(interfaces))

    def open_(uri: str, text: str, path: str, label: str) -> None:
        since = c.log_size()
        t = time.monotonic()
        c.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "oberon",
                                                           "version": 1, "text": text}})
        note = checked(path, since)
        report(label, time.monotonic() - t, note)

    def change(uri: str, text: str, path: str, label: str, importer: str | None = None) -> None:
        version[uri] += 1
        since = c.log_size()
        t = time.monotonic()
        c.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": version[uri]},
                                            "contentChanges": [{"text": text}]})
        note = checked(path, since)
        report(label, time.monotonic() - t, note)
        if importer is not None:
            note = checked(importer, since)
            report("  ... and %s, which imports it" % os.path.basename(importer), time.monotonic() - t, note)

    def timed(label: str, method: str, params, describe=None):
        t = time.monotonic()
        result = c.request(method, params)
        report(label, time.monotonic() - t, describe(result) if describe else "")
        return result

    # open MODULE: its check, then the indexing of the rest while idle
    since = c.log_size()
    open_(main_uri, main_text, main_path, "open %s, checked" % args.module)
    t = time.monotonic()
    count, done = c.wait_indexed(since)
    report("indexing the other %d modules while idle (from now)" % count, time.monotonic() - t)
    times = sorted(((float(m.group(2)), m.group(1)) for m in done), reverse=True)
    each = sorted(s for s, _ in times)
    print("  one module: median %.2f s, sum %.2f s, largest: %s" % (
        each[len(each) // 2], sum(each),
        ", ".join("%s %.2f s" % (os.path.relpath(p, root), s) for s, p in times[:3])), flush=True)

    # an edit in a body, and back
    tokens = oberon.tokenize(main_text)
    begin = next(tok for tok in tokens if oberon.is_keyword(tok, "BEGIN"))
    lines = main_text.split("\n")
    edited = "\n".join(lines[:begin.line + 1] + [""] + lines[begin.line + 1:])
    change(main_uri, edited, main_path, "a blank line added to a body, checked (with the pause)")
    change(main_uri, main_text, main_path, "  taken away again, checked")

    # IMPORTED: opened, its interface edited and back
    open_(lib_uri, lib_text, lib_path, "open %s, checked" % args.imported)
    lib_tokens = oberon.tokenize(lib_text)
    imp = next((i for i, tok in enumerate(lib_tokens) if oberon.is_keyword(tok, "IMPORT")), 0)
    semi = next(tok for tok in lib_tokens[imp:] if tok.text == ";")
    lib_lines = lib_text.split("\n")
    at = len("\n".join(lib_lines[:semi.line])) + (1 if semi.line else 0) + semi.end_column
    probe = lib_text[:at] + "\nCONST PoclsProbe* = 1;" + lib_text[at:]
    change(lib_uri, probe, lib_path, "an exported constant added to %s, checked" % args.imported, main_path)
    change(lib_uri, lib_text, lib_path, "  taken away again, checked", main_path)

    # requests
    module = oberon.outline(lib_tokens)
    target = next(s for s in module.children if s.kind == oberon.FUNCTION_KIND and s.exported)
    params = {"textDocument": {"uri": lib_uri},
              "position": {"line": target.name_start[0], "character": target.name_start[1]},
              "context": {"includeDeclaration": True}}

    def places(result):
        return "(%d in %d modules)" % (len(result or []), len({r["uri"] for r in result or []}))

    label = "references to %s.%s, project-wide" % (module.name, target.name)
    timed(label, "textDocument/references", params, places)
    timed("  again", "textDocument/references", params, places)
    timed("workspace symbols, all", "workspace/symbol", {"query": ""},
          lambda r: "(%d)" % len(r or []))
    timed("  again", "workspace/symbol", {"query": ""}, lambda r: "(%d)" % len(r or []))
    timed("outline of %s" % args.module, "textDocument/documentSymbol", {"textDocument": {"uri": main_uri}})
    timed("completion in %s's body" % args.module, "textDocument/completion",
          {"textDocument": {"uri": main_uri}, "position": {"line": begin.line + 1, "character": 0}},
          lambda r: "(%d)" % len((r or {}).get("items", [])))
    print("the server's peak memory (VmHWM): %s" % c.peak_memory())
    if args.soak > 0:
        soak(c, args.soak, version, main_uri, main_path, main_text, edited,
             lib_uri, lib_path, lib_text, probe, params)
    c.close()
    report("the whole run", time.monotonic() - whole)


if __name__ == "__main__":
    main()
