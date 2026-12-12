"""The members of what is before a ".": the fields and type-bound
procedures of the record a designator's type is, or points to, found by
text (pocls's scanner), for completion. A guess: the text being written
has not been checked, so poc's index does not have it.

A type is found where it is written: in a module's text, the one being
edited or the interface (poc -show-module) of one it imports, each a
Context. Names in it are looked up in that module, qualified ones in the
module its import names.
"""

from __future__ import annotations

import bisect
from dataclasses import dataclass, field
from typing import Callable

from . import oberon

MAX_STEPS = 40  # type names, or base types, followed at once: a cycle ends there


@dataclass
class Context:
    """A module's text, as tokens, and what its names mean."""
    module: str
    tokens: list[oberon.Token]
    imports: dict[str, str]          # alias: module
    own: bool                        # the module being edited: all its fields are visible
    _declared: dict | None = field(default=None, repr=False)

    @classmethod
    def of(cls, module: str, text: str, own: bool) -> "Context":
        tokens = oberon.tokenize(text)
        imports = {imp.alias: imp.module for imp in oberon.parse_header(tokens).imports}
        return cls(module, tokens, imports, own)

    def declared(self) -> dict[str, tuple[str, int]]:
        if self._declared is None:
            self._declared = oberon.declared(self.tokens)
        return self._declared


@dataclass
class Type:
    """A type as written: tokens[start] is its first token, its names
    are those of context."""
    tokens: list[oberon.Token]
    start: int
    context: Context

    def first(self) -> oberon.Token | None:
        return self.tokens[self.start] if self.start < len(self.tokens) else None


@dataclass
class Member:
    name: str
    is_field: bool
    detail: str
    type: Type | None = None


def _is(t: Type | None, word: str) -> bool:
    """Whether t starts with the keyword word."""
    tok = t.first() if t is not None else None
    return tok is not None and oberon.is_keyword(tok, word)


Loader = Callable[[str], "Context | None"]


class Resolver:
    """Follows types through the modules load gives a Context for."""

    def __init__(self, load: Loader):
        self.load = load

    def named(self, context: Context, qualifier: str | None, name: str,
              section: str = "TYPE") -> Type | None:
        """The type of name (a type's definition, or a variable's type)."""
        if qualifier is not None:
            module = context.imports.get(qualifier)
            context = self.load(module) if module else None
            if context is None:
                return None
        found = context.declared().get(name)
        if found is None or found[0] != section:
            return None
        return Type(context.tokens, found[1], context)

    def resolve(self, t: Type | None) -> Type | None:
        """t with its type names followed to a RECORD, POINTER, ARRAY or
        PROCEDURE; None for a predeclared or unknown type."""
        for _ in range(MAX_STEPS):
            if t is None:
                return None
            tok = t.first()
            if tok is None:
                return None
            if oberon.is_keyword(tok):
                return t if tok.text in ("RECORD", "POINTER", "ARRAY", "PROCEDURE") else None
            q = oberon.qualident(t.tokens, t.start)
            if q is None:
                return None
            qualifier, name, _ = q
            if qualifier is not None and qualifier not in t.context.imports:
                return None
            t = self.named(t.context, qualifier, name)
        return None

    def record(self, t: Type | None) -> Type | None:
        """The record t is, or points to."""
        t = self.resolve(t)
        if t is not None and _is(t, "POINTER"):
            t = self.resolve(Type(t.tokens, t.start + 2, t.context))
        if t is not None and _is(t, "RECORD"):
            return t
        return None

    def members(self, record: Type) -> list[Member]:
        """record's fields and type-bound procedures, then its base
        type's, and so on; those of another module only when exported."""
        out: dict[str, Member] = {}
        r: Type | None = record
        for _ in range(MAX_STEPS):
            if r is None:
                break
            ctx = r.context
            base, fields = oberon.record_fields(r.tokens, r.start)
            for f in fields:
                if ctx.own or f.exported:
                    out.setdefault(f.name, Member(f.name, True, f.text,
                                                  Type(r.tokens, f.type_start, ctx)))
            if r.tokens is ctx.tokens:
                for b in oberon.type_bound(ctx.tokens, self._names_of(r)):
                    if ctx.own or b.exported:
                        out.setdefault(b.name, Member(b.name, False, b.heading))
            r = self.record(Type(r.tokens, base, ctx)) if base is not None else None
        return list(out.values())

    def base_names(self, record: Type) -> list[tuple[str, str]]:
        """(module, type name) for each name record's base types go by,
        the nearest first: B, and T too where B = M.T."""
        out: list[tuple[str, str]] = []
        r: Type | None = record
        for _ in range(MAX_STEPS):
            if r is None:
                break
            base, _ = oberon.record_fields(r.tokens, r.start)
            if base is None:
                break
            t: Type | None = Type(r.tokens, base, r.context)
            for _ in range(MAX_STEPS):
                tok = t.first() if t is not None else None
                if tok is None or oberon.is_keyword(tok):
                    break
                q = oberon.qualident(t.tokens, t.start)
                if q is None:
                    break
                module = t.context.imports.get(q[0]) if q[0] is not None else t.context.module
                if module is None:
                    break
                out.append((module, q[1]))
                t = self.named(t.context, q[0], q[1])
            r = self.record(t)
        return out

    @staticmethod
    def _names_of(record: Type) -> set[str]:
        """The type names in record's module that are record, or point
        to it: the receivers' types its procedures are bound to."""
        tokens = record.tokens
        types = {name: start for name, (section, start) in record.context.declared().items()
                 if section == "TYPE" and start < len(tokens)}
        names = set()
        for name, start in types.items():
            if start == record.start:
                names.add(name)
            elif (oberon.is_keyword(tokens[start], "POINTER") and start + 2 == record.start):
                names.add(name)
        for name, start in types.items():
            if (oberon.is_keyword(tokens[start], "POINTER") and start + 3 < len(tokens)
                    and tokens[start + 2].text in names and tokens[start + 3].text == ";"):
                names.add(name)
        return names

    def select(self, t: Type | None, selectors: list[tuple], here: Context) -> Type | None:
        """The type of a designator of type t with selectors applied, in
        the module here (where a type guard's name is looked up)."""
        for sel in selectors:
            if t is None:
                return None
            if sel[0] == "field":
                record = self.record(t)
                if record is None:
                    return None
                member = next((m for m in self.members(record) if m.name == sel[1]), None)
                t = member.type if member is not None and member.is_field else None
            elif sel[0] == "deref":
                t = self.resolve(t)
                if t is None or not _is(t, "POINTER"):
                    return None
                t = Type(t.tokens, t.start + 2, t.context)
            elif sel[0] == "index":
                need = sel[1]
                while need > 0 and t is not None:
                    t = self.resolve(t)
                    if t is not None and _is(t, "POINTER"):
                        t = self.resolve(Type(t.tokens, t.start + 2, t.context))
                    if t is None or not _is(t, "ARRAY"):
                        return None
                    found = oberon.array_dimensions(t.tokens, t.start)
                    if found is None or found[0] > need:
                        return None   # some of its indexes, not all
                    need -= found[0]
                    t = Type(t.tokens, found[1], t.context)
            elif sel[0] == "guard":
                t = self.named(here, sel[1], sel[2])
        return t

    def designator_type(self, found: list[tuple], here: Context, pos: tuple[int, int]) -> Type | None:
        """The type of a designator (oberon.designator's) at pos in here:
        a variable or a parameter in scope there, or an imported module's
        variable (M.v), with its selectors applied."""
        head, selectors = found[0][1], found[1:]
        t = variable_type(here, head, pos)
        if t is None and head in here.imports and selectors and selectors[0][0] == "field":
            t = self.named(here, head, selectors[0][1], "VAR")
            selectors = selectors[1:]
        return self.select(t, selectors, here) if t is not None else None


def variable_type(here: Context, name: str, pos: tuple[int, int]) -> Type | None:
    """The type of the variable or parameter name, in scope at pos: the
    type of a WITH clause that guards it there, else its declared type."""
    k = bisect.bisect_left([(t.line, t.column) for t in here.tokens], pos)
    guard = oberon.with_guard(here.tokens, k, name)
    if guard is not None:
        return Type(here.tokens, guard, here)
    module = oberon.outline(here.tokens)
    if module is None:
        return None
    at = {(t.line, t.column): k for k, t in enumerate(here.tokens)}
    for scope in reversed(oberon.scopes_at(module, pos)):
        sym = next((c for c in scope.children if c.name == name), None)
        if sym is not None:
            if sym.kind != oberon.VARIABLE_KIND or sym.name_start not in at:
                return None
            j = oberon.type_start(here.tokens, at[sym.name_start])
            return Type(here.tokens, j, here) if j is not None else None
        if scope.kind in (oberon.FUNCTION_KIND, oberon.METHOD_KIND):
            for pname, decl in oberon.parameters(scope.detail):
                if pname == name:
                    tokens = oberon.tokenize(decl)
                    colon = next((k for k, t in enumerate(tokens) if t.text == ":"), None)
                    return Type(tokens, colon + 1, here) if colon is not None else None
    return None
