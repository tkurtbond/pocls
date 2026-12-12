"""A light scanner for Oberon-2 source, for what pocls needs without poc:

- the module's name and its IMPORT list (aliases included), to find the
  modules whose interfaces must be written before poc can check it;
- an outline of its declarations (documentSymbol), and the place a
  module's top-level name is declared (definition);
- the identifier, possibly qualified, at a position (hover, definition).

It is not a parser and does not check anything: poc does that. It must
not fail on text that is being edited, so every rule here gives up
quietly and keeps going. Positions are (line, column), both 0-based,
the column a count of characters (Python str indexes) in the line.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Iterator

KEYWORDS = frozenset("""
    ARRAY BEGIN BY CASE CONST DIV DO ELSE ELSIF END EXIT FOR IF IMPORT IN
    IS LOOP MOD MODULE NIL OF OR POINTER PROCEDURE RECORD REPEAT RETURN
    THEN TO TYPE UNTIL VAR WHILE WITH
""".split())

# Statements and types closed by END (a procedure's or the module's own
# END is told apart by counting these). REPEAT is closed by UNTIL.
END_OPENERS = frozenset(("IF", "WHILE", "FOR", "LOOP", "CASE", "WITH", "RECORD"))

_IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
# A numeral: digits (hex digits for H and X), then H, X, or a fraction
# with an exponent; "1..5" is a range, not a real.
_NUMBER = re.compile(r"[0-9][0-9A-Fa-f]*(?:[HXhx]|\.(?!\.)[0-9]*(?:[EeDd][+-]?[0-9]+)?)?")
_TWO_CHAR = (":=", "<=", ">=", "..")


@dataclass
class Token:
    kind: str  # "ident", "number", "string", "symbol"
    text: str
    line: int
    column: int
    end_line: int
    end_column: int


def tokenize(text: str) -> list[Token]:
    """The tokens of text, comments (nested) left out."""
    return list(_tokens(text))


def _tokens(text: str) -> Iterator[Token]:
    line, line_start = 0, 0
    i, n = 0, len(text)

    def advance_to(j: int) -> None:
        # count the newlines in text[i:j]
        nonlocal line, line_start
        k = text.find("\n", i, j)
        while k >= 0:
            line += 1
            line_start = k + 1
            k = text.find("\n", k + 1, j)

    while i < n:
        c = text[i]
        if c == "\n":
            line += 1
            i += 1
            line_start = i
            continue
        if c in " \t\r\f\v":
            i += 1
            continue
        if text.startswith("(*", i):
            depth, j = 1, i + 2
            while j < n and depth > 0:
                if text.startswith("(*", j):
                    depth += 1
                    j += 2
                elif text.startswith("*)", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            advance_to(j)
            i = j
            continue
        start_line, start_col = line, i - line_start
        if c == '"' or c == "'":
            j = text.find(c, i + 1)
            eol = text.find("\n", i + 1)
            if eol < 0:
                eol = n
            if j < 0 or j > eol:  # unterminated: up to the end of the line
                j = eol - 1
            yield (Token("string", text[i:j + 1], start_line, start_col,
                                start_line, j + 1 - line_start))
            i = j + 1
            continue
        m = _IDENT.match(text, i) if (c.isalpha() or c == "_") else None
        if m:
            kind = "ident"
        else:
            m = _NUMBER.match(text, i) if c.isdigit() else None
            kind = "number"
        if m:
            yield (Token(kind, m.group(), start_line, start_col,
                                start_line, m.end() - line_start))
            i = m.end()
            continue
        sym = text[i:i + 2] if text[i:i + 2] in _TWO_CHAR else c
        yield (Token("symbol", sym, start_line, start_col,
                            start_line, start_col + len(sym)))
        i += len(sym)


def is_keyword(tok: Token, word: str | None = None) -> bool:
    return tok.kind == "ident" and tok.text in KEYWORDS and (word is None or tok.text == word)


def is_name(tok: Token) -> bool:
    return tok.kind == "ident" and tok.text not in KEYWORDS


# ---------------------------------------------------------------------------
# The module header


@dataclass
class Import:
    alias: str        # the name the importing module uses
    module: str       # the imported module's real name
    alias_token: Token
    module_token: Token


@dataclass
class Header:
    name: str | None = None
    name_token: Token | None = None
    imports: list[Import] = field(default_factory=list)


def parse_header(tokens: list[Token]) -> Header:
    """MODULE name; IMPORT a, b := c; ... as far as it goes."""
    h = Header()
    k = 0
    if k < len(tokens) and is_keyword(tokens[k], "MODULE"):
        k += 1
        if k < len(tokens) and is_name(tokens[k]):
            h.name, h.name_token = tokens[k].text, tokens[k]
            k += 1
    while k < len(tokens) and tokens[k].text == ";":
        k += 1
    if not (k < len(tokens) and is_keyword(tokens[k], "IMPORT")):
        return h
    k += 1
    while k < len(tokens) and tokens[k].text != ";" and not is_keyword(tokens[k]):
        if is_name(tokens[k]):
            first = tokens[k]
            if k + 2 < len(tokens) and tokens[k + 1].text == ":=" and is_name(tokens[k + 2]):
                h.imports.append(Import(first.text, tokens[k + 2].text, first, tokens[k + 2]))
                k += 3
            else:
                h.imports.append(Import(first.text, first.text, first, first))
                k += 1
        else:
            k += 1
    return h


def header(text: str) -> Header:
    """parse_header(tokenize(text)), but scanning only as far as the header
    goes: up to the IMPORT list's ";", or the first other keyword."""
    tokens: list[Token] = []
    imports = False
    for tok in _tokens(text):
        tokens.append(tok)
        if tok.kind == "ident" and tok.text in KEYWORDS:
            if tok.text == "IMPORT":
                imports = True
            elif tok.text != "MODULE":
                break
        elif imports and tok.text == ";":
            break
    return parse_header(tokens)


# ---------------------------------------------------------------------------
# The outline

# LSP SymbolKind values
MODULE_KIND, CLASS_KIND, METHOD_KIND, FUNCTION_KIND = 2, 5, 6, 12
VARIABLE_KIND, CONSTANT_KIND, STRUCT_KIND = 13, 14, 23
FIELD_KIND = 8


@dataclass
class Symbol:
    name: str
    kind: int
    detail: str
    start: tuple[int, int]
    end: tuple[int, int]
    name_start: tuple[int, int]
    name_end: tuple[int, int]
    exported: bool = False
    children: list["Symbol"] = field(default_factory=list)
    mark: str = ""          # "*", "-" (read-only) or ""

    def contains(self, pos: tuple[int, int]) -> bool:
        return self.start <= pos <= self.end


@dataclass
class _Frame:
    symbol: Symbol
    opens: int = 0          # statements and RECORDs open, closed by END
    depth: int = 0          # ( [ { open
    section: str | None = None
    in_body: bool = False


def _start(t: Token) -> tuple[int, int]:
    return (t.line, t.column)


def _end(t: Token) -> tuple[int, int]:
    return (t.end_line, t.end_column)


def _skip_group(tokens: list[Token], k: int) -> int:
    """tokens[k] opens ( or [; the index after the one that closes it."""
    opener = tokens[k].text
    closer = ")" if opener == "(" else "]"
    depth = 0
    while k < len(tokens):
        if tokens[k].text == opener:
            depth += 1
        elif tokens[k].text == closer:
            depth -= 1
            if depth == 0:
                return k + 1
        k += 1
    return k


def _text_of(tokens: list[Token], a: int, b: int) -> str:
    """tokens[a:b] as one line of text, roughly as written."""
    out = []
    prev: Token | None = None
    for t in tokens[a:b]:
        if prev is not None and (prev.end_line != t.line or prev.end_column != t.column):
            if not (t.text in (")", "]", ",", ";", ":") or prev.text in ("(", "[")):
                out.append(" ")
        out.append(t.text)
        prev = t
    return "".join(out)


def outline(tokens: list[Token]) -> Symbol | None:
    """The module and its declarations: constants, types, variables and
    procedures, procedures holding their own. None without a MODULE. A
    procedure ends at the END that closes what it opened, or at an
    "END P" with its name whatever is still open in it (a statement
    being written), or at a later "END P" past an END too many, or
    before a PROCEDURE met in its statements (its END not written yet)."""
    if not (len(tokens) >= 2 and is_keyword(tokens[0], "MODULE") and is_name(tokens[1])):
        return None
    module = Symbol(tokens[1].text, MODULE_KIND, "MODULE", _start(tokens[0]),
                    _end(tokens[-1]), _start(tokens[1]), _end(tokens[1]))
    frames = [_Frame(module)]
    prev = None  # the text of the previous token, "" for a literal
    k = 2
    n = len(tokens)
    while k < n and frames:
        t = tokens[k]
        f = frames[-1]
        text = t.text if t.kind in ("ident", "symbol") else ""
        if text in ("(", "[", "{"):
            f.depth += 1
        elif text in (")", "]", "}"):
            f.depth = max(0, f.depth - 1)
        elif text in ("CONST", "TYPE", "VAR") and not f.in_body and f.opens == 0 and f.depth == 0:
            f.section = text
        elif text == "BEGIN" and f.opens == 0 and f.depth == 0:
            f.in_body, f.section = True, None
        elif text in END_OPENERS:
            f.opens += 1
        elif text == "END":
            name = tokens[k + 1] if k + 1 < n and is_name(tokens[k + 1]) else None
            # "END P" ends the open procedure (or module) P, whatever
            # statements before it are left open while being edited
            target = next((i for i in range(len(frames) - 1, -1, -1)
                           if name is not None and frames[i].symbol.name == name.text), None)
            if target is None and name is not None and f.opens == 0 and f.symbol.children:
                done = f.symbol.children[-1]
                if done.kind in (FUNCTION_KIND, METHOD_KIND) and done.name == name.text:
                    # P ended at an END too many before its own "END P"
                    done.end = _end(name)
                    prev = "END"
                    k += 2
                    continue
            if target is None and f.opens > 0:
                f.opens -= 1
            else:
                if target is None:
                    target = len(frames) - 1
                for g in frames[target + 1:]:   # not ended while being edited
                    g.symbol.end = _end(tokens[k - 1])
                frames[target].symbol.end = _end(name if name is not None else t)
                del frames[target:]
                prev = "END"
                k += 2 if name is not None else 1
                continue
        elif (text == "PROCEDURE" and prev in (";", "CONST", "TYPE", "VAR", None)
              and f.opens == 0 and f.depth == 0 and not f.in_body):
            k = _procedure(tokens, k, frames)
            prev = ";"
            continue
        elif text == "PROCEDURE" and f.in_body and len(frames) > 1:
            # never in statements: the procedures whose bodies it is in
            # are not finished yet, and it follows them
            while len(frames) > 1 and frames[-1].in_body:
                frames.pop().symbol.end = _end(tokens[k - 1])
            if frames[-1].in_body:
                k += 1
                continue
            k = _procedure(tokens, k, frames)
            prev = ";"
            continue
        elif (is_name(t) and f.section and not f.in_body and f.opens == 0 and f.depth == 0
              and (prev in (f.section, ";") or (prev == "," and f.section == "VAR"))):
            _declaration(tokens, k, f)
        prev = text
        k += 1
    for f in frames:  # unfinished, while being edited
        f.symbol.end = _end(tokens[-1])
    return module


def _procedure(tokens: list[Token], k: int, frames: list[_Frame]) -> int:
    """tokens[k] is the PROCEDURE of a declaration: adds its Symbol, and a
    frame for its body unless it is a forward or external declaration.
    Returns the index after its heading."""
    start = tokens[k]
    n = len(tokens)
    j = k + 1
    forward = external = False
    receiver = ""
    if j < n and tokens[j].text == "^":
        forward = True
        j += 1
    if j < n and tokens[j].text == "[":
        external = True
        j = _skip_group(tokens, j)
    if j < n and tokens[j].text == "(":
        end = _skip_group(tokens, j)
        receiver = _text_of(tokens, j, end)
        j = end
    if not (j < n and is_name(tokens[j])):
        return j  # being written
    name = tokens[j]
    j += 1
    exported = j < n and tokens[j].text in ("*", "-")
    # the heading ends at the ";" outside parentheses
    depth = 0
    h = j
    while h < n:
        if tokens[h].text == "(":
            depth += 1
        elif tokens[h].text == ")":
            depth -= 1
        elif depth == 0 and (tokens[h].text == ";" or is_keyword(tokens[h])):
            break
        h += 1
    detail = _text_of(tokens, k, min(h, n))
    sym = Symbol(name.text, METHOD_KIND if receiver else FUNCTION_KIND, detail,
                 _start(start), _end(tokens[min(h, n - 1)]), _start(name), _end(name),
                 exported, mark=tokens[j].text if exported else "")
    frames[-1].symbol.children.append(sym)
    frames[-1].section = None
    if not (forward or external):
        frames.append(_Frame(sym))
    return h + 1 if h < n and tokens[h].text == ";" else h


def _declaration(tokens: list[Token], k: int, f: _Frame) -> None:
    """tokens[k] names a constant, type or variable in f's section."""
    name = tokens[k]
    n = len(tokens)
    j = k + 1
    exported = j < n and tokens[j].text in ("*", "-")
    mark = tokens[j].text if exported else ""
    if exported:
        j += 1
    if f.section == "VAR":
        kind = VARIABLE_KIND
        # the type follows the ":" after the list of names
        while j < n and tokens[j].text not in (":", ";") and not is_keyword(tokens[j]):
            j += 1
        detail = _text_of(tokens, j + 1, _statement_end(tokens, j + 1)) if j < n and tokens[j].text == ":" else ""
    else:
        kind = CONSTANT_KIND if f.section == "CONST" else CLASS_KIND
        rhs = j + 1 if j < n and tokens[j].text == "=" else j
        end = _statement_end(tokens, rhs)
        detail = _text_of(tokens, rhs, end)
        if f.section == "TYPE" and rhs < n and is_keyword(tokens[rhs], "RECORD"):
            kind = STRUCT_KIND
            detail = "RECORD"
        elif f.section == "TYPE" and rhs < n and is_keyword(tokens[rhs], "POINTER") and detail.endswith("RECORD"):
            detail = "POINTER TO RECORD"
    f.symbol.children.append(Symbol(name.text, kind, detail, _start(name), _end(name),
                                    _start(name), _end(name), exported, mark=mark))


_NOT_IN_A_TYPE = ("BEGIN", "CONST", "TYPE", "VAR", "IMPORT", "MODULE")


def add_fields(module: Symbol, tokens: list[Token]) -> None:
    """Put each record's fields, by the scanner, under the outline's
    symbol of the type or variable declared with it (the last name of
    "VAR a, b: RECORD"), a field's own record's under that field, each
    holder ending after the record's END; with its type as written. A guess
    by text, for when poc's index of the text is not at hand: a record
    that is not finished has the fields written so far."""
    by_place: dict[tuple[int, int], Symbol] = {}

    def collect(s: Symbol) -> None:
        by_place[s.name_start] = s
        for c in s.children:
            collect(c)

    collect(module)
    n = len(tokens)
    k = 0
    while k < n:
        if not is_keyword(tokens[k], "RECORD"):
            k += 1
            continue
        owner = _record_owner(tokens, k)
        fields, end = _record_fields(tokens, k)
        parent = by_place.get(_start(owner)) if owner is not None else None
        if parent is not None:
            parent.children.extend(fields)
            if end is not None:
                parent.end = _end(tokens[end])
        k = end + 1 if end is not None else n


def _record_owner(tokens: list[Token], r: int) -> Token | None:
    """The name declared with the RECORD at r: the name before the ":" or
    "=" that its type follows (through POINTER TO and ARRAY ... OF)."""
    b = r - 1
    while b >= 0 and tokens[b].text not in (":", "=", ";") and not (
            is_keyword(tokens[b]) and tokens[b].text not in ("POINTER", "TO", "ARRAY", "OF")):
        b -= 1
    if b < 1 or tokens[b].text == ";" or is_keyword(tokens[b]):
        return None
    name = b - 1
    if tokens[name].text in ("*", "-"):
        name -= 1
    return tokens[name] if name >= 0 and is_name(tokens[name]) else None


def _record_fields(tokens: list[Token], r: int) -> tuple[list[Symbol], int | None]:
    """The fields of the RECORD at r, a field's own record's under it, and
    the index of the record's END; None for that when the record does
    not end (half-typed text)."""
    n = len(tokens)
    fields: list[Symbol] = []
    j = r + 1
    if j < n and tokens[j].text == "(":
        while j < n and tokens[j].text != ")" and not is_keyword(tokens[j]):
            j += 1
        if j < n and tokens[j].text == ")":
            j += 1
    while j < n:
        t = tokens[j]
        start = j
        if is_keyword(t, "END"):
            return fields, j
        if is_keyword(t) and t.text in _NOT_IN_A_TYPE:
            return fields, None
        names: list[tuple[Token, str]] = []
        while j < n and is_name(tokens[j]):
            mark = tokens[j + 1].text if j + 1 < n and tokens[j + 1].text in ("*", "-") else ""
            names.append((tokens[j], mark))
            j += 2 if mark else 1
            if j < n and tokens[j].text == ",":
                j += 1
            else:
                break
        if not names or not (j < n and tokens[j].text == ":"):
            # not a field list: on to the next ";" or keyword, and past
            # what is there when that is where it started
            while j < n and tokens[j].text != ";" and not is_keyword(tokens[j]):
                j += 1
            if j == start:
                j += 1
            continue
        j += 1
        detail = _type_text(tokens, j)
        inner: list[Symbol] = []
        inner_end: Token | None = None
        depth = 0
        while j < n:
            t = tokens[j]
            if is_keyword(t, "RECORD"):
                inner, e = _record_fields(tokens, j)
                if e is None:
                    j = n
                    break
                inner_end = tokens[e]
                j = e + 1
                continue
            if t.text == "(":
                depth += 1
            elif t.text == ")":
                depth -= 1
            elif depth <= 0 and (t.text == ";" or is_keyword(t, "END")):
                break
            elif is_keyword(t) and t.text in _NOT_IN_A_TYPE:
                break
            j += 1
        for i, (name, mark) in enumerate(names):
            field = Symbol(name.text, FIELD_KIND, detail, _start(name), _end(name),
                           _start(name), _end(name), exported=bool(mark), mark=mark)
            if i == len(names) - 1:
                field.children = inner
                if inner_end is not None:
                    field.end = _end(inner_end)
            fields.append(field)
    return fields, None


def _statement_end(tokens: list[Token], j: int) -> int:
    """From j, the index of the ";" ending a declaration, outside brackets;
    for a RECORD, its first token is far enough for a detail."""
    depth = 0
    k = j
    while k < len(tokens):
        t = tokens[k].text
        if t in ("(", "[", "{"):
            depth += 1
        elif t in (")", "]", "}"):
            depth -= 1
        elif depth == 0 and (t == ";" or t == "RECORD" or (is_keyword(tokens[k]) and t in ("END", "BEGIN", "PROCEDURE", "CONST", "TYPE", "VAR"))):
            return k + 1 if t == "RECORD" else k
        k += 1
    return k


def find_top_level(module: Symbol, name: str) -> Symbol | None:
    for s in module.children:
        if s.name == name:
            return s
    return None


def find_member(tokens: list[Token], record: str, name: str) -> Token | None:
    """Where the module of tokens declares name, a field or a type-bound
    procedure of record, given by its path as poc's index gives it (T,
    P.base, T.f, A.element): a guess by text, for a module poc has not
    indexed. In a module's source or in poc -show-module's text."""
    head, *rest = record.split(".")
    parts = [p for p in rest if p not in ("base", "element")] + [name]
    n = len(tokens)
    # the field: in the declaration of the type head, the first of parts,
    # then the next, ...
    for k in range(n - 2):
        if not (is_name(tokens[k]) and tokens[k].text == head):
            continue
        j = k + 1
        if j < n and tokens[j].text in ("*", "-"):
            j += 1
        if not (j < n and tokens[j].text == "="):
            continue
        depth = 0
        brackets = 0
        want = list(parts)
        for i in range(j + 1, n):
            t = tokens[i]
            if is_keyword(t, "RECORD"):
                depth += 1
            elif is_keyword(t, "END"):
                depth -= 1
            elif depth <= 0 and (t.text == ";" or depth < 0 or t.text in (
                    "PROCEDURE", "BEGIN", "CONST", "TYPE", "VAR")):
                break
            elif t.text in ("(", "["):
                brackets += 1
            elif t.text in (")", "]"):
                brackets -= 1
            elif (is_name(t) and t.text == want[0] and brackets == 0
                  and depth == len(parts) - len(want) + 1 and _names_field(tokens, i)):
                want.pop(0)
                if not want:
                    return t
        break
    # the type-bound procedure: its body's heading, or failing that its
    # forward declaration; one whose receiver names head first
    found: list[tuple[bool, bool, Token]] = []
    for k in range(n):
        if not is_keyword(tokens[k], "PROCEDURE"):
            continue
        j = k + 1
        forward = j < n and tokens[j].text == "^"
        if forward:
            j += 1
        if not (j < n and tokens[j].text == "("):
            continue
        end = _skip_group(tokens, j)
        if end < n and is_name(tokens[end]) and tokens[end].text == name:
            names_head = any(t.text == head for t in tokens[j:end])
            found.append((not names_head, forward, tokens[end]))
    if found:
        return min(found, key=lambda f: (f[0], f[1]))[2]
    return None


def _names_field(tokens: list[Token], i: int) -> bool:
    """Whether the name tokens[i], in a record outside brackets, is where a
    field's name is: after RECORD, a ";", a "," or the base type's ")",
    and before a mark, a "," or the ":" (not a type's name, nor an
    array's length)."""
    before = tokens[i - 1]
    after = tokens[i + 1].text if i + 1 < len(tokens) else ""
    return ((is_keyword(before, "RECORD") or before.text in (";", ",", ")"))
            and after in ("*", "-", ",", ":"))


def _type_end(tokens: list[Token], j: int) -> int:
    """From j, the start of a type in a variable's, a parameter's or a
    field's declaration, the index after its end: the ";" or ")" that ends
    it, or the END of the record it is in, outside brackets and records."""
    depth = records = 0
    k = j
    while k < len(tokens):
        t = tokens[k]
        if t.text in ("(", "[", "{"):
            depth += 1
        elif t.text in (")", "]", "}"):
            if depth == 0:
                return k
            depth -= 1
        elif is_keyword(t, "RECORD"):
            records += 1
        elif is_keyword(t, "END"):
            if records == 0:
                return k
            records -= 1
        elif depth == 0 and records == 0 and (t.text == ";" or (is_keyword(t) and t.text in (
                "BEGIN", "CONST", "TYPE", "VAR", "IMPORT", "MODULE"))):
            return k
        k += 1
    return k


def _type_text(tokens: list[Token], j: int) -> str:
    """The type that starts at j, as written; a record's as RECORD alone."""
    if j < len(tokens) and is_keyword(tokens[j], "RECORD"):
        return "RECORD"
    end = _type_end(tokens, j)
    for k in range(j, end):
        if is_keyword(tokens[k], "RECORD"):
            return _text_of(tokens, j, k + 1)
    return _text_of(tokens, j, end)


def type_text(tokens: list[Token], j: int) -> str:
    """The type that starts at j, as written (a record's as RECORD
    alone)."""
    return _type_text(tokens, j)


def declaration_text(tokens: list[Token], k: int, kind: str) -> str | None:
    """The declaration of the name tokens[k], of kind as poc's index gives
    it (const type var param field proc method), as Oberon-2 text:
    "VAR x: T", "x: T" for a field, "VAR x: T" or "x: T" for a parameter
    by reference or by value, "CONST c = 1", "TYPE T = ...", or a
    procedure's heading. None when the text around it does not look like
    one: a guess by text, for names the outline does not have."""
    n = len(tokens)
    if not (0 <= k < n and is_name(tokens[k])):
        return None
    name = tokens[k]
    j = k + 1
    mark = ""
    if j < n and tokens[j].text in ("*", "-"):
        mark = tokens[j].text
        j += 1
    if kind in ("var", "param", "field"):
        # the type follows the ":" after the list of names
        while j < n and (tokens[j].text in (",", "*", "-") or is_name(tokens[j])):
            j += 1
        if not (j < n and tokens[j].text == ":"):
            return None
        typ = _type_text(tokens, j + 1)
        if kind == "field":
            return "%s%s: %s" % (name.text, mark, typ)
        by_reference = False
        if kind == "param":
            b = k - 1
            while b >= 0 and (tokens[b].text == "," or is_name(tokens[b])):
                b -= 1
            by_reference = b >= 0 and is_keyword(tokens[b], "VAR")
        if kind == "param" and not by_reference:
            return "%s: %s" % (name.text, typ)
        return "VAR %s%s: %s" % (name.text, mark, typ)
    if kind in ("const", "type"):
        if not (j < n and tokens[j].text == "="):
            return None
        word = "CONST" if kind == "const" else "TYPE"
        if kind == "type":
            rhs = _type_text(tokens, j + 1)
        else:
            rhs = _text_of(tokens, j + 1, _statement_end(tokens, j + 1))
        return "%s %s%s = %s" % (word, name.text, mark, rhs)
    if kind in ("proc", "method"):
        b = k - 1
        if b >= 0 and tokens[b].text == ")":
            depth = 0
            while b >= 0:
                if tokens[b].text == ")":
                    depth += 1
                elif tokens[b].text == "(":
                    depth -= 1
                    if depth == 0:
                        break
                b -= 1
            b -= 1
        if b >= 0 and tokens[b].text == "]":
            while b >= 0 and tokens[b].text != "[":
                b -= 1
            b -= 1
        if b >= 0 and tokens[b].text == "^":
            b -= 1
        if not (b >= 0 and is_keyword(tokens[b], "PROCEDURE")):
            return None
        depth = 0
        h = j
        while h < n:
            if tokens[h].text == "(":
                depth += 1
            elif tokens[h].text == ")":
                depth -= 1
            elif depth == 0 and (tokens[h].text == ";" or is_keyword(tokens[h])):
                break
            h += 1
        return _text_of(tokens, b, h)
    return None


RECORD_LINES = 40  # a record shown in a hover: at most so many lines


def with_record(declaration: str, text: str, tokens: list[Token], k: int, end: int) -> str:
    """declaration, as declaration_text gives it for the name tokens[k],
    with its record written out: the text from the first RECORD after
    tokens[k] to the END that is tokens[end], as it stands in text (the
    base type, the fields and the comments), the lines after the first
    dedented to the END's; long records cut short. declaration as it is
    when it does not end with that RECORD."""
    if not (declaration.endswith("RECORD") and 0 <= k < end < len(tokens)
            and is_keyword(tokens[end], "END")):
        return declaration
    r = next((j for j in range(k + 1, end) if is_keyword(tokens[j], "RECORD")), None)
    if r is None:
        return declaration
    lines = text.split("\n")
    first, last = tokens[r], tokens[end]
    if first.line == last.line:
        body = [lines[first.line][first.column:last.end_column]]
    else:
        body = [lines[first.line][first.column:].rstrip()]
        rest = [line.rstrip() for line in lines[first.line + 1:last.line]]
        rest.append(lines[last.line][:last.end_column])
        indent = min((len(line) - len(line.lstrip()) for line in rest if line.strip()), default=0)
        rest = [line[indent:] for line in rest]
        if len(rest) > RECORD_LINES:
            rest = rest[:RECORD_LINES - 2] + ["  ...", rest[-1]]
        body += rest
    return declaration[:-len("RECORD")] + "\n".join(body)


def scopes_at(module: Symbol, pos: tuple[int, int]) -> list[Symbol]:
    """The module and the procedures around pos, outermost first."""
    chain = [module]
    node = module
    while True:
        inner = next((c for c in node.children
                      if c.kind in (FUNCTION_KIND, METHOD_KIND) and c.contains(pos)), None)
        if inner is None:
            break
        chain.append(inner)
        node = inner
    return chain


def find_in_scope(module: Symbol, name: str, pos: tuple[int, int]) -> Symbol | None:
    """name as declared in the innermost procedure around pos that declares
    it, else at the module's level: a guess by text, not by poc's rules
    (parameters and record fields are not in the outline)."""
    for scope in reversed(scopes_at(module, pos)):
        for c in scope.children:
            if c.name == name:
                return c
    return None


def parameters(heading: str) -> list[tuple[str, str]]:
    """The receiver and the formal parameters of a procedure heading
    ("PROCEDURE (b: Box) Draw*(VAR x, y: INTEGER): INTEGER"), each as
    (name, its declaration: "VAR x: INTEGER"), in order."""
    return [(name.text, decl) for name, decl, _ in _parameters(heading)]


def formal_parameters(heading: str) -> list[tuple[str, str, int, int]]:
    """The formal parameters of a procedure heading of one line, its
    receiver left out: (name, its declaration, the name's start and end
    columns in heading)."""
    return [(name.text, decl, name.column, name.end_column)
            for name, decl, receiver in _parameters(heading) if not receiver]


def _parameters(heading: str) -> list[tuple[Token, str, bool]]:
    """(name, declaration, whether it is the receiver) of each of a
    heading's parameters."""
    tokens = tokenize(heading)
    n = len(tokens)
    out: list[tuple[Token, str, bool]] = []
    k = 1 if n and is_keyword(tokens[0], "PROCEDURE") else 0
    if k < n and tokens[k].text == "^":
        k += 1
    groups = []
    if k < n and tokens[k].text == "(":
        end = _skip_group(tokens, k)
        groups.append((k, end, True))
        k = end
    if k < n and is_name(tokens[k]):
        k += 1
        if k < n and tokens[k].text in ("*", "-"):
            k += 1
        if k < n and tokens[k].text == "(":
            groups.append((k, _skip_group(tokens, k), False))
    for a, b, receiver in groups:
        # sections separated by ";" at the group's own depth
        depth = 0
        section = a + 1
        for j in range(a, b):
            t = tokens[j].text
            if t in ("(", "["):
                depth += 1
            elif t in (")", "]"):
                depth -= 1
            if depth == 0 or (depth == 1 and t == ";"):
                out.extend((name, decl, receiver)
                           for name, decl in _parameter_section(tokens, section, j))
                section = j + 1
    return out


def _parameter_section(tokens: list[Token], a: int, b: int) -> list[tuple[Token, str]]:
    """tokens[a:b]: "[VAR] x, y: T"."""
    mode = ""
    if a < b and tokens[a].kind == "ident" and tokens[a].text in ("VAR", "IN"):
        mode = tokens[a].text + " "
        a += 1
    names = []
    j = a
    while j < b and tokens[j].text != ":":
        if is_name(tokens[j]):
            names.append(tokens[j])
        j += 1
    type_text = _text_of(tokens, j + 1, b) if j < b else ""
    return [(name, "%s%s: %s" % (mode, name.text, type_text) if type_text else mode + name.text)
            for name in names]


# Keywords that may be in an expression: any other ends the search for
# the call around a position.
_EXPRESSION_KEYWORDS = frozenset(("DIV", "MOD", "OR", "IN", "IS", "NIL"))


def open_call(tokens: list[Token]) -> tuple[list[tuple], int] | None:
    """tokens end inside the arguments of a call, "P(a, b": the called
    designator (as designator gives it, a super call's "^" left out) and
    how many arguments are before the position's (here 1). The callee
    may span lines, as designator reads it, but it ends on the line of
    its "("."""
    depth = 0
    commas = 0
    k = len(tokens) - 1
    while k >= 0:
        t = tokens[k]
        if t.text in (")", "]", "}"):
            depth += 1
        elif t.text in ("[", "{"):
            if depth == 0:
                commas = 0   # an index's or a set's: the call is further out
            else:
                depth -= 1
        elif t.text == "(":
            if depth == 0:
                break
            depth -= 1
        elif depth == 0 and t.text == ",":
            commas += 1
        elif depth == 0 and (t.text in (";", ":=") or (
                is_keyword(t) and t.text not in _EXPRESSION_KEYWORDS)):
            return None
        k -= 1
    if k < 1:
        return None
    line = tokens[k].line
    callee = tokens[:k]
    if callee[-1].text == "^":
        callee = callee[:-1]
    if not callee or callee[-1].end_line != line:
        return None
    dot = Token("symbol", ".", line, 0, line, 0)
    found = designator(callee + [dot])
    return (found, commas) if found is not None else None


# Statements that END (or UNTIL) closes, and a record type.
_OPENERS = frozenset(("IF", "CASE", "WHILE", "FOR", "LOOP", "WITH", "REPEAT", "RECORD"))


def with_guard(tokens: list[Token], k: int, name: str) -> int | None:
    """Where tokens[k] is, inside the clause "name: T DO" of a WITH
    statement, the index of T's first token; None outside one. The
    innermost WITH that guards name is the one."""
    depth = 0
    seen_do = False      # the clause around k found: a DO, or an ELSE
    guard = None         # its "name: T", when it is one
    for j in range(min(k, len(tokens)) - 1, -1, -1):
        t = tokens[j]
        if not is_keyword(t):
            continue
        if t.text in ("END", "UNTIL"):
            depth += 1
        elif t.text in _OPENERS:
            if depth > 0:
                depth -= 1
                continue
            if t.text == "WITH" and guard is not None:
                return guard
            seen_do, guard = False, None
        elif depth > 0:
            continue
        elif t.text == "DO" and not seen_do:
            seen_do = True
            guard = _guard_before(tokens, j, name)
        elif t.text == "ELSE" and not seen_do:
            seen_do = True
        elif t.text in ("BEGIN", "PROCEDURE", "MODULE", "CONST", "TYPE", "VAR", "IMPORT"):
            return None
    return None


def _guard_before(tokens: list[Token], j: int, name: str) -> int | None:
    """Where tokens[j] is the DO of a WITH clause "| name: M.T DO", the
    index of M.T's first token."""
    a = j - 1
    if a < 0 or not is_name(tokens[a]):
        return None
    if a >= 2 and tokens[a - 1].text == "." and is_name(tokens[a - 2]):
        a -= 2
    if (a >= 3 and tokens[a - 1].text == ":" and tokens[a - 2].text == name
            and is_name(tokens[a - 2])
            and (tokens[a - 3].text == "|" or is_keyword(tokens[a - 3], "WITH"))):
        return a
    return None


def in_import_list(tokens: list[Token]) -> bool:
    """Whether tokens end where an IMPORT list wants a module's name:
    after IMPORT, a "," or a ":=" of the list."""
    if not tokens or not (is_keyword(tokens[-1], "IMPORT") or tokens[-1].text in (",", ":=")):
        return False
    for t in reversed(tokens):
        if is_keyword(t, "IMPORT"):
            return True
        if not (is_name(t) or t.text in (",", ":=")):
            return False
    return False


_SENTINEL = "Zq9Sentinel"


def in_code(text: str) -> bool:
    """Whether the end of text is in code, not in a comment or a string."""
    tokens = tokenize(text + " " + _SENTINEL)
    return bool(tokens) and tokens[-1].kind == "ident" and tokens[-1].text == _SENTINEL


# ---------------------------------------------------------------------------
# The word at a position


@dataclass
class Word:
    qualifier: str | None   # "M" of "M.x", when there is one
    name: str
    start: int              # columns of name in its line
    end: int
    on_qualifier: bool = False  # the position is on the qualifier


def word_at(line: str, column: int) -> Word | None:
    """The identifier at or just before column in line, with the
    identifier before a "." in front of it, or the one after a "." behind
    it when the position is on the first of the two."""
    for m in _IDENT.finditer(line):
        if m.start() <= column <= m.end():
            break
    else:
        return None
    if line[m.start()].isdigit():
        return None
    name, start, end = m.group(), m.start(), m.end()
    before = line[:start]
    q = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*\.\s*$", before)
    if q and not before.rstrip().endswith(".."):
        return Word(q.group(1), name, start, end)
    after = re.match(r"\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)", line[end:])
    if after and not line[end:].lstrip().startswith(".."):
        return Word(name, after.group(1), start, end, on_qualifier=True)
    return Word(None, name, start, end)


# ---------------------------------------------------------------------------
# Types, for completion after "x.": records, their fields and type-bound
# procedures, by text


def declared(tokens: list[Token]) -> dict[str, tuple[str, int]]:
    """The types and variables tokens declares, each as (TYPE or VAR, the
    index where its type starts): the first declaration of each name, so a
    module's own before those inside its procedures."""
    out: dict[str, tuple[str, int]] = {}
    n = len(tokens)
    section = None
    depth = records = 0
    prev = None
    k = 0
    while k < n:
        t = tokens[k]
        text = t.text
        if text in ("(", "[", "{"):
            depth += 1
        elif text in (")", "]", "}"):
            depth = max(0, depth - 1)
        elif is_keyword(t, "RECORD"):
            records += 1
        elif is_keyword(t, "END") and records:
            records -= 1
        elif depth == 0 and records == 0 and is_keyword(t) and (
                text in ("CONST", "TYPE", "VAR", "BEGIN", "END", "IMPORT")
                or (text == "PROCEDURE" and prev in (";", None))):
            # a procedure's declaration; not a procedure type's PROCEDURE
            section = text if text in ("CONST", "TYPE", "VAR") else None
        elif (section in ("TYPE", "VAR") and depth == 0 and records == 0 and is_name(t)
              and prev in (";", section, ",")):
            j = k + 1
            if j < n and tokens[j].text in ("*", "-"):
                j += 1
            if section == "TYPE" and j < n and tokens[j].text == "=":
                out.setdefault(text, ("TYPE", j + 1))
            elif section == "VAR":
                names = [text]
                while j + 1 < n and tokens[j].text == "," and is_name(tokens[j + 1]):
                    names.append(tokens[j + 1].text)
                    j += 2
                    if j < n and tokens[j].text in ("*", "-"):
                        j += 1
                if j < n and tokens[j].text == ":":
                    for name in names:
                        out.setdefault(name, ("VAR", j + 1))
                    k = j
                    prev = ":"
                    k += 1
                    continue
        prev = text
        k += 1
    return out


def type_start(tokens: list[Token], k: int) -> int | None:
    """tokens[k] names a variable, a field or a parameter: the index where
    its type starts, after the ":" that ends its list of names."""
    n = len(tokens)
    j = k + 1
    while j < n and (tokens[j].text in (",", "*", "-") or is_name(tokens[j])):
        j += 1
    return j + 1 if j < n and tokens[j].text == ":" else None


def qualident(tokens: list[Token], j: int) -> tuple[str | None, str, int] | None:
    """The (qualifier, name, index after it) of the name at j: "M.T" or
    "T"."""
    n = len(tokens)
    if not (j < n and is_name(tokens[j])):
        return None
    if j + 2 < n and tokens[j + 1].text == "." and is_name(tokens[j + 2]):
        return tokens[j].text, tokens[j + 2].text, j + 3
    return None, tokens[j].text, j + 1


@dataclass
class Field:
    name: str
    exported: bool
    type_start: int     # index of its type's first token
    text: str           # "f*: T"


def enclosing_record(tokens: list[Token], k: int) -> int | None:
    """The index of the RECORD whose fields tokens[k] is among (not a
    record's nested in a field's type); None outside one."""
    depth = 0
    for j in range(k - 1, -1, -1):
        t = tokens[j]
        if is_keyword(t, "END"):
            depth += 1
        elif is_keyword(t, "RECORD"):
            if depth == 0:
                return j
            depth -= 1
        elif depth == 0 and is_keyword(t) and t.text in (
                "BEGIN", "MODULE", "CONST", "TYPE", "VAR", "IMPORT"):
            return None
    return None


def record_fields(tokens: list[Token], j: int) -> tuple[int | None, list[Field]]:
    """tokens[j] is RECORD: the index of its base type's name, if it has
    one, and its fields."""
    n = len(tokens)
    k = j + 1
    base = None
    if k < n and tokens[k].text == "(":
        base = k + 1
        k = _skip_group(tokens, k)
    fields: list[Field] = []
    while k < n and not is_keyword(tokens[k], "END"):
        if tokens[k].text == ";":
            k += 1
            continue
        names = []
        while k < n and (is_name(tokens[k]) or tokens[k].text in (",", "*", "-")):
            if is_name(tokens[k]):
                mark = tokens[k + 1].text if k + 1 < n and tokens[k + 1].text in ("*", "-") else ""
                names.append((tokens[k].text, mark))
            k += 1
        if not (k < n and tokens[k].text == ":"):
            break   # being written
        start = k + 1
        end = _type_end(tokens, start)
        typ = _type_text(tokens, start)
        for name, mark in names:
            fields.append(Field(name, bool(mark), start, "%s%s: %s" % (name, mark, typ)))
        k = end
    return base, fields


@dataclass
class Bound:
    name: str
    exported: bool
    heading: str


def type_bound(tokens: list[Token], receivers: set[str]) -> list[Bound]:
    """The type-bound procedures whose receiver's type is one of
    receivers: their bodies' headings, or else their forward ones."""
    out: dict[str, Bound] = {}
    n = len(tokens)
    for k in range(n):
        if not is_keyword(tokens[k], "PROCEDURE"):
            continue
        j = k + 1
        if j < n and tokens[j].text == "^":
            j += 1
        if not (j < n and tokens[j].text == "("):
            continue
        end = _skip_group(tokens, j)
        receiver = [t.text for t in tokens[j + 1:end - 1] if is_name(t)]
        if not (len(receiver) >= 2 and receiver[-1] in receivers and end < n and is_name(tokens[end])):
            continue
        name = tokens[end]
        exported = end + 1 < n and tokens[end + 1].text in ("*", "-")
        depth = 0
        h = end + 1
        while h < n:
            if tokens[h].text == "(":
                depth += 1
            elif tokens[h].text == ")":
                depth -= 1
            elif depth == 0 and (tokens[h].text == ";" or is_keyword(tokens[h])):
                break
            h += 1
        out.setdefault(name.text, Bound(name.text, exported, _text_of(tokens, k, h)))
    return list(out.values())


def designator(tokens: list[Token]) -> list[tuple] | None:
    """tokens end with the "." of "x.f[i]^.": the designator before it as
    ("name", x), then selectors ("field", f), ("index", how many
    indexes), ("deref",), ("guard", qualifier or None, name). None when
    what is before the "." is not a designator.

    The designator may span lines, but a name never joins a "." at the
    end of the line above it: that is a "." left while editing, and the
    name begins the designator ("SYSTEM.\n  r." is r's)."""
    if not tokens or tokens[-1].text != ".":
        return None
    out: list[tuple] = []
    i = len(tokens) - 2
    while i >= 0:
        t = tokens[i]
        if is_name(t):
            if i >= 1 and tokens[i - 1].text == "." and tokens[i - 1].end_line == t.line:
                out.append(("field", t.text))
                i -= 2
                continue
            out.append(("name", t.text))
            return out[::-1]
        if t.text == "^":
            out.append(("deref",))
            i -= 1
            continue
        if t.text in ("]", ")"):
            opener = "[" if t.text == "]" else "("
            depth = 0
            commas = 0
            j = i
            while j >= 0:
                if tokens[j].text == t.text:
                    depth += 1
                elif tokens[j].text == opener:
                    depth -= 1
                    if depth == 0:
                        break
                elif tokens[j].text == "," and depth == 1:
                    commas += 1
                j -= 1
            if j < 1:
                return None
            if opener == "[":
                out.append(("index", commas + 1))
            else:
                q = qualident(tokens, j + 1)
                if q is None or q[2] != i:
                    return None
                out.append(("guard", q[0], q[1]))
            i = j - 1
            continue
        return None
    return None


def array_dimensions(tokens: list[Token], j: int) -> tuple[int, int] | None:
    """tokens[j] is ARRAY: how many indexes it takes, and the index of its
    element type, after OF."""
    n = len(tokens)
    k = j + 1
    dims = 1
    depth = 0
    while k < n and not (depth == 0 and is_keyword(tokens[k], "OF")):
        if tokens[k].text in ("(", "["):
            depth += 1
        elif tokens[k].text in (")", "]"):
            depth -= 1
        elif tokens[k].text == "," and depth == 0:
            dims += 1
        k += 1
    return (dims, k + 1) if k < n else None
