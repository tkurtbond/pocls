"""poc's name index: what `poc -check -index` prints on standard output
(Peaseblossom's doc/reference-guide.md, section 8, "The name index"),
read and tied to the text that was checked.

poc gives each declaration and use as a line and byte column, its name
there or a little after it (a receiver's "(", a WITH guard's WITH, a
field's or a type-bound procedure's "."). The
name itself is the first token so spelt at or after that place, which
this module finds with the scanner. Positions here are pocls's, as in
oberon.py: (line, column), 0-based, the column a count of characters.

An index describes the text it was made from and no other: a caller
uses it only while the document still has that text.
"""

from __future__ import annotations

import bisect
from dataclasses import dataclass, field

from . import oberon, positions

# The formats this pocls reads; 2 says what a type-bound procedure overrides
VERSION_LINES = {"poc-index 1": 1, "poc-index 2": 2}

# How far past poc's position its name may be, in tokens.
_REACH = 40


@dataclass
class Span:
    line: int
    start: int
    end: int

    def contains(self, line: int, column: int) -> bool:
        return self.line == line and self.start <= column <= self.end


@dataclass
class Decl:
    at: tuple[int, int]        # poc's (line, column): the declaration's key, @L:C
    kind: str                  # const type var param proc module field method
    name: str
    mark: str                  # "*" exported, "-" read-only, "." not
    scope: tuple[int, int] | None  # the procedure it is declared in; None: the module
    module: str | None = None  # an import's module
    record: str | None = None  # a field's or method's record, by its path: T, P.base, T.f
    span: Span | None = None
    end: tuple[int, int] | None = None  # pocls's position of the END of a
                                        # procedure, or of the record a type,
                                        # variable or field is declared with
    overrides: tuple[int, int] | None = None  # a method's: the one of a base
                                              # type it overrides, declared here
    overrides_external: str | None = None  # ... declared by an import:
                                           # M.record.name, or "-"


@dataclass
class Use:
    at: tuple[int, int]
    text: str                  # as written: x or M.x; a member's name
    local: tuple[int, int] | None    # the declaration in this module
    external: tuple[str, str] | None  # (module, name) declared by another; a
                                      # member's name is record.name
    span: Span | None = None   # the name (x of M.x)
    qualifier: Span | None = None  # M of M.x

    @property
    def name(self) -> str:
        return self.text.rpartition(".")[2]


# What a name refers to, the same in every module's index: ("ext",
# module, name) for something a module declares at its top level, which
# other modules can name, name being record.name for a member of a record
# with a path (a field or a type-bound procedure); ("local", path, line,
# column) for anything else.
Target = tuple

_TOP_KINDS = ("const", "type", "var", "proc")
_MEMBER_KINDS = ("field", "method")


def _external_name(d: Decl) -> str | None:
    """d's name in an ("ext", ...) target, None if other modules cannot
    name it."""
    if d.scope is not None:
        return None
    if d.kind in _TOP_KINDS:
        return d.name
    if d.kind in _MEMBER_KINDS and d.record is not None:
        return d.record + "." + d.name
    return None


@dataclass
class Index:
    text: str
    module: str | None
    decls: dict[tuple[int, int], Decl] = field(default_factory=dict)
    uses: list[Use] = field(default_factory=list)
    path: str = ""
    errors: bool = False       # poc found errors in the module
    format: int = 1            # poc-index N: 2 says what each method overrides
    module_end: tuple[int, int] | None = None  # the module's END, pocls's position
    _token_list: list[oberon.Token] | None = field(default=None, repr=False, compare=False)
    _starts: list[tuple[int, int]] = field(default_factory=list, repr=False, compare=False)

    def entry_at(self, line: int, column: int) -> Decl | Use | None:
        """The declaration or use whose name is at (line, column); a use's
        qualifier is not its name."""
        for d in self.decls.values():
            if d.span is not None and d.span.contains(line, column):
                return d
        for u in self.uses:
            if u.span is not None and u.span.contains(line, column):
                return u
        return None

    def target(self, entry: Decl | Use) -> Target | None:
        if isinstance(entry, Use):
            if entry.external is not None:
                return ("ext",) + entry.external
            decl = self.decls.get(entry.local) if entry.local else None
            return self.target(decl) if decl is not None else None
        name = _external_name(entry)
        if name is not None and self.module:
            return ("ext", self.module, name)
        return ("local", self.path) + entry.at

    def declaration(self, target: Target) -> Decl | None:
        """target's declaration, when it is in this module."""
        if target[0] == "local":
            return self.decls.get(target[2:]) if target[1] == self.path else None
        if target[1] != self.module:
            return None
        for d in self.decls.values():
            if _external_name(d) == target[2]:
                return d
        return None

    def occurrences(self, target: Target, ends: bool = True) -> list[tuple[Span, bool]]:
        """Each place in this module that names target, with True for its
        declaration, in the order of the text; a procedure's name after
        its END among them when ends."""
        found: list[tuple[Span, bool]] = []
        decl = self.declaration(target)
        if decl is not None and decl.span is not None:
            found.append((decl.span, True))
            after = self.end_name(decl) if ends else None
            if after is not None:
                found.append((after, False))
        for u in self.uses:
            if u.span is not None and self.target(u) == target:
                found.append((u.span, False))
        found.sort(key=lambda f: (f[0].line, f[0].start))
        return found

    def end_name(self, decl: Decl) -> Span | None:
        """The name after a procedure's END, when it is decl's."""
        if decl.kind not in ("proc", "method") or decl.end is None:
            return None
        tokens = self._tokens()
        k = bisect.bisect_left(self._starts, decl.end)
        if (k + 1 < len(tokens) and self._starts[k] == decl.end and oberon.is_keyword(tokens[k], "END")
                and tokens[k + 1].kind == "ident" and tokens[k + 1].text == decl.name):
            t = tokens[k + 1]
            return Span(t.line, t.column, t.end_column)
        return None

    def override_family(self, decl: Decl) -> list[Decl]:
        """The type-bound procedures of this module connected to decl by
        overriding, in either direction, decl among them, in the order of
        the text. Those that override one an import declares are among
        them (overrides_external)."""
        family = {decl.at: decl}
        todo = [decl]
        while todo:
            d = todo.pop()
            linked = [o for o in self.decls.values() if o.kind == "method" and o.overrides == d.at]
            if d.overrides is not None and d.overrides in self.decls:
                linked.append(self.decls[d.overrides])
            for o in linked:
                if o.at not in family:
                    family[o.at] = o
                    todo.append(o)
        return sorted(family.values(), key=lambda d: d.at)

    def is_forward(self, use: Use) -> bool:
        """Whether use is a forward declaration's name: PROCEDURE ^ P, or
        PROCEDURE ^ (r: T) P."""
        decl = self.decls.get(use.local) if use.local else None
        if decl is None or decl.kind not in ("proc", "method") or use.span is None:
            return False
        before = self._token_before(use.span)
        if before == ")":
            before = self._token_before_group(use.span)
        return before == "^"

    def _token_before_group(self, span: Span) -> str | None:
        """The token before the parenthesized group that ends just before
        span."""
        tokens = self._tokens()
        k = bisect.bisect_left(self._starts, (span.line, span.start)) - 1
        depth = 0
        while k >= 0:
            if tokens[k].text == ")":
                depth += 1
            elif tokens[k].text == "(":
                depth -= 1
                if depth == 0:
                    return tokens[k - 1].text if k > 0 else None
            k -= 1
        return None

    def token_at(self, span: Span) -> int | None:
        """The index in tokens() of the token that starts at span."""
        tokens = self._tokens()
        k = bisect.bisect_left(self._starts, (span.line, span.start))
        return k if k < len(tokens) and self._starts[k] == (span.line, span.start) else None

    def tokens(self) -> list[oberon.Token]:
        """The text's tokens."""
        return self._tokens()

    def _token_before(self, span: Span) -> str | None:
        tokens = self._tokens()
        k = bisect.bisect_left(self._starts, (span.line, span.start))
        return tokens[k - 1].text if k > 0 else None

    def _tokens(self) -> list[oberon.Token]:
        if self._token_list is None:
            self._token_list = oberon.tokenize(self.text)
            self._starts = [(t.line, t.column) for t in self._token_list]
        return self._token_list


def parse(output: str, text: str, path: str = "") -> Index | None:
    """The index in poc's standard output, for text; None if it has none
    (a module that did not parse, from a poc before parser recovery)."""
    lines = output.splitlines()
    first = next((i for i, line in enumerate(lines) if line in VERSION_LINES), None)
    if first is None:
        return None
    index = Index(text, oberon.header(text).name, path=path, format=VERSION_LINES[lines[first]])
    ranges: dict[tuple[int, int], tuple[int, int]] = {}
    for line in lines[first + 1:]:
        f = line.split()
        try:
            if f[0] == "decl" and len(f) >= 7:
                at = (int(f[1]), int(f[2]))
                d = Decl(at, f[3], f[4], f[5], _key(f[6]))
                if d.kind == "module" and len(f) >= 8:
                    d.module = f[7]
                if d.kind in _MEMBER_KINDS and len(f) >= 8 and f[7] != "-":
                    d.record = f[7]
                if d.kind == "method" and len(f) >= 10 and f[8] == "overrides":
                    if f[9].startswith("@"):
                        d.overrides = _key(f[9])
                    else:
                        d.overrides_external = f[9]
                index.decls[at] = d
            elif f[0] == "use" and len(f) >= 5:
                target = f[4]
                local = _key(target) if target.startswith("@") else None
                external = None
                if local is None:
                    module, _, name = target.partition(".")
                    external = (module, name)
                index.uses.append(Use((int(f[1]), int(f[2])), f[3], local, external))
            elif f[0] == "range" and len(f) >= 5:
                ranges[(int(f[1]), int(f[2]))] = (int(f[3]), int(f[4]))
        except (ValueError, IndexError):
            continue  # a line this pocls does not know
    _place(index, ranges)
    return index


def _key(word: str) -> tuple[int, int] | None:
    if not word.startswith("@"):
        return None
    line, _, column = word[1:].partition(":")
    return (int(line), int(column))


def _place(index: Index, ranges: dict[tuple[int, int], tuple[int, int]]) -> None:
    """Finds each name's own place in the text."""
    lines = positions.split_lines(index.text)
    tokens = index._tokens()
    starts = index._starts

    def first_token(at: tuple[int, int], name: str) -> int | None:
        line = at[0] - 1
        if not 0 <= line < len(lines):
            return None
        k = bisect.bisect_left(starts, (line, positions.poc_to_char(lines[line], at[1])))
        for j in range(k, min(k + _REACH, len(tokens))):
            if tokens[j].kind == "ident" and tokens[j].text == name:
                return j
        return None

    def span(j: int) -> Span:
        t = tokens[j]
        return Span(t.line, t.column, t.end_column)

    def place(end: tuple[int, int] | None) -> tuple[int, int] | None:
        if end is None or not 0 < end[0] <= len(lines):
            return None
        return (end[0] - 1, positions.poc_to_char(lines[end[0] - 1], end[1]))

    for d in index.decls.values():
        j = first_token(d.at, d.name)
        if j is not None:
            d.span = span(j)
        d.end = place(ranges.get(d.at))
    # the module's range is at its MODULE, which no declaration is
    if tokens and oberon.is_keyword(tokens[0], "MODULE"):
        for at, end in ranges.items():
            if (at not in index.decls and 0 < at[0] <= len(lines) and at[0] - 1 == tokens[0].line
                    and positions.poc_to_char(lines[at[0] - 1], at[1]) == tokens[0].column):
                index.module_end = place(end)
    for u in index.uses:
        qualifier, _, name = u.text.rpartition(".")
        if not qualifier:
            j = first_token(u.at, name)
            if j is not None:
                u.span = span(j)
            continue
        j = first_token(u.at, qualifier)
        if (j is not None and j + 2 < len(tokens) and tokens[j + 1].text == "."
                and tokens[j + 2].text == name):
            u.qualifier = span(j)
            u.span = span(j + 2)
