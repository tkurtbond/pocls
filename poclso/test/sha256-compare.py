#!/usr/bin/env python3
"""Compares Sha256Test's digests of random files with hashlib's.

    sha256-compare.py PROGRAM DIR

writes random files of many lengths into DIR (which it makes and then
removes), runs PROGRAM on them and checks each digest."""

import hashlib
import os
import random
import shutil
import subprocess
import sys


def main() -> int:
    program, d = sys.argv[1], sys.argv[2]
    os.makedirs(d, exist_ok=True)
    rng = random.Random(4)
    lengths = list(range(0, 130)) + [rng.randrange(130, 20000) for _ in range(40)]
    try:
        paths, expected = [], []
        for i, n in enumerate(lengths):
            data = bytes(rng.randrange(256) for _ in range(n))
            path = os.path.join(d, "f%d" % i)
            with open(path, "wb") as f:
                f.write(data)
            paths.append(path)
            expected.append(hashlib.sha256(data).hexdigest())
        got = subprocess.run([program] + paths, capture_output=True, text=True,
                             check=True).stdout.splitlines()
    finally:
        shutil.rmtree(d, ignore_errors=True)
    bad = [n for n, e, g in zip(lengths, expected, got) if e != g]
    if len(got) != len(expected) or bad:
        print("FAIL - sha256 against hashlib: lengths %s" % bad[:10])
        return 1
    print("ok   - sha256 against hashlib on %d random inputs" % len(lengths))
    return 0


if __name__ == "__main__":
    sys.exit(main())
