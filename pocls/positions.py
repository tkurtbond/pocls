"""Converting columns between the three ways of counting them:

- poc's: 1-based, a count of bytes, a tab one column;
- pocls's own (oberon.py): 0-based, a count of characters (Python str);
- the LSP client's: 0-based, in the position encoding agreed at
  initialize: "utf-8" (bytes) when the client offers it, else the
  default "utf-16" (UTF-16 code units).

Source is read as UTF-8; a byte that is not UTF-8 (a Latin-1 file) is
kept as a lone surrogate by "surrogateescape", one character and one
byte, so that columns still line up with poc's.
"""

from __future__ import annotations

ENCODING = "utf-8"
ERRORS = "surrogateescape"


def decode(data: bytes) -> str:
    return data.decode(ENCODING, ERRORS)


def encode(text: str) -> bytes:
    return text.encode(ENCODING, ERRORS)


def _utf16_length(s: str) -> int:
    return sum(2 if ord(c) > 0xFFFF else 1 for c in s)


def char_to_client(line: str, column: int, encoding: str) -> int:
    """Character column → the client's column."""
    prefix = line[:column]
    if encoding == "utf-8":
        return len(encode(prefix))
    if encoding == "utf-32":
        return len(prefix)
    return _utf16_length(prefix)


def client_to_char(line: str, column: int, encoding: str) -> int:
    """The client's column → character column."""
    if encoding == "utf-32":
        return min(column, len(line))
    count = 0
    for i, c in enumerate(line):
        if count >= column:
            return i
        if encoding == "utf-8":
            count += len(encode(c))
        else:
            count += 2 if ord(c) > 0xFFFF else 1
    return len(line)


def poc_to_char(line: str, column: int) -> int:
    """poc's 1-based byte column → character column."""
    return len(decode(encode(line)[:max(0, column - 1)]))


def split_lines(text: str) -> list[str]:
    """The lines of text, without their ends ("\\r\\n" or "\\n")."""
    lines = text.split("\n")
    return [ln[:-1] if ln.endswith("\r") else ln for ln in lines]
