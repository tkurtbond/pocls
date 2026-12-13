"""The language server: LSP requests and notifications, answered from
poc (diagnostics, the interfaces of imported modules, and, from a poc
that writes one, the name index: what each name refers to) and from the
scanner in oberon.py (outline, the word at a position, and what a name
refers to when there is no index made from the text as it is)."""

from __future__ import annotations

import json
import os
import re
import sys
import time
import traceback
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import unquote, urlparse

from . import __version__, members, oberon, poc, positions
from . import index as name_index
from .rpc import Connection

METHOD_NOT_FOUND = -32601
INTERNAL_ERROR = -32603
SERVER_NOT_INITIALIZED = -32002
INVALID_REQUEST = -32600
REQUEST_FAILED = -32803


class RequestFailed(Exception):
    """A request that cannot be done, for the reason given (the client
    shows it)."""


# Names poc declares itself (SymbolTable): the universe's, by what they
# are, and SYSTEM's.
UNIVERSE_TYPES = frozenset("""
    BOOLEAN CHAR SHORTINT INTEGER LONGINT HUGEINT SHORTCARD CARDINAL LONGCARD
    HUGECARD REAL LONGREAL SET
""".split())
UNIVERSE_CONSTANTS = frozenset(("TRUE", "FALSE"))
UNIVERSE_PROCEDURES = frozenset("""
    ABS ASH CAP CHR ENTIER LEN LONG MAX MIN ODD ORD SHORT SIZE COPY DEC EXCL
    HALT INC INCL NEW ASSERT VAL
""".split())
SYSTEM_TYPES = frozenset("""
    ADDRESS BYTE PTR INT8 INT16 INT32 INT64 CARD8 CARD16 CARD32 CARD64 CARD
    SET32 SET64
""".split())
SYSTEM_PROCEDURES = frozenset("ADR GET PUT VAL MOVE BIT LSH ROT NEW".split())
# A rename never makes one of them.
PREDECLARED = (UNIVERSE_TYPES | UNIVERSE_CONSTANTS | UNIVERSE_PROCEDURES
               | SYSTEM_TYPES | SYSTEM_PROCEDURES | {"SYSTEM"})
# The predeclared procedures' headings, for signature help, the forms of
# one with optional parameters in order (the Oberon-2 report's 10.3 as poc
# 0.19.0 has it: what its messages say each takes, and the types of its
# results); the parameters' types are said in words.
PREDECLARED_HEADINGS = {
    "ABS": ["PROCEDURE ABS(x: numeric type): type of x"],
    "ASH": ["PROCEDURE ASH(x, n: integer type): LONGINT or the type of x, if wider or unsigned"],
    "CAP": ["PROCEDURE CAP(x: CHAR): CHAR"],
    "CHR": ["PROCEDURE CHR(x: integer type): CHAR"],
    "ENTIER": ["PROCEDURE ENTIER(x: real type): LONGINT"],
    "LEN": ["PROCEDURE LEN(v: array): LONGINT",
            "PROCEDURE LEN(v: array; n: integer constant): LONGINT"],
    "LONG": ["PROCEDURE LONG(x: SHORTINT, INTEGER, REAL, HUGEINT or SYSTEM.INTn): a larger type"],
    "MAX": ["PROCEDURE MAX(T: basic type or SET): T or INTEGER"],
    "MIN": ["PROCEDURE MIN(T: basic type or SET): T or INTEGER"],
    "ODD": ["PROCEDURE ODD(x: integer type): BOOLEAN"],
    "ORD": ["PROCEDURE ORD(x: CHAR or set type): INTEGER, HUGEINT for a SET64"],
    "SHORT": ["PROCEDURE SHORT(x: LONGINT, INTEGER, LONGREAL, HUGEINT or SYSTEM.INTn): a smaller type"],
    "SIZE": ["PROCEDURE SIZE(T: any type): INTEGER"],
    "VAL": ["PROCEDURE VAL(T: integer type; x: integer type): T"],
    "ASSERT": ["PROCEDURE ASSERT(x: BOOLEAN)",
               "PROCEDURE ASSERT(x: BOOLEAN; n: integer constant)"],
    "COPY": ["PROCEDURE COPY(x: character array or string; VAR v: character array)"],
    "DEC": ["PROCEDURE DEC(VAR v: integer type)",
            "PROCEDURE DEC(VAR v: integer type; n: integer type)"],
    "EXCL": ["PROCEDURE EXCL(VAR v: SET; x: integer type)"],
    "HALT": ["PROCEDURE HALT(n: integer constant)"],
    "INC": ["PROCEDURE INC(VAR v: integer type)",
            "PROCEDURE INC(VAR v: integer type; n: integer type)"],
    "INCL": ["PROCEDURE INCL(VAR v: SET; x: integer type)"],
    "NEW": ["PROCEDURE NEW(VAR v: pointer type)",
            "PROCEDURE NEW(VAR v: pointer to open array; n0, n1: integer type)"],
}
SYSTEM_HEADINGS = {
    "ADR": ["PROCEDURE ADR(v: any variable): ADDRESS"],
    "BIT": ["PROCEDURE BIT(a: ADDRESS; n: integer type): BOOLEAN"],
    "GET": ["PROCEDURE GET(a: ADDRESS; VAR v: basic, pointer or procedure type)"],
    "PUT": ["PROCEDURE PUT(a: ADDRESS; x: basic, pointer or procedure type)"],
    "LSH": ["PROCEDURE LSH(x: integer type or SET; n: integer type): type of x"],
    "ROT": ["PROCEDURE ROT(x: integer type or SET; n: integer type): type of x"],
    "MOVE": ["PROCEDURE MOVE(a0, a1: ADDRESS; n: integer type)"],
    "NEW": ["PROCEDURE NEW(VAR v: pointer type; n: integer type)"],
    "VAL": ["PROCEDURE VAL(T: any type; x: any expression): T"],
}
_IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")

_QUALIFIED_REST = re.compile(r"\s*\.\s*[A-Za-z_][A-Za-z0-9_]*")

SEVERITY = {"error": 1, "warning": 2, "note": 3}

# How long past the pause checks wait for the client to stop sending (s).
MAX_DELAY = 2.0

# The command that renames a name in every module of the project that
# names it (workspace/executeCommand): ordinary rename stays in one module.
RENAME_ACROSS = "pocls.renameAcrossProject"
_RENAME_ANNOTATION = "pocls.renameAcrossProject"


def uri_to_path(uri: str) -> str | None:
    parsed = urlparse(uri)
    if parsed.scheme != "file":
        return None
    return os.path.abspath(unquote(parsed.path))


def path_to_uri(path: str) -> str:
    return Path(path).as_uri()


def file_watchers(import_path: list[str], folders: list[str], relative: bool) -> list[dict]:
    """The watchers of the project's sources: those in the workspace,
    and, if the client takes relative patterns, those in each directory
    of the import path outside its folders (that exists)."""
    pattern = "*.{%s}" % ",".join(s.lstrip(".") for s in poc.SOURCE_SUFFIXES)
    watchers: list[dict] = [{"globPattern": "**/" + pattern}]
    if relative:
        for d in import_path:
            if os.path.isdir(d) and not any(_within(d, f) for f in folders):
                watchers.append({"globPattern": {"baseUri": path_to_uri(d), "pattern": pattern}})
    return watchers


def _inner_declarations(index: name_index.Index, module: str):
    """(declaration, symbol kind, container name) for each field in index,
    and each procedure, constant and type declared in a procedure; the
    container is the module, then each procedure and record it is in, by
    the name of the procedure, or of the type, variable or field declared
    with the record (as the index gives where they end)."""
    around = sorted(((d.span.line, d.span.start), d.end, d.name) for d in index.decls.values()
                    if d.span is not None and d.end is not None)
    for d in index.decls.values():
        if d.span is None:
            continue
        if d.kind == "field":
            kind = _FIELD_KIND
        elif d.scope is not None and d.kind in _INNER_KINDS:
            kind = _INNER_KINDS[d.kind]
            if d.kind == "type" and d.end is not None:
                kind = oberon.STRUCT_KIND   # a record type
        else:
            continue
        at = (d.span.line, d.span.start)
        yield d, kind, ".".join([module] + [name for start, end, name in around if start < at < end])


def _inner_symbols(symbol: oberon.Symbol, container: str):
    """(symbol, container name) for each field under symbol in the
    scanner's outline, and each procedure, constant and type declared in
    a procedure there: what _inner_declarations gives from an index, for
    a text that has none. The container is the module, then each
    procedure and record holder the symbol is in, as there."""
    for c in symbol.children:
        if c.kind == oberon.FIELD_KIND or (c.kind != oberon.VARIABLE_KIND and symbol.kind in _PROCEDURE_KINDS):
            yield c, container
        yield from _inner_symbols(c, container + "." + c.name)


_PROCEDURE_KINDS = (oberon.FUNCTION_KIND, oberon.METHOD_KIND)
_FIELD_KIND = oberon.FIELD_KIND


def _add_fields(module: oberon.Symbol, index: name_index.Index) -> None:
    """Put the fields index declares into the outline module, each under
    the symbol of the type, variable or field whose record has it (where
    the index says the record ends), with its type as written; a field
    whose record has no symbol (a record of a pointer type's, a
    parameter's) is left out."""
    by_place: dict[tuple[int, int], oberon.Symbol] = {}

    def collect(s: oberon.Symbol) -> None:
        by_place[s.name_start] = s
        for c in s.children:
            collect(c)

    collect(module)
    around = [((d.span.line, d.span.start), d.end) for d in index.decls.values()
              if d.span is not None and d.end is not None]
    tokens = index.tokens()
    fields = sorted((d for d in index.decls.values() if d.kind == "field" and d.span is not None),
                    key=lambda d: (d.span.line, d.span.start))
    for d in fields:
        at = (d.span.line, d.span.start)
        holders = [start for start, end in around if start < at < end]
        if not holders:
            continue
        parent = by_place.get(max(holders))
        if parent is None:
            continue
        k = index.token_at(d.span)
        decl = oberon.declaration_text(tokens, k, "field") if k is not None else None
        detail = decl.partition(": ")[2] if decl else ""
        field = oberon.Symbol(d.name, _FIELD_KIND, detail, at, (d.span.line, d.span.end),
                              at, (d.span.line, d.span.end), exported=d.mark in ("*", "-"),
                              mark=d.mark if d.mark in ("*", "-") else "")
        parent.children.append(field)   # the fields in order: no sort
        by_place[at] = field
_INNER_KINDS = {"proc": oberon.FUNCTION_KIND, "const": oberon.CONSTANT_KIND, "type": oberon.CLASS_KIND}


def _within(path: str, root: str) -> bool:
    """Whether path is root or a directory under it."""
    path, root = os.path.abspath(path), os.path.abspath(root)
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


@dataclass
class Document:
    uri: str
    path: str
    text: str
    version: int = 0

    def lines(self) -> list[str]:
        return positions.split_lines(self.text)


class Server:
    def __init__(self, conn: Connection, log=None):
        self.conn = conn
        self.log_file = log
        self.documents: dict[str, Document] = {}  # by URI
        self.encoding = "utf-16"
        self.root: str | None = None      # the first workspace folder
        self.folders: list[str] = []      # the workspace folders (E4)
        self.init_options: dict = {}
        self.client_settings: dict = {}
        self.settings = poc.Settings()
        self.debounce = 0.3
        self.cache_root = ""
        self.project: poc.Project | None = None
        self.initialized = False
        self.shutdown_requested = False
        self.pending: list[str] = []   # URIs to check, in order
        self.deadline: float | None = None
        self.published: set[str] = set()
        self.warned: set[str] = set()
        self.client_capabilities: dict = {}
        self.requests_sent = 0
        # by path: (text, its index, symbols, the file's stamp if read)
        self.outlines: dict[str, tuple] = {}
        # indexing the project's modules that are not open while idle, so
        # that references across them do not wait for it
        self.background_index = True
        self.warm_needed = False         # the project's modules to be listed again
        self.warm_queue: list[str] = []  # those still to index
        self.watching: list | None = None  # the file watchers registered with the client

    # -- output

    def log(self, message: str) -> None:
        if self.log_file is not None:
            self.log_file.write("%s %s\n" % (time.strftime("%H:%M:%S"), message))
            self.log_file.flush()

    def send(self, message: dict) -> None:
        message["jsonrpc"] = "2.0"
        self.conn.write_message(message)

    def notify(self, method: str, params) -> None:
        self.send({"method": method, "params": params})

    def request(self, method: str, params) -> None:
        """Sends a request to the client; its answer is only logged."""
        self.requests_sent += 1
        self.send({"id": "pocls-%d" % self.requests_sent, "method": method, "params": params})

    def show(self, message: str, kind: int = 1) -> None:
        """Tells the user once (kind 1 error, 2 warning, 3 info)."""
        if message not in self.warned:
            self.warned.add(message)
            self.notify("window/showMessage", {"type": kind, "message": "pocls: " + message})
        self.log(message)

    # -- the loop

    def run(self) -> int:
        while True:
            timeout = None
            if self.deadline is not None:
                timeout = max(0.0, self.deadline - time.monotonic())
            elif self._warming():
                timeout = 0.0   # a message first, if one is waiting
            try:
                message = self.conn.read_message(timeout)
            except EOFError:
                return 0 if self.shutdown_requested else 1
            if message is not None:
                if message.get("method") == "exit":
                    return 0 if self.shutdown_requested else 1
                self.dispatch(message)
                # Check only once no message is waiting, so a burst (an
                # editor opening many files) gets one round of checks; but
                # not later than MAX_DELAY after the deadline, should the
                # client never pause.
                if self.deadline is None or time.monotonic() < self.deadline + MAX_DELAY:
                    continue
            if self.deadline is not None and time.monotonic() >= self.deadline:
                self.run_checks()
            elif self.deadline is None and self._warming():
                self.warm_step()

    def dispatch(self, message: dict) -> None:
        method = message.get("method")
        is_request = "id" in message
        if method is None:  # an answer to a request of ours
            result = message.get("result")
            if "error" in message or (isinstance(result, dict) and result.get("applied") is False):
                self.log("request %s: %s" % (message.get("id"), message.get("error") or result))
            return
        handler = getattr(self, "on_" + method.replace("/", "_").replace("$", "S"), None)
        params = message.get("params") or {}
        if is_request and not self.initialized and method != "initialize":
            self.send({"id": message["id"], "error": {"code": SERVER_NOT_INITIALIZED,
                                                      "message": "not initialized"}})
            return
        if is_request and self.shutdown_requested:
            self.send({"id": message["id"], "error": {"code": INVALID_REQUEST,
                                                      "message": "shut down"}})
            return
        if handler is None:
            if is_request:
                self.send({"id": message["id"], "error": {"code": METHOD_NOT_FOUND,
                                                          "message": "no " + method}})
            return
        try:
            result = handler(params)
        except RequestFailed as e:
            if is_request:
                self.send({"id": message["id"], "error": {"code": REQUEST_FAILED,
                                                          "message": str(e)}})
            return
        except Exception as e:  # keep serving
            self.log(traceback.format_exc())
            if is_request:
                self.send({"id": message["id"], "error": {"code": INTERNAL_ERROR,
                                                          "message": str(e)}})
            return
        if is_request:
            self.send({"id": message["id"], "result": result})

    # -- settings

    def _apply_settings(self) -> bool:
        """Reads the settings again; True if they changed."""
        merged: dict = {}
        if self.root is not None:
            config = os.path.join(self.root, ".pocls.json")
            try:
                with open(config, encoding="utf-8") as f:
                    merged.update(json.load(f))
            except FileNotFoundError:
                pass
            except (OSError, ValueError) as e:
                self.show("cannot read %s: %s" % (config, e), 2)
        merged.update(self.init_options)
        merged.update(self.client_settings)

        base = self.root or os.getcwd()

        def absolute(p: str) -> str:
            return os.path.normpath(os.path.join(base, os.path.expanduser(p)))

        s = poc.Settings()
        s.poc = merged.get("poc") or "poc"
        s.import_path = [absolute(d) for d in merged.get("importPath") or []]
        # each workspace folder is a root of the import path, after
        # importPath, so its modules can import each other's (E4)
        s.import_path += [f for f in self.folders if f not in s.import_path]
        s.workspace = ([self.root] if self.root else []) + [f for f in self.folders if f != self.root]
        s.arguments = [str(a) for a in merged.get("arguments") or []]
        for i in range(1, len(s.arguments)):  # poc runs in other directories
            if s.arguments[i - 1] in ("-library-path", "-import-path"):
                s.arguments[i] = absolute(s.arguments[i])
        s.strict = bool(merged.get("strict")) or "-strict" in s.arguments
        s.arguments = [a for a in s.arguments if a != "-strict"]
        s.timeout = float(merged.get("timeout") or 60)
        self.debounce = float(merged.get("debounceMs", 300)) / 1000.0
        self.background_index = bool(merged.get("indexInBackground", True))
        self.warm_needed = True
        cache = merged.get("cacheDir")
        if cache:
            cache_root = absolute(cache)
        else:
            xdg = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
            cache_root = os.path.join(xdg, "pocls")
        if self.project is not None and s == self.settings and cache_root == self.cache_root:
            return False  # as before: keep what is cached
        self.settings = s
        if self.project is None or cache_root != self.cache_root or self.project.root != self.root:
            if self.project is not None:
                self.project.close()
            self.cache_root = cache_root
            self.project = poc.Project(self.root, cache_root, s)
        else:
            self.project.reconfigure(s)
        for doc in self.documents.values():
            self.project.open_texts[doc.path] = doc.text
        self.log("settings: poc=%s import_path=%s arguments=%s strict=%s cache=%s"
                 % (s.poc, s.import_path, s.arguments, s.strict, self.project.base))
        if self.project.own_libraries:  # E5
            self.log("libraries from source: %s" % ", ".join(self.project.own_libraries))
        return True

    # -- lifecycle

    def on_initialize(self, params: dict) -> dict:
        self.client_capabilities = params.get("capabilities") or {}
        offered = (self.client_capabilities.get("general") or {}).get("positionEncodings") or []
        self.encoding = "utf-8" if "utf-8" in offered else "utf-16"
        root_uri = params.get("rootUri")
        folders = [f.get("uri") for f in params.get("workspaceFolders") or []
                   if isinstance(f, dict)]
        self.folders = [p for p in map(uri_to_path, filter(None, folders)) if p]
        if not root_uri and self.folders:
            self.root = self.folders[0]
        elif root_uri:
            self.root = uri_to_path(root_uri)
        elif params.get("rootPath"):
            self.root = os.path.abspath(params["rootPath"])
        if self.root and self.root not in self.folders:
            self.folders.insert(0, self.root)
        options = params.get("initializationOptions") or {}
        self.init_options = options.get("pocls", options) if isinstance(options, dict) else {}
        self._apply_settings()
        self.initialized = True
        return {
            "capabilities": {
                "positionEncoding": self.encoding,
                "textDocumentSync": {"openClose": True, "change": 1,
                                     "save": {"includeText": False}},
                "hoverProvider": True,
                "definitionProvider": True,
                "documentSymbolProvider": True,
                "workspaceSymbolProvider": True,
                "completionProvider": {"triggerCharacters": ["."]},
                "signatureHelpProvider": {"triggerCharacters": ["(", ","],
                                          "retriggerCharacters": [")"]},
                "referencesProvider": True,
                "documentHighlightProvider": True,
                "renameProvider": {"prepareProvider": True},
                "executeCommandProvider": {"commands": [RENAME_ACROSS]},
                "workspace": {"workspaceFolders": {"supported": True,
                                                   "changeNotifications": True}},
            },
            "serverInfo": {"name": "pocls", "version": __version__},
        }

    def on_initialized(self, params: dict) -> None:
        self._watch()

    def _watch(self) -> None:
        """Asks the client to tell of the project's sources changed on disk
        (workspace/didChangeWatchedFiles), if it can be asked: those in the
        workspace, and with relative patterns those on the import path."""
        watched = ((self.client_capabilities.get("workspace") or {})
                   .get("didChangeWatchedFiles") or {})
        if not watched.get("dynamicRegistration") or self.project is None:
            return
        watchers = file_watchers(self.project.env_import_path() + self.project.settings.import_path,
                                 self.folders, bool(watched.get("relativePatternSupport")))
        if watchers == self.watching:
            return
        if self.watching is not None:
            self.request("client/unregisterCapability", {"unregisterations": [
                {"id": "pocls-watch", "method": "workspace/didChangeWatchedFiles"}]})
        self.request("client/registerCapability", {"registrations": [
            {"id": "pocls-watch", "method": "workspace/didChangeWatchedFiles",
             "registerOptions": {"watchers": watchers}}]})
        self.watching = watchers

    def on_workspace_didChangeWatchedFiles(self, params: dict) -> None:
        """A source changed on disk: one that is not open is indexed again
        while idle, and the open modules are checked again, as they may
        import it."""
        changed = False
        for change in params.get("changes") or []:
            path = uri_to_path(change.get("uri", ""))
            if path is None or not path.endswith(poc.SOURCE_SUFFIXES) or path in self.project.open_texts:
                continue   # an open module's text is the editor's
            self.project.indexes.pop(path, None)   # never of the new text (or none): memory
            changed = True
        if changed:
            self.warm_needed = True
            self.schedule(None)

    def on_shutdown(self, params) -> None:
        self.shutdown_requested = True
        if self.project is not None:
            self.project.close()
        return None

    def on_workspace_didChangeConfiguration(self, params: dict) -> None:
        settings = params.get("settings")
        if isinstance(settings, dict):
            self.client_settings = settings.get("pocls", {}) or {}
            if self._apply_settings():
                self.schedule(None)
                self._watch()   # the import path, maybe another

    def on_workspace_didChangeWorkspaceFolders(self, params: dict) -> None:
        """Folders added and removed: the root is the first left (E4)."""
        event = params.get("event") or {}
        removed = {uri_to_path(f.get("uri") or "") for f in event.get("removed") or []}
        folders = [f for f in self.folders if f not in removed]
        for f in event.get("added") or []:
            path = uri_to_path(f.get("uri") or "")
            if path and path not in folders:
                folders.append(path)
        self.folders = folders
        self.root = folders[0] if folders else None
        if self._apply_settings():
            self.schedule(None)
            self._watch()

    # -- documents

    def on_textDocument_didOpen(self, params: dict) -> None:
        item = params["textDocument"]
        path = uri_to_path(item["uri"])
        if path is None:
            return
        doc = Document(item["uri"], path, item.get("text", ""), item.get("version", 0))
        same = self._same_as_file(path, doc.text)
        self.documents[doc.uri] = doc
        self.project.open_texts[path] = doc.text
        self.project.forget_check(path)  # its messages were taken away at its close
        self.warm_needed = True          # its directory's modules, maybe new
        # The other open modules saw the file; if the editor's text is the
        # same, opening it changes nothing for them. (Unless another source
        # of the module comes before it on their search path: Project.locate
        # takes an open source first. Then they see it at their next check.)
        self.schedule(doc.uri, at_once=True, only=same)

    def on_textDocument_didChange(self, params: dict) -> None:
        doc = self.documents.get(params["textDocument"]["uri"])
        if doc is None:
            return
        changes = params.get("contentChanges") or []
        if not changes:
            return
        doc.text = changes[-1]["text"]  # the sync is Full
        doc.version = params["textDocument"].get("version", doc.version)
        self.project.open_texts[doc.path] = doc.text
        self.schedule(doc.uri)

    def on_textDocument_didSave(self, params: dict) -> None:
        uri = params["textDocument"]["uri"]
        if uri in self.documents:
            self.schedule(uri, at_once=True)

    def on_textDocument_didClose(self, params: dict) -> None:
        uri = params["textDocument"]["uri"]
        doc = self.documents.pop(uri, None)
        if doc is None:
            return
        self.project.open_texts.pop(doc.path, None)
        self.project.indexes.pop(doc.path, None)
        if uri in self.pending:
            self.pending.remove(uri)
        self.publish(uri, [])
        self.warm_needed = True   # its file, now the project's text
        if not self._same_as_file(doc.path, doc.text):
            self.schedule(None)  # the others see the file again, not the editor's text

    @staticmethod
    def _same_as_file(path: str, text: str) -> bool:
        try:
            with open(path, "rb") as f:
                return positions.decode(f.read()) == text
        except OSError:
            return False

    # -- checking

    def schedule(self, uri: str | None, at_once: bool = False, only: bool = False) -> None:
        """Checks every open document soon, uri first; only: just uri, and
        what was already waiting."""
        order = [uri] if uri in self.documents else []
        order += [u for u in self.pending if u not in order]
        if not only:
            order += [u for u in self.documents if u not in order]
        self.pending = order
        self.deadline = time.monotonic() + (0.0 if at_once else self.debounce)

    def _warming(self) -> bool:
        """Whether there is indexing to do while idle."""
        return (self.background_index and self.initialized and not self.shutdown_requested
                and self.project is not None and self.project.has_index
                and (self.warm_needed or bool(self.warm_queue)))

    def warm_step(self) -> None:
        """One step of indexing while idle: listing the project's modules
        not open whose index is not of their text, or indexing one of
        them, one check; a message is read between steps."""
        if self.warm_needed:
            self.warm_needed = False
            queue = []
            for path in self.project.sources():
                if path in self.project.open_texts:
                    continue   # checked as the documents are, even with no index
                text = self.project.text_of(path)
                if text is not None and self.project.index_of(path, text) is None:
                    queue.append(path)
            self.warm_queue = queue
            if queue:
                self.log("indexing %d module(s) while idle" % len(queue))
            return
        # A module opened since was taken off: opening one lists them again.
        path = self.warm_queue.pop(0)
        started = time.monotonic()
        try:
            found = self.project.index_for(path)
        except Exception:
            self.log(traceback.format_exc())
            return
        self.log("indexed %s while idle in %.2f s%s" % (
            path, time.monotonic() - started, "" if found is not None else " (no index)"))

    def run_checks(self) -> None:
        self.deadline = None
        pending, self.pending = self.pending, []
        for i, uri in enumerate(pending):
            doc = self.documents.get(uri)
            if doc is None:
                continue
            if not self.check_document(doc):
                # stopped by a message (E6): it is handled first, and the
                # checks left are done after it, as it schedules them
                self.pending = pending[i:] + [u for u in self.pending if u not in pending[i:]]
                self.deadline = time.monotonic()
                return

    # Messages that make a check useless (E6): an edit of the module
    # checked or of one it imports, or its opening or closing, which may
    # change the text poc reads (_makes_useless); or one that checks
    # every module again or ends the server.
    _ALL_AGAIN = ("workspace/didChangeConfiguration", "workspace/didChangeWorkspaceFolders",
                  "shutdown", "exit")

    def _makes_useless(self, message: dict, doc: Document, reads: list) -> bool:
        method = message.get("method")
        if method in self._ALL_AGAIN:
            return True
        params = message.get("params") or {}
        if method in ("textDocument/didOpen", "textDocument/didChange", "textDocument/didClose"):
            uris = [(params.get("textDocument") or {}).get("uri")]
        elif method == "workspace/didChangeWatchedFiles":
            uris = [c.get("uri") for c in params.get("changes") or [] if isinstance(c, dict)]
        else:
            return False
        for uri in uris:
            if uri == doc.uri:
                return True
            path = uri_to_path(uri) if isinstance(uri, str) else None
            if path is None:
                continue
            if not reads:
                reads.append(self.project.imported_sources(doc.path))
            if path in reads[0]:
                return True
        return False

    def check_document(self, doc: Document) -> bool:
        """Checks doc and publishes its messages; False if a message that
        came in meanwhile made the check useless, and it was stopped."""
        if doc.text.startswith(poc.INTERFACE_MARK):
            return True  # a module's interface written by pocls: nothing to check
        started = time.monotonic()
        reads: list = []   # the imported sources, worked out when first needed
        self.project.cancel = lambda: any(self._makes_useless(m, doc, reads) for m in self.conn.poll())
        self.project.cancel_fd = self.conn.rfd
        try:
            result = self.project.check(doc.path)
        finally:
            self.project.cancel = self.project.cancel_fd = None
        if result.cancelled:
            self.log("cancelled %s after %.2f s" % (doc.path, time.monotonic() - started))
            return False
        self.log("%s %s in %.2f s (interfaces: %s)" % (
            "unchanged" if result.unchanged else "checked",
            doc.path, time.monotonic() - started,
            ", ".join(os.path.basename(p) for p in result.emitted) or "none"))
        if result.failure:
            self.show(result.failure)
            return True
        mine: list[dict] = []
        for path, diags in result.diagnostics.items():
            if result.unchanged and path == doc.path:
                continue
            target_is_known = os.path.isfile(path) or path in self.project.open_texts
            if path == doc.path:
                mine += [self.to_lsp(d, doc.path) for d in diags]
            elif path in self.project.open_texts:
                pass  # its own check publishes its messages
            elif target_is_known:
                uri = self.uri_of(path)
                self.publish(uri, [self.to_lsp(d, path) for d in diags])
            else:
                mine += [self.misplaced(d, doc) for d in diags]
        if not result.unchanged:  # else what was published stands
            self.publish(doc.uri, mine)
        return True

    def uri_of(self, path: str) -> str:
        for doc in self.documents.values():
            if doc.path == path:
                return doc.uri
        return path_to_uri(path)

    def publish(self, uri: str, diagnostics: list[dict]) -> None:
        if not diagnostics and uri not in self.published:
            return
        if diagnostics:
            self.published.add(uri)
        else:
            self.published.discard(uri)
        params = {"uri": uri, "diagnostics": diagnostics}
        doc = self.documents.get(uri)
        if doc is not None:
            params["version"] = doc.version
        self.notify("textDocument/publishDiagnostics", params)

    # -- positions

    def lines_of(self, path: str) -> list[str]:
        text = self.project.text_of(path)
        return positions.split_lines(text) if text is not None else []

    def client_position(self, lines: list[str], line: int, char: int) -> dict:
        text = lines[line] if 0 <= line < len(lines) else ""
        return {"line": line, "character": positions.char_to_client(text, char, self.encoding)}

    def client_range(self, lines: list[str], start: tuple[int, int], end: tuple[int, int]) -> dict:
        return {"start": self.client_position(lines, *start),
                "end": self.client_position(lines, *end)}

    def poc_range(self, lines: list[str], line: int, column: int) -> dict:
        """The range of the word poc's 1-based line and byte column are at."""
        ln = max(0, line - 1)
        if ln >= len(lines):
            ln = max(0, len(lines) - 1)
        text = lines[ln] if lines else ""
        char = positions.poc_to_char(text, column) if column > 0 else 0
        end = char + 1
        word = oberon.word_at(text, char)
        if word is not None and word.start <= char < word.end:
            end = word.end
            if word.on_qualifier:  # M.x as a whole
                m = _QUALIFIED_REST.match(text, end)
                end = m.end() if m else end
        end = min(end, len(text))
        if end <= char:
            end = char
        return self.client_range(lines, (ln, char), (ln, end))

    def to_lsp(self, d: poc.Diagnostic, path: str) -> dict:
        lines = self.lines_of(path)
        result = {"range": self.poc_range(lines, d.line, d.column),
                  "severity": SEVERITY.get(d.severity, 1),
                  "source": "poc", "message": d.message}
        related = []
        for note in d.notes:
            note_lines = self.lines_of(note.file) if note.file != path else lines
            if note.line > 0 and note_lines:
                related.append({"location": {"uri": self.uri_of(note.file),
                                             "range": self.poc_range(note_lines, note.line, note.column)},
                                "message": note.message})
            else:
                result["message"] += "\n" + note.message
        if related:
            result["relatedInformation"] = related
        return result

    def misplaced(self, d: poc.Diagnostic, doc: Document) -> dict:
        """A message about a file the client cannot show: put on the IMPORT
        it is about, if one is named in it, else at the start."""
        lines = doc.lines()
        header = oberon.header(doc.text)
        rng = self.client_range(lines, (0, 0), (0, 0))
        text = " ".join([d.file, d.message] + [n.message for n in d.notes])
        for imp in header.imports:
            if imp.module in text:
                t = imp.alias_token
                rng = self.client_range(lines, (t.line, t.column), (t.line, t.end_column))
                break
        message = "%s: %s" % (os.path.basename(d.file), d.message)
        for note in d.notes:
            message += "\n" + note.message
        return {"range": rng, "severity": SEVERITY.get(d.severity, 1),
                "source": "poc", "message": message}

    # -- what is at a position

    def _word(self, params: dict):
        doc = self.documents.get(params["textDocument"]["uri"])
        if doc is None:
            return None, None, None
        lines = doc.lines()
        line = params["position"]["line"]
        if not 0 <= line < len(lines):
            return doc, None, lines
        char = positions.client_to_char(lines[line], params["position"]["character"], self.encoding)
        return doc, oberon.word_at(lines[line], char), lines

    def _imports(self, doc: Document) -> dict[str, oberon.Import]:
        return {imp.alias: imp for imp in oberon.header(doc.text).imports}

    def _import_at(self, doc: Document, line: int, word: oberon.Word) -> oberon.Import | None:
        """The import whose alias or module name (in "a := M", M too) the
        word at line is, in the IMPORT list itself."""
        for imp in oberon.header(doc.text).imports:
            for t in (imp.alias_token, imp.module_token):
                if t.line == line and t.column == word.start:
                    return imp
        return None

    def _module_source(self, module: str, doc: Document) -> str | None:
        return self.project.source_of(module, doc.path)

    def _outline_of(self, path: str) -> oberon.Symbol | None:
        text = self.project.text_of(path)
        return oberon.outline(oberon.tokenize(text)) if text is not None else None

    def on_textDocument_hover(self, params: dict) -> dict | None:
        doc, word, lines = self._word(params)
        if word is None:
            return None
        found = self._entry(doc, params)
        if found is not None:
            index, entry = found
            target = index.target(entry)
            decl = index.declaration(target) if target is not None else None
            text = None
            if decl is not None and decl.span is not None:
                text = self._describe_decl(index, decl)
                if text is None:
                    sym = self._symbol_named_at(doc.text, decl.span)
                    text = self._describe(sym) if sym is not None else None
            elif target is not None and target[0] == "ext" and decl is None:
                text = self._external_hover(target[1], target[2], doc)
            if text is not None:
                span = entry.span
                rng = self.client_range(lines, (span.line, span.start), (span.line, span.end))
                return self._hover(text, rng)
        imports = self._imports(doc)
        line = params["position"]["line"]
        rng = self.client_range(lines, (line, word.start), (line, word.end))
        imp = self._import_at(doc, line, word) if word.qualifier is None else None
        if imp is not None:
            return self._module_hover(imp.module, doc, rng)
        if word.on_qualifier or (word.qualifier is None and word.name in imports):
            alias = word.name if not word.on_qualifier else word.qualifier
            if alias in imports:
                return self._module_hover(imports[alias].module, doc, rng)
            if word.on_qualifier:
                word = oberon.Word(None, word.qualifier, word.start, word.end)
        if word.qualifier is not None and word.qualifier in imports:
            module = imports[word.qualifier].module
            shown = self.project.show_module(module, doc.path)
            decl = poc.declaration_in_interface(shown, word.name) if shown else None
            if decl is None:
                source = self._module_source(module, doc)
                sym = oberon.find_top_level(self._outline_of(source), word.name) if source else None
                decl = self._describe(sym) if sym else None
            return self._hover("%s\n(* %s *)" % (decl, module), rng) if decl else None
        if word.qualifier is None:
            module = oberon.outline(oberon.tokenize(doc.text))
            sym = oberon.find_in_scope(module, word.name, (line, word.start)) if module else None
            if sym is not None:
                return self._hover(self._describe(sym), rng)
        return None

    def _module_hover(self, module: str, doc: Document, rng: dict) -> dict:
        """A module's interface, summed up when it is long."""
        shown = self.project.show_module(module, doc.path)
        return self._hover(poc.summarize_interface(shown) if shown else "MODULE %s" % module, rng)

    @staticmethod
    def _describe(sym: oberon.Symbol) -> str:
        mark = sym.mark or ("*" if sym.exported else "")
        if sym.kind in (oberon.FUNCTION_KIND, oberon.METHOD_KIND):
            return sym.detail
        if sym.kind == oberon.VARIABLE_KIND:
            return "VAR %s%s: %s" % (sym.name, mark, sym.detail)
        if sym.kind == oberon.CONSTANT_KIND:
            return "CONST %s%s = %s" % (sym.name, mark, sym.detail)
        if sym.kind == oberon.MODULE_KIND:
            return "MODULE %s" % sym.name
        return "TYPE %s%s = %s" % (sym.name, mark, sym.detail)

    def _external_hover(self, module: str, name: str, doc: Document) -> str | None:
        """What module declares as name (record.name for a member of a
        record), from its source by its index, poc checking it first when
        the index there is not of its text; None for a module with no
        source (its interface, below) or a name its index does not have
        or cannot describe."""
        source = self._module_source(module, doc) if module != "SYSTEM" else None
        index = self._project_index(source) if source is not None else None
        decl = index.declaration(("ext", module, name)) if index is not None else None
        if decl is None or decl.span is None:
            return None
        return self._describe_decl(index, decl, module)

    @staticmethod
    def _describe_decl(index: name_index.Index, decl: name_index.Decl,
                       module: str | None = None) -> str | None:
        """decl, from the text around it, a record it declares written out
        to its END, with where it is declared when that is in a procedure
        or a record; with module, the module that declares it, for a name
        declared in another."""
        k = index.token_at(decl.span)
        tokens = index.tokens()
        text = oberon.declaration_text(tokens, k, decl.kind) if k is not None else None
        if text is None:
            return None
        if decl.end is not None and decl.kind in ("type", "var", "field"):
            end = index.token_at(name_index.Span(decl.end[0], decl.end[1], decl.end[1]))
            if end is not None:
                text = oberon.with_record(text, index.text, tokens, k, end)
        owner = index.decls.get(decl.scope) if decl.scope is not None else None
        if decl.kind == "param" and owner is not None:
            text += "\n(* a parameter of %s *)" % owner.name
        elif decl.kind == "field":
            record = decl.record and (module + "." + decl.record if module else decl.record)
            text += "\n(* a field of %s *)" % (record or "a record")
        elif owner is not None:
            text += "\n(* in %s *)" % owner.name
        elif module is not None:
            text += "\n(* %s *)" % module
        return text

    @staticmethod
    def _hover(text: str, rng: dict) -> dict:
        return {"contents": {"kind": "markdown", "value": "```oberon\n%s\n```" % text},
                "range": rng}

    def on_textDocument_definition(self, params: dict):
        doc, word, lines = self._word(params)
        if word is None:
            return None
        found = self._entry(doc, params)
        if found is not None:
            index, entry = found
            target = index.target(entry)
            if target is not None:
                where = self._declaration_location(target, doc)
                if where is not None:
                    return where
        imports = self._imports(doc)
        imp = self._import_at(doc, params["position"]["line"], word) if word.qualifier is None else None
        if imp is not None:
            return self._module_location(imp.module, doc)
        if word.on_qualifier and word.qualifier in imports:
            return self._module_location(imports[word.qualifier].module, doc)
        if word.qualifier is None and word.name in imports:
            return self._module_location(imports[word.name].module, doc)
        if word.qualifier is not None and word.qualifier in imports:
            return self._external_location(imports[word.qualifier].module, word.name, doc)
        name = word.qualifier if word.on_qualifier else word.name
        if word.qualifier is None or word.on_qualifier:
            module = oberon.outline(oberon.tokenize(doc.text))
            sym = oberon.find_in_scope(module, name, (params["position"]["line"], word.start)) if module else None
            return self._symbol_location(doc.path, sym) if sym else None
        return None

    def _external_location(self, module: str, name: str, doc: Document):
        """Where module declares name (record.name for a member of a
        record): in its source, by its index (poc checks it first when
        the index there is not of its text), else by the scanner; or in
        its interface."""
        if module == "SYSTEM":
            return None
        source = self._module_source(module, doc)
        if source is None:
            return self._interface_location(module, doc, name)
        text = self.project.text_of(source)
        index = self._project_index(source) if text is not None else None
        decl = index.declaration(("ext", module, name)) if index is not None else None
        if decl is not None and decl.span is not None:
            return self._span_location(source, decl.span)
        record, _, member = name.rpartition(".")
        if record:
            t = oberon.find_member(oberon.tokenize(text or ""), record, member)
            return self._span_location(source, name_index.Span(t.line, t.column, t.end_column)) if t else None
        sym = oberon.find_top_level(self._outline_of(source), name)
        return self._symbol_location(source, sym) if sym else None

    def _module_location(self, module: str, doc: Document):
        source = self._module_source(module, doc)
        if source is None:
            return self._interface_location(module, doc, None)
        text = self.project.text_of(source) or ""
        header = oberon.header(text)
        lines = positions.split_lines(text)
        if header.name_token is not None:
            t = header.name_token
            rng = self.client_range(lines, (t.line, t.column), (t.line, t.end_column))
        else:
            rng = self.client_range(lines, (0, 0), (0, 0))
        return {"uri": self.uri_of(source), "range": rng}

    def _interface_location(self, module: str, doc: Document, name: str | None):
        """For a module with no source (one from a library): name's place in
        a file holding the module's interface as poc -show-module prints it,
        or the module's own name there when name is None."""
        made = self.project.interface_file(module, doc.path)
        if made is None:
            return None
        path, text = made
        lines = positions.split_lines(text)
        record, _, member = (name or "").rpartition(".")
        if name is None or record:
            t = (oberon.find_member(oberon.tokenize(text), record, member) if record
                 else oberon.header(text).name_token)
            if t is None:
                return None
            start, end = (t.line, t.column), (t.line, t.end_column)
        else:
            at = poc.declaration_position(text, name)
            if at is None:
                return None
            start, end = at, (at[0], at[1] + len(name))
        return {"uri": self.uri_of(path), "range": self.client_range(lines, start, end)}

    def _symbol_location(self, path: str, sym: oberon.Symbol) -> dict:
        lines = self.lines_of(path)
        return {"uri": self.uri_of(path),
                "range": self.client_range(lines, sym.name_start, sym.name_end)}

    # -- what poc's name index says

    def _index(self, doc: Document) -> name_index.Index | None:
        """doc's name index, if one was made from its text as it is; a check
        waiting for the pause after typing is done now."""
        if self.project is None or not self.project.has_index:
            return None
        found = self.project.index_of(doc.path, doc.text)
        if found is None and doc.uri in self.pending:
            self.pending.remove(doc.uri)
            if not self.pending:
                self.deadline = None
            if not self.check_document(doc):   # stopped (E6): done later
                self.pending.append(doc.uri)
                self.deadline = time.monotonic()
            found = self.project.index_of(doc.path, doc.text)
        return found

    def _entry(self, doc: Document | None, params: dict):
        """(index, the declaration or use whose name is at the position), or
        None."""
        if doc is None:
            return None
        index = self._index(doc)
        if index is None:
            return None
        lines = doc.lines()
        line = params["position"]["line"]
        if not 0 <= line < len(lines):
            return None
        char = positions.client_to_char(lines[line], params["position"]["character"], self.encoding)
        entry = index.entry_at(line, char)
        return (index, entry) if entry is not None else None

    def _project_index(self, path: str) -> name_index.Index | None:
        """The name index of a module of the project, of its editor text if
        it is open, checking it if need be."""
        doc = self.documents.get(self.uri_of(path))
        if doc is not None and doc.path == path:
            return self._index(doc)
        text = self.project.text_of(path)
        if text is not None and self.project.index_of(path, text) is None:
            self.log("indexing %s for a request" % path)
        return self.project.index_for(path)

    def _declaration_location(self, target, doc: Document):
        if target[0] == "local":
            index = self.project.indexes.get(target[1])
            decl = index.declaration(target) if index is not None else None
            if decl is not None and decl.kind == "module":
                # an import: its module, not the IMPORT list
                module = decl.module or decl.name
                return None if module == "SYSTEM" else self._module_location(module, doc)
            return self._span_location(target[1], decl.span) if decl and decl.span else None
        return self._external_location(target[1], target[2], doc)

    def _span_location(self, path: str, span: name_index.Span) -> dict:
        lines = self.lines_of(path)
        return {"uri": self.uri_of(path),
                "range": self.client_range(lines, (span.line, span.start), (span.line, span.end))}

    @staticmethod
    def _symbol_named_at(text: str, span: name_index.Span) -> oberon.Symbol | None:
        """The outline's symbol whose name is at span."""
        module = oberon.outline(oberon.tokenize(text))
        todo = [module] if module else []
        while todo:
            sym = todo.pop()
            if sym.name_start == (span.line, span.start):
                return sym
            todo += sym.children
        return None

    def on_textDocument_references(self, params: dict):
        doc = self.documents.get(params["textDocument"]["uri"])
        found = self._entry(doc, params)
        if found is None:
            return None
        index, entry = found
        target = index.target(entry)
        if target is None:
            return None
        with_declaration = bool((params.get("context") or {}).get("includeDeclaration"))
        result: list[dict] = []
        declared = False
        if target[0] == "local":
            indexes = [(doc.path, index)]
        else:
            module = target[1]
            key = doc.path if module == index.module else self.project.module_key(module, doc.path)
            indexes = []
            for path in self.project.users_of(key):
                other = self._project_index(path)
                if other is not None:
                    indexes.append((path, other))
        for path, other in indexes:
            for span, is_decl in other.occurrences(target, ends=False):
                declared |= is_decl
                if with_declaration or not is_decl:
                    result.append(self._span_location(path, span))
        if with_declaration and not declared and target[0] == "ext":
            where = self._external_location(target[1], target[2], doc)
            if where is not None:
                result.insert(0, where)
        return result

    def on_textDocument_documentHighlight(self, params: dict):
        doc = self.documents.get(params["textDocument"]["uri"])
        found = self._entry(doc, params)
        if found is None:
            return None
        index, entry = found
        target = index.target(entry)
        if target is None:
            return None
        lines = doc.lines()
        return [{"range": self.client_range(lines, (span.line, span.start), (span.line, span.end)),
                 "kind": 1}
                for span, _ in index.occurrences(target)]

    def _renamable(self, doc: Document | None, params: dict):
        """(index, the declaration to rename, the entry at the position,
        the declarations whose names change with it: itself, or for a
        type-bound procedure those it overrides or is overridden by);
        RequestFailed, saying why, for a name pocls will not rename."""
        if doc is None:
            raise RequestFailed("pocls does not have this document")
        if not self.project.has_index:
            raise RequestFailed("renaming needs a poc that writes a name index (-index)")
        if self._index(doc) is None:
            raise RequestFailed("poc has no index of this text yet (does it parse?)")
        found = self._entry(doc, params)
        if found is None:
            raise RequestFailed("no name declared in this module here")
        index, entry = found
        if index.errors:
            raise RequestFailed("poc finds errors in this module: fix them first")
        target = index.target(entry)
        decl = index.declaration(target) if target is not None else None
        if decl is None:
            raise RequestFailed("%s is declared in another module" % entry.text
                                if isinstance(entry, name_index.Use) else "not a name pocls can rename")
        family = [decl]
        if decl.kind == "method":
            # those it overrides and those that override it change with it
            if index.format < 2:
                raise RequestFailed("renaming a type-bound procedure needs a newer poc, "
                                    "whose index says what each overrides")
            family = index.override_family(decl)
            if any(d.overrides_external is not None for d in family):
                raise RequestFailed("%s overrides a type-bound procedure another module "
                                    "declares" % decl.name)
        elif decl.kind not in ("const", "type", "var", "param", "proc", "field"):
            raise RequestFailed("pocls cannot rename an import, %s" % decl.name)
        for d in family:
            if d.mark != ".":
                raise RequestFailed("%s is exported: other modules may use it; rename it "
                                    "across the project instead" % decl.name)
            if d.span is None:
                raise RequestFailed("poc's index does not say where %s is" % d.name)
        self._check_param(index, decl)
        return index, decl, entry, family

    @staticmethod
    def _check_param(index: name_index.Index, decl: name_index.Decl) -> None:
        if decl.kind == "param":
            owner = index.decls.get(decl.scope) if decl.scope else None
            if owner is not None and any(index.is_forward(u) for u in index.uses
                                         if u.local == owner.at):
                raise RequestFailed("%s has a forward declaration, whose parameters "
                                    "poc's index does not give" % owner.name)

    def _check_bases(self, index: name_index.Index, decls: list, path: str | None,
                     new: str) -> None:
        """Refuses new for a field or type-bound procedure of decls when
        a base type of its record has a member named new, read from the
        interface of the module that declares it: one this module never
        names, which its text does not show."""
        for decl in decls:
            if decl.kind in ("field", "method") and decl.span is not None:
                base = self._base_with(index, decl, path, new)
                if base is not None:
                    raise RequestFailed("%s is already a field or type-bound procedure of %s, "
                                        "a base type of %s's record" % (new, base, decl.name))

    def _base_with(self, index: name_index.Index, decl: name_index.Decl, path: str | None,
                   new: str) -> str | None:
        """The base type, as written, of the record decl (a field or a
        type-bound procedure) is declared in, whose members (its base
        types' too) include new; None when none does or pocls cannot
        tell."""
        found = self._record_of(index, decl, path)
        if found is None:
            return None
        resolver, here, start = found
        tokens = here.tokens
        base, _ = oberon.record_fields(tokens, start)
        if base is None:
            return None
        record = resolver.record(members.Type(tokens, base, here))
        if record is None or not any(m.name == new for m in resolver.members(record)):
            return None
        q = oberon.qualident(tokens, base)
        if q is None:
            return "its base type"
        return q[1] if q[0] is None else "%s.%s" % (q[0], q[1])

    def _record_of(self, index: name_index.Index, decl: name_index.Decl, path: str | None):
        """(a Resolver, the module as a members.Context, the index of its
        RECORD) for the record decl, a field or a type-bound procedure, is
        declared in; None when pocls cannot tell."""
        tokens = index.tokens()
        k = index.token_at(decl.span) if decl.span is not None else None
        if k is None:
            return None
        header = oberon.parse_header(tokens)
        here = members.Context(header.name or "", tokens,
                               {imp.alias: imp.module for imp in header.imports}, own=True)
        resolver = self._resolver(path)
        if decl.kind == "field":
            start = oberon.enclosing_record(tokens, k)
        else:   # PROCEDURE (r: T) P: T's record
            if k < 2 or tokens[k - 1].text != ")":
                return None
            record = resolver.record(resolver.named(here, None, tokens[k - 2].text))
            start = record.start if record is not None else None
        return (resolver, here, start) if start is not None else None

    def _extending(self, idx: name_index.Index, path: str, new: str, records: set) -> str | None:
        """The name of a field or type-bound procedure named new that the
        module at path declares in an extension of one of records ({(module,
        type name)}); None when there is none."""
        for d in idx.decls.values():
            if d.kind not in ("field", "method") or d.name != new:
                continue
            found = self._record_of(idx, d, path)
            if found is None:
                continue
            resolver, here, start = found
            if records & set(resolver.base_names(members.Type(here.tokens, start, here))):
                return d.record or d.name
        return None

    @staticmethod
    def _check_new_name(new: str) -> None:
        if not _IDENTIFIER.match(new):
            raise RequestFailed("%r is not an identifier" % new)
        if new in oberon.KEYWORDS or new in PREDECLARED:
            raise RequestFailed("%s is a keyword or a predeclared name" % new)

    def on_textDocument_prepareRename(self, params: dict):
        doc = self.documents.get(params["textDocument"]["uri"])
        _, decl, entry, _ = self._renamable(doc, params)
        span = entry.span
        return {"range": self.client_range(doc.lines(), (span.line, span.start), (span.line, span.end)),
                "placeholder": decl.name}

    def on_textDocument_rename(self, params: dict):
        doc = self.documents.get(params["textDocument"]["uri"])
        index, decl, _, family = self._renamable(doc, params)
        new = params.get("newName") or ""
        self._check_new_name(new)
        if new == decl.name:
            return None
        if any(t.kind == "ident" and t.text == new for t in oberon.tokenize(doc.text)):
            raise RequestFailed("%s is already a name in this module" % new)
        self._check_bases(index, family, doc.path, new)
        lines = doc.lines()
        spans = {(span.line, span.start, span.end)
                 for d in family for span, _ in index.occurrences(index.target(d))}
        edits = [{"range": self.client_range(lines, (line, start), (line, end)), "newText": new}
                 for line, start, end in sorted(spans)]
        return {"changes": {doc.uri: edits}}

    # -- rename across the project (a command of its own)

    def on_workspace_executeCommand(self, params: dict):
        command = params.get("command")
        arguments = params.get("arguments") or []
        if command == RENAME_ACROSS:
            if len(arguments) != 1 or not isinstance(arguments[0], dict):
                raise RequestFailed("%s takes one argument: the document, the position "
                                    "and the new name" % command)
            return self._rename_across_project(arguments[0])
        raise RequestFailed("no command %s" % command)

    def _rename_across_project(self, args: dict):
        """Renames a name in every module of the project that names it:
        with "preview" true, answers what would change, {name, newName,
        modules: [{uri, path, count}], places, edit}, and changes nothing;
        otherwise sends the edit by workspace/applyEdit and answers the
        same, without the edit. "expect", the number of places a preview
        gave, refuses the edit if there are now more or fewer."""
        uri = (args.get("textDocument") or {}).get("uri")
        doc = self.documents.get(uri)
        new = args.get("newName") or ""
        old, places = self._project_rename(doc, args, new)
        modules = [{"uri": self.uri_of(path), "path": path, "count": len(spans)}
                   for path, spans in sorted(places.items())]
        total = sum(m["count"] for m in modules)
        summary = {"name": old, "newName": new, "modules": modules, "places": total}
        label = "Rename %s to %s: %d place%s in %d module%s" % (
            old, new, total, "" if total == 1 else "s", len(modules), "" if len(modules) == 1 else "s")
        edit = self._workspace_edit(places, new, label) if places else None
        if args.get("preview"):
            return dict(summary, edit=edit)
        expect = args.get("expect")
        if expect is not None and expect != total:
            raise RequestFailed("the project changed: %s is now named in %d places, not %d; "
                                "try again" % (old, total, expect))
        if edit is not None:
            if not (self.client_capabilities.get("workspace") or {}).get("applyEdit"):
                raise RequestFailed("the editor does not take edits from pocls (applyEdit)")
            self.request("workspace/applyEdit", {"label": label, "edit": edit})
        return summary

    def _workspace_edit(self, places: dict, new: str, label: str) -> dict:
        """The edit putting new at places ({path: {(line, start, end)}}), as
        the client takes one: each module's edits under its version when
        it is open, and to be confirmed when the client can ask."""
        edit_caps = (self.client_capabilities.get("workspace") or {}).get("workspaceEdit") or {}
        annotate = bool(edit_caps.get("documentChanges")) and "changeAnnotationSupport" in edit_caps
        changes: dict = {}
        document_changes: list = []
        for path in sorted(places):
            lines = self.lines_of(path)
            edits = []
            for line, start, end in sorted(places[path]):
                e = {"range": self.client_range(lines, (line, start), (line, end)), "newText": new}
                if annotate:
                    e["annotationId"] = _RENAME_ANNOTATION
                edits.append(e)
            uri = self.uri_of(path)
            doc = self.documents.get(uri)
            changes[uri] = edits
            document_changes.append({"textDocument": {"uri": uri, "version": doc.version if doc else None},
                                     "edits": edits})
        if not edit_caps.get("documentChanges"):
            return {"changes": changes}
        edit: dict = {"documentChanges": document_changes}
        if annotate:
            edit["changeAnnotations"] = {_RENAME_ANNOTATION: {
                "label": label, "needsConfirmation": True,
                "description": "every module of the project that names it; "
                               "code outside the project is not seen"}}
        return edit

    def _project_rename(self, doc: Document | None, args: dict, new: str):
        """(the name, {path: {(line, start, end)}}): every place in the
        project's modules that names what is at the position, or a member
        of its override family; RequestFailed, saying why, when pocls will
        not rename it."""
        if doc is None:
            raise RequestFailed("pocls does not have this document")
        if not self.project.has_index:
            raise RequestFailed("renaming needs a poc that writes a name index (-index)")
        if self._index(doc) is None:
            raise RequestFailed("poc has no index of this text yet (does it parse?)")
        if not isinstance(args.get("position"), dict):
            raise RequestFailed("no position")
        found = self._entry(doc, args)
        if found is None:
            raise RequestFailed("no name here")
        index, entry = found
        target = index.target(entry)
        if target is None:
            raise RequestFailed("not a name pocls can rename")
        self._check_new_name(new)
        family = self._family_across(target, doc.path)
        first = family[target][2]
        if new == first.name:
            return first.name, {}
        # every module that can name a member of the family, by the
        # modules that declare them
        declaring = {path for path, _, _ in family.values()}
        users: dict[str, None] = {}
        for t, (path, _, _) in family.items():
            for user in ([path] if t[0] == "local" else [path] + self.project.users_of(path)):
                users.setdefault(user, None)
        for path, idx, decl in family.values():
            self._check_bases(idx, [decl], path, new)
        members = first.kind in ("field", "method")
        # the records the family's members are declared in, by name
        records = set()
        for path, idx, decl in family.values():
            if decl.kind in ("field", "method") and decl.record and "." not in decl.record:
                records.add((oberon.parse_header(idx.tokens()).name, decl.record))
        places: dict = {}
        # A module whose text has neither name can neither name the target
        # nor declare a member that would clash: it needs no index, and its
        # errors, if any, do not matter here. (A comment is not a token,
        # and a string's text has its quotes.)
        names = {first.name, new} if members else {first.name}
        for path in users:
            text = self.project.text_of(path)
            if text is not None and names.isdisjoint(t.text for t in oberon.tokenize(text)):
                continue
            idx = self._project_index(path)
            if idx is None:
                raise RequestFailed("poc has no index of %s (does it parse?)" % os.path.basename(path))
            if idx.errors:
                raise RequestFailed("poc finds errors in %s, which may name %s: fix them first"
                                    % (os.path.basename(path), first.name))
            spans = {(span.line, span.start, span.end)
                     for t in family for span, _ in idx.occurrences(t)}
            if path in declaring:
                if any(tok.kind == "ident" and tok.text == new for tok in idx.tokens()):
                    raise RequestFailed("%s is already a name in %s" % (new, os.path.basename(path)))
            elif spans and members and any(d.kind in ("field", "method") and d.name == new
                                           for d in idx.decls.values()):
                # other modules name it qualified, M.x, but a member as r.x
                raise RequestFailed("%s is already a field or type-bound procedure in %s"
                                    % (new, os.path.basename(path)))
            elif members and path not in declaring:
                # a module that extends the record without naming the target
                where = self._extending(idx, path, new, records)
                if where is not None:
                    raise RequestFailed("%s is already a field or type-bound procedure of %s "
                                        "in %s, which extends %s's record"
                                        % (new, where, os.path.basename(path), first.name))
            if spans:
                places[path] = spans
        return first.name, places

    def _family_across(self, target, from_path: str) -> dict:
        """{target: (path, index, declaration)} for target and, for a
        type-bound procedure, every one of the project's that overrides it
        or that it overrides, directly or not."""
        family: dict = {}
        todo = [(target, from_path, None)]
        while todo:
            t, from_path, via = todo.pop()
            if t in family:
                continue
            path, idx, decl = self._declared(t, from_path, via)
            family[t] = (path, idx, decl)
            if decl.kind != "method":
                continue
            if idx.format < 2:
                raise RequestFailed("renaming a type-bound procedure needs a newer poc, "
                                    "whose index says what each overrides")
            for d in idx.override_family(decl):
                todo.append((idx.target(d), path, decl))
                if d.overrides_external == "-":
                    raise RequestFailed("%s overrides a type-bound procedure whose record poc's "
                                        "index does not name" % d.name)
                if d.overrides_external is not None:
                    module, _, name = d.overrides_external.partition(".")
                    todo.append((("ext", module, name), path, decl))
            here = idx.target(decl)
            if here[0] == "ext":
                overridden = here[1] + "." + here[2]
                for user in self.project.users_of(path):
                    other = self._project_index(user) if user != path else None
                    for d in (other.decls.values() if other is not None else ()):
                        if d.kind == "method" and d.overrides_external == overridden:
                            todo.append((other.target(d), user, decl))
        return family

    def _declared(self, target, from_path: str, via):
        """(path, index, declaration) of target, declared in a module of
        the project that pocls can rename it in; via, the type-bound
        procedure that led to it, if any."""
        what = target[2] if target[0] == "ext" else "this name"
        if target[0] == "local":
            path = target[1]
        else:
            module = target[1]
            key = self.project.module_key(module, from_path)
            index = self.project.indexes.get(from_path)
            if index is not None and index.module == module:
                key = from_path
            if not isinstance(key, str):
                where = ("the library module %s" if key[0] == "library"
                         else "%s, whose source pocls does not find") % module
                if via is not None:
                    raise RequestFailed("%s overrides a type-bound procedure of %s, outside the "
                                        "project" % (via.name, where))
                raise RequestFailed("%s is declared in %s" % (what, where))
            path = key
        idx = self._project_index(path)
        if idx is None:
            raise RequestFailed("poc has no index of %s (does it parse?)" % os.path.basename(path))
        if idx.errors:
            raise RequestFailed("poc finds errors in %s: fix them first" % os.path.basename(path))
        decl = idx.declaration(target)
        if decl is None:
            raise RequestFailed("poc's index of %s does not declare %s" % (os.path.basename(path), what))
        if decl.kind not in ("const", "type", "var", "param", "proc", "field", "method"):
            raise RequestFailed("pocls cannot rename an import, %s" % decl.name)
        if decl.span is None:
            raise RequestFailed("poc's index does not say where %s is" % decl.name)
        self._check_param(idx, decl)
        return path, idx, decl

    def _ends(self, doc: Document) -> dict[tuple[int, int] | None, tuple[int, int]]:
        """From doc's name index, when it has a fresh one: where each
        declaration whose name starts at a place ends, a procedure after
        its END and the name that follows it, a type or variable declared
        with a record of its own after the record's END; the module's,
        after its END and name, under None. (A field declared with a
        record of its own too.)"""
        if self.project is None or not self.project.has_index:
            return {}
        index = self.project.index_of(doc.path, doc.text)
        if index is None:
            return {}
        tokens = index.tokens()
        ends: dict[tuple[int, int] | None, tuple[int, int]] = {}

        def after(end: tuple[int, int], named: bool) -> tuple[int, int] | None:
            k = index.token_at(name_index.Span(end[0], end[1], end[1]))
            if k is None or not oberon.is_keyword(tokens[k], "END"):
                return None
            last = tokens[k]
            if named and k + 1 < len(tokens) and oberon.is_name(tokens[k + 1]):
                last = tokens[k + 1]
            return (last.end_line, last.end_column)

        for d in index.decls.values():
            if d.kind not in ("proc", "method", "type", "var", "field") or d.span is None or d.end is None:
                continue
            end = after(d.end, d.kind in ("proc", "method"))
            if end is not None:
                ends[(d.span.line, d.span.start)] = end
        if index.module_end is not None:
            end = after(index.module_end, True)
            if end is not None:
                ends[None] = end
        return ends

    def on_textDocument_documentSymbol(self, params: dict):
        """The scanner's outline: the module's declarations, and those of
        each procedure under it, the fields of each record under the type,
        variable or field declared with it; with the module's index of its
        text, the fields by the index and the ends of procedures and
        records, else the fields by the scanner (after an edit, until the
        check, or with a poc that has no index)."""
        doc = self.documents.get(params["textDocument"]["uri"])
        if doc is None:
            return None
        tokens = oberon.tokenize(doc.text)
        module = oberon.outline(tokens)
        if module is None:
            return []
        lines = doc.lines()
        ends = self._ends(doc)
        index = None
        if self.project is not None and self.project.has_index:
            index = self.project.index_of(doc.path, doc.text)
        if index is not None:
            _add_fields(module, index)
        else:
            oberon.add_fields(module, tokens)

        def convert(s: oberon.Symbol) -> dict:
            key = None if s is module else s.name_start
            if key in ends:
                s.end = ends[key]
            out = {"name": s.name + (s.mark or ("*" if s.exported else "")),
                   "kind": s.kind,
                   "range": self.client_range(lines, s.start, max(s.end, s.name_end)),
                   "selectionRange": self.client_range(lines, s.name_start, s.name_end)}
            if s.detail:
                out["detail"] = s.detail
            if s.children:
                out["children"] = [convert(c) for c in s.children]
            return out

        return [convert(module)]


    # -- workspace symbols

    def on_workspace_symbol(self, params: dict):
        """The declarations of the project's modules at their top level, by
        the scanner, so a query never waits on poc and a module that does
        not parse has them too: each module, its constants, types,
        variables and procedures, and its type-bound procedures, with
        records' fields and what procedures declare (_outline_symbols),
        those whose name matches the query (its letters in order, any
        case)."""
        if self.project is None:
            return []
        query = params.get("query", "").lower()
        found: list[dict] = []
        paths = self.project.sources()
        for path in paths:
            for sym in self._outline_symbols(path):
                if _matches(query, sym["name"].lower()):
                    found.append(sym)
        for path in set(self.outlines) - set(paths):
            del self.outlines[path]
        return found

    def _outline_symbols(self, path: str) -> list[dict]:
        """SymbolInformation for the module at path and what it declares
        at its top level, by the scanner; its fields too, and the
        procedures, constants and types declared in procedures (not their
        variables and parameters, one i or x to a procedure), from its
        index when poc has checked this text, else by the scanner (an
        edit not checked yet, a poc without -index). Kept while its text, and
        whether it has an index, are the same; a module that is not open
        is read again only when its file's stamp has changed."""
        kept = self.outlines.get(path)
        stamp = None
        if path in self.project.open_texts:
            text = self.project.open_texts[path]
        else:
            stamp = poc.file_stamp(path)
            if stamp is not None and kept is not None and kept[3] == stamp:
                text = kept[0]
            else:
                text = self.project.text_of(path)
        if text is None:
            return []
        index = self.project.index_of(path, text)
        if kept is not None and kept[0] == text and kept[1] is index:
            self.outlines[path] = kept[:3] + (stamp,)
            return kept[2]
        symbols: list[dict] = []
        tokens = oberon.tokenize(text)
        module = oberon.outline(tokens)
        if module is not None:
            lines = positions.split_lines(text)
            uri = self.uri_of(path)

            def info(name: str, kind: int, start, end, container: str | None) -> dict:
                out = {"name": name, "kind": kind,
                       "location": {"uri": uri, "range": self.client_range(lines, start, end)}}
                if container:
                    out["containerName"] = container
                return out

            symbols.append(info(module.name, module.kind, module.name_start, module.name_end, None))
            for s in module.children:
                container = module.name
                if s.kind == oberon.METHOD_KIND:
                    receiver = _receiver_type(s.detail)
                    if receiver:
                        container += "." + receiver
                symbols.append(info(s.name, s.kind, s.name_start, s.name_end, container))
            if index is not None:
                symbols += [info(d.name, kind, (d.span.line, d.span.start), (d.span.line, d.span.end),
                                 container)
                            for d, kind, container in _inner_declarations(index, module.name)]
            else:
                oberon.add_fields(module, tokens)
                for s in module.children:
                    symbols += [info(c.name, c.kind, c.name_start, c.name_end, container)
                                for c, container in _inner_symbols(s, module.name + "." + s.name)]
        self.outlines[path] = (text, index, symbols, stamp)
        return symbols

    # -- completion

    def on_textDocument_completion(self, params: dict):
        """After "M." the names M exports; after "x." (or "x.f[i]^.") the
        fields and type-bound procedures of the record it is, or points
        to; else the names in scope at the position, the innermost first,
        then the imports, poc's own names and the keywords. Nothing in a
        comment or a string. Only the names that have the letters of the
        part of the name already written, in order, in any case: a
        client's filter, by prefix or by those letters, keeps no more of
        them. The list is incomplete when names were left out, so that
        the client asks again when that part gets shorter."""
        prefix, items = self._completions(params)
        query = prefix.lower()
        kept = [i for i in items if _matches(query, i["label"].lower())]
        return {"isIncomplete": len(kept) < len(items), "items": kept}

    def _completions(self, params: dict) -> tuple[str, list[dict]]:
        """The part of a name written before the position, and every
        completion there."""
        doc = self.documents.get(params["textDocument"]["uri"])
        if doc is None:
            return "", []
        lines = doc.lines()
        line = params["position"]["line"]
        if not 0 <= line < len(lines):
            return "", []
        char = positions.client_to_char(lines[line], params["position"]["character"], self.encoding)
        before = lines[line][:char]
        if not oberon.in_code("\n".join(lines[:line] + [before])):
            return "", []
        m = _COMPLETED.search(before)
        prefix = m.group(2)
        if prefix[:1].isdigit():
            return "", []
        upto = "\n".join(lines[:line] + [before[:m.start(2)]])
        if m.group(1) is None and oberon.in_import_list(oberon.tokenize(upto)):
            return prefix, self._modules_to_import(doc, prefix)
        if m.group(1) is None:
            if _ends_in_dot(before[:m.start(2)]):
                return prefix, self._members(doc, upto, (line, m.start(2)))  # "a[i].", "\n  ."
            return prefix, self._names_in_scope(doc, (line, m.start(2)))
        qualifier = m.group(1)
        imports = self._imports(doc)
        if not _ends_in_dot(before[:m.start(1)]) and qualifier in imports:
            return prefix, self._names_exported(imports[qualifier].module, doc)
        return prefix, self._members(doc, upto, (line, m.start(2)))

    def _members(self, doc: Document, text: str, pos: tuple[int, int]) -> list[dict]:
        """The fields and type-bound procedures of what text, the text up
        to the position, ends with, before its ".": a variable or a
        parameter, with selectors, over lines as oberon.designator reads
        it."""
        found = oberon.designator(oberon.tokenize(text))
        if found is None:
            return []
        here = members.Context.of("", doc.text, own=True)
        resolver = self._resolver(doc.path)
        record = resolver.record(resolver.designator_type(found, here, pos))
        if record is None:
            return []
        return [_item(m.name, 5 if m.is_field else 2, m.detail) for m in resolver.members(record)]

    def _modules_to_import(self, doc: Document, prefix: str) -> list[dict]:
        """The modules the module of doc can import, but itself and those
        it imports already (prefix, the name being typed, is not one)."""
        header = oberon.parse_header(oberon.tokenize(doc.text))
        taken = {imp.module for imp in header.imports} - {prefix} | {header.name}
        found = self.project.importable(os.path.dirname(doc.path) if doc.path else None)
        found.setdefault("SYSTEM", "poc")
        return [_item(name, 9, "MODULE %s\n(* %s *)" % (name, where))
                for name, where in sorted(found.items()) if name not in taken]

    def _names_exported(self, module: str, doc: Document) -> list[dict]:
        if module == "SYSTEM":
            return ([_item(n, 7, "TYPE SYSTEM.%s" % n) for n in sorted(SYSTEM_TYPES)]
                    + [_item(n, 3, "PROCEDURE SYSTEM.%s" % n) for n in sorted(SYSTEM_PROCEDURES)])
        shown = self.project.show_module(module, doc.path)
        if shown:
            items = []
            for name, section, decl in poc.interface_names(shown):
                if section == "TYPE":
                    kind = 22 if re.search(r"=\s*RECORD\b", decl) else 7
                else:
                    kind = {"CONST": 21, "VAR": 6, "PROCEDURE": 3}[section]
                detail = decl if section == "PROCEDURE" else "%s %s" % (section, decl)
                items.append(_item(name, kind, detail))
            return items
        source = self._module_source(module, doc)
        outline = self._outline_of(source) if source else None
        if outline is None:
            return []
        return [_item(c.name, _COMPLETION_KIND[c.kind], self._describe(c))
                for c in outline.children if c.exported and c.kind != oberon.METHOD_KIND]

    def _names_in_scope(self, doc: Document, pos: tuple[int, int]) -> list[dict]:
        items: dict[str, dict] = {}

        def add(item: dict) -> None:
            items.setdefault(item["label"], item)

        module = oberon.outline(oberon.tokenize(doc.text))
        chain = oberon.scopes_at(module, pos) if module is not None else []
        for depth, scope in enumerate(reversed(chain)):
            rank = "0" if depth < len(chain) - 1 else "1"
            for c in scope.children:
                if c.kind != oberon.METHOD_KIND:
                    add(_item(c.name, _COMPLETION_KIND[c.kind], self._describe(c), rank))
            if scope.kind in (oberon.FUNCTION_KIND, oberon.METHOD_KIND):
                for name, decl in oberon.parameters(scope.detail):
                    add(_item(name, 6, decl + "\n(* a parameter of %s *)" % scope.name, "0"))
        for alias, imp in self._imports(doc).items():
            add(_item(alias, 9, "MODULE %s" % imp.module, "2"))
        for names, kind, word in ((UNIVERSE_TYPES, 7, "TYPE"), (UNIVERSE_CONSTANTS, 21, "CONST"),
                                  (UNIVERSE_PROCEDURES, 3, "PROCEDURE")):
            for n in sorted(names):
                add(_item(n, kind, "%s %s (* predeclared *)" % (word, n), "3"))
        for n in sorted(oberon.KEYWORDS):
            add(_item(n, 14, None, "4"))
        return list(items.values())


    def _resolver(self, path: str | None) -> members.Resolver:
        """A Resolver reading the modules the module at path imports:
        their interfaces, or failing that their sources."""
        loaded: dict[str, members.Context | None] = {}

        def load(module: str) -> members.Context | None:
            if module not in loaded:
                shown = self.project.show_module(module, path)
                if shown is None:
                    source = self.project.source_of(module, path)
                    shown = self.project.text_of(source) if source else None
                loaded[module] = members.Context.of(module, shown, own=False) if shown else None
            return loaded[module]

        return members.Resolver(load)

    # -- signature help

    def on_textDocument_signatureHelp(self, params: dict):
        """The heading of the procedure whose arguments the position is
        in, its parameter there marked: a procedure in scope, M.P, a
        type-bound procedure (x.P, x.P^), or a variable or field of a
        procedure type."""
        doc = self.documents.get(params["textDocument"]["uri"])
        if doc is None:
            return None
        lines = doc.lines()
        line = params["position"]["line"]
        if not 0 <= line < len(lines):
            return None
        char = positions.client_to_char(lines[line], params["position"]["character"], self.encoding)
        text = "\n".join(lines[:line] + [lines[line][:char]])
        if not oberon.in_code(text):
            return None
        call = oberon.open_call(oberon.tokenize(text))
        if call is None:
            return None
        callee, active = call
        labels = self._headings_of(doc, callee, (line, char))
        if not labels:
            return None
        signatures = []
        chosen = None
        for n, label in enumerate(labels):
            parameters = oberon.formal_parameters(label)
            signatures.append({
                "label": label,
                "parameters": [{"label": [start, end], "documentation": decl}
                               for _, decl, start, end in parameters],
                "activeParameter": min(active, max(len(parameters) - 1, 0))})
            if chosen is None and active < len(parameters):
                chosen = n
        chosen = len(labels) - 1 if chosen is None else chosen
        return {"signatures": signatures, "activeSignature": chosen,
                "activeParameter": signatures[chosen]["activeParameter"]}

    def _headings_of(self, doc: Document, callee: list[tuple], pos: tuple[int, int]) -> list[str]:
        """The headings of the procedure callee names: its own, or a
        predeclared procedure's forms (INC(v), INC(v, n))."""
        heading = self._heading_of(doc, callee, pos)
        if heading is not None:
            return [heading]
        if not all(sel[0] in ("name", "field") for sel in callee):
            return []
        here = members.Context.of("", doc.text, own=True)
        name = callee[-1][1]
        if len(callee) == 1:
            module = oberon.outline(here.tokens)
            if (module is not None and oberon.find_in_scope(module, name, pos) is None
                    and members.variable_type(here, name, pos) is None):
                return PREDECLARED_HEADINGS.get(name, [])
        elif (len(callee) == 2 and here.imports.get(callee[0][1]) == "SYSTEM"
                and members.variable_type(here, callee[0][1], pos) is None):
            return SYSTEM_HEADINGS.get(name, [])
        return []

    def _heading_of(self, doc: Document, callee: list[tuple], pos: tuple[int, int]) -> str | None:
        """The heading of the procedure callee (a designator) names, of
        one line; for a variable or a field of a procedure type, one
        made from the type: "PROCEDURE h(x: INTEGER)"."""
        here = members.Context.of("", doc.text, own=True)
        resolver = self._resolver(doc.path)
        head = callee[0][1]
        name = callee[-1][1] if callee[-1][0] in ("name", "field") else None
        if name is None:
            return None
        t = None
        if len(callee) == 1:
            module = oberon.outline(here.tokens)
            sym = oberon.find_in_scope(module, head, pos) if module is not None else None
            if sym is not None and sym.kind == oberon.FUNCTION_KIND:
                return " ".join(sym.detail.split())
            t = members.variable_type(here, head, pos)
        elif len(callee) == 2 and head in here.imports and members.variable_type(here, head, pos) is None:
            module = here.imports[head]
            shown = self.project.show_module(module, doc.path)
            if shown:
                for n, section, decl in poc.interface_names(shown):
                    if n == name and section == "PROCEDURE":
                        return decl
            else:
                source = self._module_source(module, doc)
                outline = self._outline_of(source) if source else None
                sym = oberon.find_top_level(outline, name) if outline else None
                if sym is not None and sym.kind == oberon.FUNCTION_KIND and sym.exported:
                    return " ".join(sym.detail.split())
            t = resolver.named(here, head, name, "VAR")
        else:
            record = resolver.record(resolver.designator_type(callee[:-1], here, pos))
            member = next((m for m in resolver.members(record) if m.name == name), None) if record else None
            if member is None:
                return None
            if not member.is_field:
                return " ".join(member.detail.split())
            t = member.type
        t = resolver.resolve(t)
        if t is None or not oberon.is_keyword(t.first(), "PROCEDURE"):
            return None
        rest = oberon.type_text(t.tokens, t.start)[len("PROCEDURE"):].lstrip()
        return "PROCEDURE %s%s" % (name, rest)


def _item(label: str, kind: int, detail: str | None, rank: str | None = None) -> dict:
    item = {"label": label, "kind": kind}
    if detail:
        item["detail"] = detail
    if rank is not None:
        item["sortText"] = rank + label
    return item


# CompletionItemKind for the scanner's SymbolKind.
_COMPLETION_KIND = {oberon.MODULE_KIND: 9, oberon.CLASS_KIND: 7, oberon.METHOD_KIND: 2,
                    oberon.FUNCTION_KIND: 3, oberon.VARIABLE_KIND: 6,
                    oberon.CONSTANT_KIND: 21, oberon.STRUCT_KIND: 22}

# The text before the position: a qualifier and its "." if any, then the
# start of the name being written.
def _ends_in_dot(text: str) -> bool:
    """text ends with a "." (spaces after it), not with "..": a selector's."""
    text = text.rstrip()
    return text.endswith(".") and not text.endswith("..")


_COMPLETED = re.compile(r"(?:([A-Za-z_][A-Za-z0-9_]*)\s*\.\s*)?([A-Za-z0-9_]*)$")


def _matches(query: str, name: str) -> bool:
    """query's characters in name, in order; both in lower case."""
    k = 0
    for ch in name:
        if k < len(query) and ch == query[k]:
            k += 1
    return k == len(query)


def _receiver_type(heading: str) -> str | None:
    """The receiver's type in a type-bound procedure's heading as the
    outline gives it, "PROCEDURE (VAR r: T) P..." or "PROCEDURE (p: P) ..."."""
    m = re.search(r"\(\s*(?:VAR\s+)?\w+\s*:\s*(\w+)\s*\)", heading)
    return m.group(1) if m else None


def main(argv: list[str] | None = None) -> int:
    import argparse
    parser = argparse.ArgumentParser(prog="pocls",
                                     description="A language server for Oberon-2 that uses poc.")
    parser.add_argument("--stdio", action="store_true", help="talk on standard input and output (the default)")
    parser.add_argument("--log", metavar="FILE", help="write a log to FILE")
    parser.add_argument("--version", action="version", version="pocls " + __version__)
    args = parser.parse_args(argv)
    # an editor that exits may end pocls with a signal: exit as usual, so
    # the scratch directory is removed
    import signal
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, lambda *_: sys.exit(0))
    log = open(args.log, "a", encoding="utf-8") if args.log else None
    server = Server(Connection(sys.stdin.fileno(), sys.stdout.fileno()), log)
    try:
        return server.run()
    finally:
        if server.project is not None:
            server.project.close()
        if log is not None:
            log.close()
