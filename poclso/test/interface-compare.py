#!/usr/bin/env python3
"""Compares InterfaceTest's reading of poc -show-module's text with
pocls's (poc.py's interface_names, count_interface,
summarize_interface, declaration_in_interface, declaration_position).

    interface-compare.py PROGRAM DIR POC MODULE...

writes poc -show-module's text for each module into DIR (which it makes
and then removes), POC a command split as a shell splits it (with its
-library-path, say); a module poc does not find is left out. It runs
PROGRAM on those files and compares its output with poc.py's, line by
line."""

import os
import shlex
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
from pocls import poc  # noqa: E402


def dump(path: str, text: str) -> list[str]:
    out = ["FILE " + path, "COUNT " + poc.count_interface(text)]
    names = poc.interface_names(text)
    out += ["NAME %s\t%s\t%s" % n for n in names]
    for name in [n[0] for n in names] + ["NoSuchName"]:
        decl = poc.declaration_in_interface(text, name)
        pos = poc.declaration_position(text, name)
        out.append("DECL %s\t%s\t%s" % (name, decl, "%d %d" % pos if pos else "None"))
    out += ["SUMMARY"] + poc.summarize_interface(text).split("\n") + ["END-SUMMARY"]
    return out


def main() -> int:
    program, d, pocprog, modules = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
    os.makedirs(d, exist_ok=True)
    try:
        paths, expected = [], []
        for m in modules:
            proc = subprocess.run(shlex.split(pocprog) + ["-OC", "-show-module", m], cwd=d, capture_output=True)
            if proc.returncode != 0:
                continue
            path = os.path.join(d, m + ".txt")
            with open(path, "wb") as f:
                f.write(proc.stdout)
            paths.append(path)
            expected += dump(path, proc.stdout.decode("utf-8", "surrogateescape"))
        got = subprocess.run([program] + paths, capture_output=True, check=True).stdout
        got = got.decode("utf-8", "surrogateescape").split("\n")
    finally:
        shutil.rmtree(d, ignore_errors=True)
    if got and got[-1] == "":
        got.pop()
    bad = [(i, e, g) for i, (e, g) in enumerate(zip(expected, got)) if e != g]
    if len(got) != len(expected) or bad:
        print("FAIL - interfaces against poc.py: %d lines, %d expected" % (len(got), len(expected)))
        for i, e, g in bad[:5]:
            print("  line %d\n    want: %r\n    got:  %r" % (i, e, g))
        return 1
    print("ok   - interfaces against poc.py, %d modules, %d lines" % (len(paths), len(expected)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
