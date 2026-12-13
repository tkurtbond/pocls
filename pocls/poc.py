"""Running poc and reading what it says.

poc's -check reads the interface (.sym file) of every module it imports
and never compiles an imported module's source, so before a module can
be checked, the interfaces of the modules it imports that have their
source in the project must be written. Project.check does that, bottom
up, with -emit-interface into a cache directory of pocls's own that comes
first on the import path, from the editor's text of a module that is open
and from the file otherwise. A module's interface is written again only
when its text or an interface it imports has changed.

A module that a library on poc's library path has is taken from the
library, as poc takes it, even when its source is found: no interface is
written for it, and the library's interface is part of the key of each
module that imports it. Modules with no source found are left to poc as
well.

A poc whose -help lists -index (poc 0.20.0 or later) is asked for its name index with each check; Project.indexes
keeps the last one for each module (index.py).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import select
import shutil
import subprocess
import time
from dataclasses import dataclass, field
from typing import Callable

from . import index as name_index
from . import oberon, positions

# file:line:column: severity: message (Diagnostics.Error, .Note)
_POSITIONED = re.compile(r"^(?P<file>.+?):(?P<line>\d+):(?P<col>\d+): (?P<sev>error|warning|note): (?P<msg>.*)$")
# file: note: message (a note about no place in a file)
_UNPOSITIONED = re.compile(r"^(?P<file>.+?): (?P<sev>error|warning|note): (?P<msg>.*)$")

SOURCE_SUFFIXES = (".Mod", ".mod")


@dataclass
class Note:
    file: str
    line: int      # 1-based, 0 for none
    column: int    # 1-based bytes, 0 for none
    message: str


@dataclass
class Diagnostic:
    file: str
    line: int
    column: int
    severity: str  # "error", "warning", "note" (a note with no error before it)
    message: str
    notes: list[Note] = field(default_factory=list)


def parse_output(text: str) -> list[Diagnostic]:
    """poc's messages in text (its standard error), notes attached to the
    error before them. Other lines ("2 error(s)", "poc: reading ...") are
    left out."""
    result: list[Diagnostic] = []
    for raw in text.splitlines():
        m = _POSITIONED.match(raw)
        if m:
            file, line, col = m["file"], int(m["line"]), int(m["col"])
        else:
            m = _UNPOSITIONED.match(raw)
            if not m or m["file"] == "poc":
                continue
            file, line, col = m["file"], 0, 0
        sev, msg = m["sev"], m["msg"]
        if sev == "note" and result:
            result[-1].notes.append(Note(file, line, col, msg))
        else:
            result.append(Diagnostic(file, line, col, sev, msg))
    return result


@dataclass
class Settings:
    poc: str = "poc"
    import_path: list[str] = field(default_factory=list)  # absolute
    arguments: list[str] = field(default_factory=list)    # e.g. -OC, -strict
    timeout: float = 60.0
    # -strict, for the checks of the documents only: poc applies it to the
    # module named, and an imported module's interface must still be
    # written when it uses poc's extensions
    strict: bool = False
    # the root and the workspace folders: a library whose modules all have
    # their sources there is taken from them, not from the library (E5)
    workspace: list[str] = field(default_factory=list)


@dataclass
class _ModuleState:
    path: str
    key: str            # what the interface was last written from
    ok: bool
    sym: str = ""       # the hash of the interface it wrote, when ok


@dataclass
class Result:
    """One check: the messages for each file they are about (absolute
    paths), and the files whose interface was written (or tried)."""
    diagnostics: dict[str, list[Diagnostic]] = field(default_factory=dict)
    emitted: list[str] = field(default_factory=list)
    failure: str | None = None  # poc could not be run
    # nothing the check reads has changed since the last one: poc was not
    # run, and the module's own messages are those of that check
    unchanged: bool = False
    # stopped by Project.cancel: no messages, and nothing remembered of it
    cancelled: bool = False


class PocNotFound(Exception):
    pass


class Cancelled(Exception):
    """A check stopped because Project.cancel said so (E6)."""


# The first line of a file written by Project.interface_file; pocls never
# checks a file that starts with it.
INTERFACE_MARK = "(* pocls: "


def _remove_stale_scratch(cache_root: str) -> None:
    """Removes the scratch directories, under any of the cache's keys, of
    pocls processes that are gone (killed before they could remove their
    own)."""
    try:
        bases = os.listdir(cache_root)
    except OSError:
        return
    for base in bases:
        try:
            names = os.listdir(os.path.join(cache_root, base))
        except OSError:
            continue
        for name in names:
            m = re.fullmatch(r"scratch-(\d+)", name)
            if not m or int(m.group(1)) == os.getpid():
                continue
            try:
                os.kill(int(m.group(1)), 0)
            except ProcessLookupError:
                shutil.rmtree(os.path.join(cache_root, base, name), ignore_errors=True)
            except OSError:
                pass  # alive, someone else's


def _library_modules(path: str) -> list[str]:
    """The modules of the library whose .library file is at path (its
    "module M KEY" lines)."""
    try:
        with open(path, "rb") as f:
            lines = positions.decode(f.read()).splitlines()
    except OSError:
        return []
    return [w[1] for w in (line.split() for line in lines) if len(w) >= 2 and w[0] == "module"]


def _file_hash(path: str) -> str | None:
    try:
        with open(path, "rb") as f:
            return _hash(f.read())
    except OSError:
        return None


# Directory listings, each with the directory's modification time when
# it was listed: completion in an IMPORT list and every query of the
# project's modules list the same directories again and again.
_listings: dict[str, tuple[int, list[str]]] = {}

# A listing made this soon after its directory changed is not kept: a
# file added within the same tick of a coarse clock would not change the
# time (ns).
_RECENT = 2_000_000_000


def file_stamp(path: str) -> tuple[int, int, int] | None:
    """What says whether the file at path has changed: its modification
    time, size and inode; None if it cannot be read or changed too
    recently for its time to tell (_RECENT)."""
    try:
        st = os.stat(path)
    except OSError:
        return None
    if time.time_ns() - st.st_mtime_ns < _RECENT:
        return None
    return (st.st_mtime_ns, st.st_size, st.st_ino)


def _listdir(d: str) -> list[str]:
    """d's names, sorted; none if it cannot be read."""
    try:
        mtime = os.stat(d).st_mtime_ns
        kept = _listings.get(d)
        if kept is not None and kept[0] == mtime:
            return kept[1]
        names = sorted(os.listdir(d))
    except OSError:
        _listings.pop(d, None)
        return []
    if time.time_ns() - mtime >= _RECENT:
        _listings[d] = (mtime, names)
    else:
        _listings.pop(d, None)
    return names


def _poc_stamp(poc: str) -> str:
    """Which poc this is: its file, size and time, so that a poc
    reinstalled or rebuilt does not trust the interfaces an earlier one
    wrote. "" if it is not found."""
    found = shutil.which(poc)
    if found is None:
        return ""
    real = os.path.realpath(found)
    try:
        st = os.stat(real)
    except OSError:
        return ""
    return "%s %d %d" % (real, st.st_size, st.st_mtime_ns)


def _hash(*parts: bytes | str) -> str:
    h = hashlib.sha256()
    for p in parts:
        h.update(p.encode("utf-8", "surrogateescape") if isinstance(p, str) else p)
        h.update(b"\0")
    return h.hexdigest()


class Project:
    def __init__(self, root: str | None, cache_root: str, settings: Settings):
        self.root = root
        self.settings = settings
        self.open_texts: dict[str, str] = {}  # absolute path -> editor text
        self.cache_root = cache_root
        self._modules: dict[str, _ModuleState] = {}
        self._show_cache: dict[tuple[str, str, str], str] = {}
        # path -> the name index of its last check that gave one
        self.indexes: dict[str, name_index.Index] = {}
        # While set, a check asks it, before each interface it writes,
        # and while poc -check runs, whenever cancel_fd (the client's
        # input) can be read, whether to stop: a newer edit has made the
        # check useless (E6). An interface being written is not stopped.
        self.cancel: Callable[[], bool] | None = None
        self.cancel_fd: int | None = None
        self._configure()

    # -- directories

    def _configure(self) -> None:
        tag = _hash(self.root or "", self.settings.poc, *self.settings.arguments)[:16]
        self.base = os.path.join(self.cache_root, tag)
        self.sym_dir = os.path.join(self.base, "sym")
        self.scratch = os.path.join(self.base, "scratch-%d" % os.getpid())
        self.empty_dir = os.path.join(self.scratch, "empty")
        _remove_stale_scratch(self.cache_root)
        for d in (self.sym_dir, self.empty_dir):
            os.makedirs(d, exist_ok=True)
        self._modules.clear()
        self._show_cache.clear()
        self._stamp = _poc_stamp(self.settings.poc)
        self._modules_dirty = False
        self._interface_cache: dict[str, bool] = {}
        self._checked: dict[str, str] = {}  # path -> what its last check read
        self.library_dirs = self._library_dirs()
        self.has_index = self._has_index()
        self.indexes.clear()
        self._load_modules()

    # -- libraries

    def _poc_says(self, args: list[str]) -> str | None:
        """poc's standard output for args (with the settings' arguments), run
        in the root; None if it fails."""
        cwd = self.root if self.root and os.path.isdir(self.root) else self.empty_dir
        try:
            proc = subprocess.run([self.settings.poc] + self.settings.arguments + args,
                                  cwd=cwd, capture_output=True, timeout=self.settings.timeout)
        except (OSError, subprocess.TimeoutExpired):
            return None
        return positions.decode(proc.stdout) if proc.returncode == 0 else None

    def _has_index(self) -> bool:
        """Whether this poc writes a name index (-check -index)."""
        try:
            proc = subprocess.run([self.settings.poc, "-help"], cwd=self.empty_dir,
                                  capture_output=True, timeout=self.settings.timeout)
        except (OSError, subprocess.TimeoutExpired):
            return False
        said = positions.decode(proc.stdout + proc.stderr)
        return re.search(r"^\s*-index\b", said, re.M) is not None

    def _library_dirs(self) -> list[str]:
        """Where poc looks for a module in a library, in order: for each
        directory of its library path, <dir>/<triple>/<model>, after
        <model>-g under -g. A module is a library's when one of them has
        its .owner file (Libraries.FindOwner). Sets library_args, what
        poc is given for its library path: none, or one that leaves out
        the workspace's own libraries (_own_libraries)."""
        self.library_args: list[str] = []
        self.own_libraries: list[str] = []
        version = self._poc_says(["-version"])
        path = self._poc_says(["-print-library-path"])
        if version is None or path is None:
            return []
        m = re.search(r"^target ([^\s,]+).*size model -(\w+)", version, re.M)
        if not m:
            return []
        triple, model = m.groups()
        cwd = self.root or os.getcwd()
        models = [model + "-g", model] if "-g" in self.settings.arguments else [model]
        bases = [os.path.join(cwd, base) for base in path.splitlines() if base]
        own = self._own_libraries([os.path.join(b, triple, mo) for b in bases for mo in models])
        if own:
            self.own_libraries = sorted(own)
            self.library_args = ["-clear-library-path"]
            for i, base in enumerate(bases):
                farm = os.path.join(self.scratch, "library", str(i))
                if self._leave_out(base, farm, triple, models, own):
                    base = farm
                self.library_args += ["-library-path", base]
                bases[i] = base
        return [os.path.join(b, triple, mo) for b in bases for mo in models]

    def _workspace_dirs(self) -> list[str]:
        """The workspace's directories: its root and folders, and the
        directories of the import path within them."""
        roots = [os.path.abspath(d) for d in self.settings.workspace]
        dirs = list(roots)
        for d in self.env_import_path() + self.settings.import_path:
            d = os.path.abspath(d)
            if d not in dirs and any(d.startswith(r.rstrip(os.sep) + os.sep) for r in roots):
                dirs.append(d)
        return dirs

    def _own_libraries(self, library_dirs: list[str]) -> dict[str, list[str]]:
        """The libraries on the library path whose modules all have their
        sources in the workspace (a library's own checkout), each with its
        modules: poc is to take them from those sources, so that an edit
        to one reaches the modules that import it (E5)."""
        sources = {os.path.splitext(name)[0] for d in self._workspace_dirs()
                   for name in _listdir(d) if name.endswith(SOURCE_SUFFIXES)}
        own: dict[str, list[str]] = {}
        if not sources:
            return own
        for d in library_dirs:
            for name in _listdir(d):
                if not name.endswith(".library"):
                    continue
                modules = _library_modules(os.path.join(d, name))
                if modules and all(mod in sources for mod in modules):
                    own[name[:-len(".library")]] = modules
        return own

    def _leave_out(self, base: str, farm: str, triple: str, models: list[str],
                   own: dict[str, list[str]]) -> bool:
        """Makes farm a library directory like base, of links to its files,
        but without the libraries own; False, and none made, when base has
        none of them."""
        left = set()
        for library, modules in own.items():
            left.add(library + ".library")
            for mod in modules:
                left.update((mod + ".owner", mod + ".sym"))
        if not any(name in left for mo in models for name in _listdir(os.path.join(base, triple, mo))):
            return False
        for mo in models:
            d = os.path.join(base, triple, mo)
            to = os.path.join(farm, triple, mo)
            os.makedirs(to, exist_ok=True)
            for name in _listdir(d):
                if name not in left:
                    try:
                        os.symlink(os.path.join(d, name), os.path.join(to, name))
                    except FileExistsError:
                        pass
        return True

    def library_of(self, module: str) -> str | None:
        """The directory of the library that has module, None if none has
        it: there poc takes it from, never from its source."""
        for d in self.library_dirs:
            if os.path.isfile(os.path.join(d, module + ".owner")):
                return d
        return None

    def _is_library_source(self, path: str, text: str, library: str, module: str) -> bool:
        """Whether text, the source at path, is that of module in the library
        in the directory library: whether the interface poc writes from it
        is the library's, byte for byte."""
        lib_sym = _file_hash(os.path.join(library, module + ".sym"))
        if lib_sym is None:
            return False
        key = _hash(path, text, lib_sym)
        if key not in self._interface_cache:
            given = self._scratch_copy(path, text, "show") if path in self.open_texts else path
            out = os.path.join(self.scratch, "compare", key[:16])
            os.makedirs(out, exist_ok=True)
            try:
                self._run(["-output-dir", out, "-emit-interface", given], os.path.dirname(path))
            except (PocNotFound, subprocess.TimeoutExpired):
                return False
            self._interface_cache[key] = _file_hash(os.path.join(out, module + ".sym")) == lib_sym
            shutil.rmtree(out, ignore_errors=True)
        return self._interface_cache[key]

    def source_of(self, module: str, from_path: str | None) -> str | None:
        """The source to go to for module, imported by the module at
        from_path: as locate finds it, but for a library's module only one
        whose interface is the library's (not an older checkout, nor another
        module of the same name); None for another, so that definition goes
        to the library's interface."""
        src = self.locate(module, os.path.dirname(from_path) if from_path else None)
        library = self.library_of(module)
        if src is None or library is None:
            return src
        text = self.text_of(src)
        return src if text is not None and self._is_library_source(src, text, library, module) else None

    # -- the cache's keys, kept on disk so that a pocls started again does
    # not write every interface again. Only interfaces written without
    # errors are kept (a module with errors is tried again, so that its
    # messages are seen), each with the hash of the .sym it wrote: one
    # that another pocls (or another source of the module) has since
    # replaced is written again.

    def _modules_file(self) -> str:
        return os.path.join(self.base, "modules.json")

    def _read_modules_file(self) -> dict[str, dict]:
        try:
            with open(self._modules_file(), "rb") as f:
                data = json.loads(f.read())
        except (OSError, ValueError):
            return {}
        if not isinstance(data, dict) or data.get("version") != 1 or data.get("poc") != self._stamp:
            return {}
        modules = data.get("modules")
        return modules if isinstance(modules, dict) else {}

    def _load_modules(self) -> None:
        if not self._stamp:
            return
        for path, m in self._read_modules_file().items():
            if isinstance(m, dict) and isinstance(m.get("key"), str) and isinstance(m.get("sym"), str):
                self._modules[path] = _ModuleState(path, m["key"], True, m["sym"])

    def save_modules(self) -> None:
        """Writes the keys of the interfaces written since the last time,
        merged with what other pocls processes using the cache wrote."""
        if not self._modules_dirty or not self._stamp:
            return
        self._modules_dirty = False
        modules = self._read_modules_file()
        for path, state in self._modules.items():
            if state.ok and state.sym:
                modules[path] = {"key": state.key, "sym": state.sym}
            else:
                modules.pop(path, None)
        new = self._modules_file() + ".new-%d" % os.getpid()
        try:
            with open(new, "w", encoding="utf-8") as f:
                json.dump({"version": 1, "poc": self._stamp, "modules": modules}, f)
            os.replace(new, self._modules_file())
        except OSError:
            try:
                os.remove(new)
            except OSError:
                pass

    def reconfigure(self, settings: Settings) -> None:
        self.close()
        self.settings = settings
        self._configure()

    def close(self) -> None:
        shutil.rmtree(self.scratch, ignore_errors=True)

    def env_import_path(self) -> list[str]:
        return [d for d in os.environ.get("POC_IMPORT_PATH", "").split(":") if d]

    def search_dirs(self, from_dir: str | None) -> list[str]:
        """Where a module's source is looked for, as poc looks for it: the
        importing module's directory (poc's current directory), then the
        import path."""
        dirs = [from_dir] if from_dir else []
        return dirs + self.env_import_path() + self.settings.import_path

    def _path_args(self) -> list[str]:
        args = self.library_args + ["-clear-import-path", "-import-path", self.sym_dir]
        for d in self.env_import_path() + self.settings.import_path:
            args += ["-import-path", d]
        return args

    # -- texts

    def text_of(self, path: str) -> str | None:
        if path in self.open_texts:
            return self.open_texts[path]
        try:
            with open(path, "rb") as f:
                return positions.decode(f.read())
        except OSError:
            return None

    def importable(self, from_dir: str | None) -> dict[str, str]:
        """The modules a module in from_dir can import, as poc finds them,
        each with where: a library's (its .owner), a source in from_dir or
        on the import path, or an interface (.sym) on the import path."""
        found: dict[str, str] = {}
        for d in self.library_dirs:
            for name in _listdir(d):
                if name.endswith(".owner"):
                    found.setdefault(name[:-len(".owner")], d)
        import_path = self.env_import_path() + self.settings.import_path
        for d in ([from_dir] if from_dir else []) + import_path:
            for name in _listdir(d):
                stem, suffix = os.path.splitext(name)
                if suffix in SOURCE_SUFFIXES or (suffix == ".sym" and d in import_path):
                    found.setdefault(stem, os.path.join(d, name))
        for path in self.open_texts:
            if os.path.dirname(path) == from_dir and path.endswith(SOURCE_SUFFIXES):
                found.setdefault(os.path.splitext(os.path.basename(path))[0], path)
        return found

    def locate(self, module: str, from_dir: str | None) -> str | None:
        """The source of module, an open one first."""
        candidates = [os.path.join(d, module + s) for d in self.search_dirs(from_dir)
                      for s in SOURCE_SUFFIXES]
        for c in candidates:
            if os.path.abspath(c) in self.open_texts:
                return os.path.abspath(c)
        for c in candidates:
            if os.path.isfile(c):
                return os.path.abspath(c)
        return None

    # -- running poc

    def _run(self, args: list[str], cwd: str, cancellable: bool = False) -> subprocess.CompletedProcess:
        command = [self.settings.poc] + self.settings.arguments + self._path_args() + args
        if cancellable and self.cancel is not None and self.cancel_fd is not None:
            return self._run_cancellable(command, cwd)
        try:
            return subprocess.run(command, cwd=cwd, capture_output=True,
                                  timeout=self.settings.timeout)
        except FileNotFoundError as e:
            raise PocNotFound(self.settings.poc) from e

    def _run_cancellable(self, command: list[str], cwd: str) -> subprocess.CompletedProcess:
        """subprocess.run's, but poc is killed, and Cancelled raised, when
        self.cancel says so, asked whenever self.cancel_fd can be read."""
        try:
            proc = subprocess.Popen(command, cwd=cwd, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        except FileNotFoundError as e:
            raise PocNotFound(self.settings.poc) from e
        out_fd, err_fd = proc.stdout.fileno(), proc.stderr.fileno()
        out: dict[int, list[bytes]] = {out_fd: [], err_fd: []}
        open_fds = [out_fd, err_fd]
        deadline = time.monotonic() + self.settings.timeout
        try:
            while open_fds:
                left = deadline - time.monotonic()
                if left <= 0:
                    raise subprocess.TimeoutExpired(command, self.settings.timeout)
                ready, _, _ = select.select(open_fds + [self.cancel_fd], [], [], left)
                for fd in ready:
                    if fd == self.cancel_fd:
                        if self.cancel():
                            raise Cancelled()
                        continue
                    data = os.read(fd, 65536)
                    if data:
                        out[fd].append(data)
                    else:
                        open_fds.remove(fd)
            returncode = proc.wait(max(0.0, deadline - time.monotonic()))
        except BaseException:
            proc.kill()
            proc.wait()
            raise
        finally:
            proc.stdout.close()
            proc.stderr.close()
        return subprocess.CompletedProcess(command, returncode, b"".join(out[out_fd]),
                                           b"".join(out[err_fd]))

    def _scratch_copy(self, path: str, text: str, purpose: str) -> str:
        """text written under path's own file name in a directory of its own."""
        d = os.path.join(self.scratch, purpose, _hash(path)[:16])
        os.makedirs(d, exist_ok=True)
        copy = os.path.join(d, os.path.basename(path))
        with open(copy, "wb") as f:
            f.write(positions.encode(text))
        return copy

    def _collect(self, output: bytes, names: dict[str, str], cwd: str, result: Result) -> None:
        """Adds poc's messages to result, each under the absolute path of the
        file it is about; names maps the file names poc was given to it."""
        for d in parse_output(positions.decode(output)):
            d.file = self._real(d.file, names, cwd)
            for note in d.notes:
                note.file = self._real(note.file, names, cwd)
            result.diagnostics.setdefault(d.file, []).append(d)

    def _real(self, file: str, names: dict[str, str], cwd: str) -> str:
        if file in names:
            return names[file]
        full = os.path.abspath(os.path.join(cwd, file))
        return names.get(full, full)

    # -- interfaces

    def _write_interfaces(self, path: str, text: str, result: Result,
                          chain: tuple[str, ...], done: set[str],
                          read: dict[str, str] | None = None) -> None:
        """Writes the interfaces of the modules path's text imports, those
        they import first. read, if given, gets the interface file poc will
        read for each module imported, directly or not."""
        header = oberon.header(text)
        from_dir = os.path.dirname(path)
        for imp in header.imports:
            library = self.library_of(imp.module)
            if library is not None:  # poc takes it from the library
                if read is not None:
                    read.setdefault(imp.module, os.path.join(library, imp.module + ".sym"))
                continue
            src = self.locate(imp.module, from_dir)
            if src is None:
                self._drop_stale(imp.module)
            if read is not None and imp.module not in read:
                read[imp.module] = self._sym_of(imp.module, src)
            if src is None or src in chain or src in done or src == path:
                continue
            done.add(src)
            src_text = self.text_of(src)
            if src_text is None:
                continue
            self._write_interfaces(src, src_text, result, chain + (src,), done, read)
            self._emit(src, src_text, result)

    def imported_sources(self, path: str) -> set[str]:
        """The sources of the modules the module at path imports, directly
        or not, whose interfaces pocls writes: those whose edits change
        what its check reads."""
        found: set[str] = set()
        todo = [path]
        while todo:
            p = todo.pop()
            text = self.text_of(p)
            if text is None:
                continue
            for imp in oberon.header(text).imports:
                if self.library_of(imp.module) is not None:
                    continue
                src = self.locate(imp.module, os.path.dirname(p))
                if src is not None and src not in found and src != path:
                    found.add(src)
                    todo.append(src)
        return found

    def _drop_stale(self, module: str) -> None:
        """Removes the cache's interface of module, whose source is not
        found, if it was written from a source pocls can no longer reach:
        one deleted, or in no directory pocls searches (a workspace folder
        that has gone, E4). poc then says the module is unknown, or reads
        another interface on the import path (B9). An interface the cache
        holds with no record of its source, or written from a source that
        is still there, is kept: another pocls sharing the cache may have
        written it from a source this one does not see, and would write it
        again at its next check if removed."""
        sym = os.path.join(self.sym_dir, module + ".sym")
        if not os.path.isfile(sym):
            return
        sym_hash = _file_hash(sym)
        records = {path: m.get("sym") for path, m in self._read_modules_file().items() if isinstance(m, dict)}
        records.update((path, state.sym) for path, state in self._modules.items() if state.ok)
        written_from = [path for path, h in records.items()
                        if h == sym_hash and os.path.basename(path) in [module + s for s in SOURCE_SUFFIXES]]
        if not written_from:
            return
        searched = {os.path.abspath(d) for d in
                    ([self.root] if self.root else []) + [os.path.dirname(p) for p in self.open_texts]
                    + self.env_import_path() + self.settings.import_path}
        if any(path in self.open_texts or (os.path.dirname(path) in searched and os.path.isfile(path))
               for path in written_from):
            return
        try:
            os.remove(sym)
        except OSError:
            return
        for path in written_from:
            self._modules[path] = _ModuleState(path, "", False)
        self._modules_dirty = True
        self._show_cache.clear()

    def _sym_of(self, module: str, src: str | None) -> str:
        """The interface poc reads for module: the one pocls writes when
        its source is found; else the first on poc's import path, as
        _path_args gives it (the cache, then the import path), since poc
        runs in a scratch directory with nothing else in it; else none
        (the cache's, which is not there)."""
        cached = os.path.join(self.sym_dir, module + ".sym")
        if src is not None:
            return cached
        for d in [self.sym_dir] + self.env_import_path() + self.settings.import_path:
            given = os.path.join(d, module + ".sym")
            if os.path.isfile(given):
                return given
        return cached

    def forget_check(self, path: str) -> None:
        """The next check of path runs poc even if nothing has changed."""
        self._checked.pop(path, None)

    def _dependency_key(self, text: str) -> str:
        """text, and the interfaces of what it imports: a library's, or those
        now in the cache."""
        parts: list[bytes | str] = [text]
        for imp in oberon.header(text).imports:
            sym = os.path.join(self.library_of(imp.module) or self.sym_dir, imp.module + ".sym")
            try:
                with open(sym, "rb") as f:
                    parts += [imp.module, f.read()]
            except OSError:
                parts += [imp.module, b""]
        return _hash(*parts)

    def _emit(self, path: str, text: str, result: Result) -> None:
        key = self._dependency_key(text)
        name = oberon.header(text).name
        sym = os.path.join(self.sym_dir, name + ".sym") if name else None
        state = self._modules.get(path)
        if state is not None and state.key == key:
            if not state.ok or sym is None or _file_hash(sym) == state.sym:
                return
        if self.cancel is not None and self.cancel():
            raise Cancelled()
        if path in self.open_texts:
            given = self._scratch_copy(path, text, "emit")
        else:
            given = path
        proc = self._run(["-output-dir", self.sym_dir, "-emit-interface", given], self.empty_dir)
        result.diagnostics.setdefault(path, [])
        self._collect(proc.stderr, {given: path}, self.empty_dir, result)
        result.emitted.append(path)
        ok = proc.returncode == 0
        self._modules[path] = _ModuleState(path, key, ok, (_file_hash(sym) or "") if ok and sym else "")
        self._modules_dirty = True
        self._show_cache.clear()

    # -- the commands

    def check(self, path: str) -> Result:
        """Checks the module at path (its editor text if it is open), first
        writing the interfaces it needs."""
        result = Result()
        text = self.text_of(path)
        if text is None:
            result.failure = "cannot read " + path
            return result
        read: dict[str, str] = {}
        try:
            try:
                self._write_interfaces(path, text, result, (path,), set(), read)
            finally:
                self.save_modules()
            parts: list[bytes | str] = [text, str(self.settings.strict)]
            for module in sorted(read):
                parts += [module, read[module], _file_hash(read[module]) or ""]
            key = _hash(*parts)
            if self._checked.get(path) == key:
                result.unchanged = True
                return result
            self._checked.pop(path, None)
            copy = self._scratch_copy(path, text, "check")
            cwd = os.path.dirname(copy)
            strict = ["-strict"] if self.settings.strict else []
            indexing = ["-index"] if self.has_index else []
            proc = self._run(strict + ["-check"] + indexing + [os.path.basename(copy)], cwd,
                             cancellable=True)
        except Cancelled:
            result.cancelled = True
            return result
        except PocNotFound as e:
            result.failure = "poc not found: %s" % e
            return result
        except subprocess.TimeoutExpired:
            result.failure = "poc took longer than %g s" % self.settings.timeout
            return result
        result.diagnostics.setdefault(path, [])
        self._collect(proc.stderr, {os.path.basename(copy): path, copy: path}, cwd, result)
        if proc.returncode not in (0, 1) and not result.diagnostics[path]:
            message = positions.decode(proc.stderr).strip() or "poc exited with status %d" % proc.returncode
            result.diagnostics[path].append(Diagnostic(path, 1, 1, "error", "poc failed: " + message))
        else:
            self._checked[path] = key
            found = name_index.parse(positions.decode(proc.stdout), text, path) if self.has_index else None
            if found is not None:
                found.errors = any(d.severity == "error" for d in result.diagnostics[path])
                self.indexes[path] = found
        return result

    def index_of(self, path: str, text: str) -> name_index.Index | None:
        """The name index of path's last check, if it was made from text."""
        found = self.indexes.get(path)
        return found if found is not None and found.text == text else None

    # -- the project's modules, for references across them

    def sources(self) -> list[str]:
        """The project's module sources: those in the root, in the
        directories of the open modules and on the import path (where poc
        looks for an imported module's source), and the open ones."""
        dirs = ([self.root] if self.root else []) + [os.path.dirname(p) for p in self.open_texts]
        dirs += self.env_import_path() + self.settings.import_path
        found: dict[str, None] = dict.fromkeys(self.open_texts)
        seen: set[str] = set()
        for d in dirs:
            d = os.path.abspath(d)
            if d in seen:
                continue
            seen.add(d)
            for name in _listdir(d):
                path = os.path.join(d, name)
                if name.endswith(SOURCE_SUFFIXES) and os.path.isfile(path):
                    found.setdefault(path, None)
        return list(found)

    def module_key(self, module: str, from_path: str | None):
        """Which module poc takes for module, imported by the module at
        from_path: ("library", module) for a library's, the path of its
        source, or ("none", module) when it has none."""
        if self.library_of(module) is not None:
            return ("library", module)
        return self.locate(module, os.path.dirname(from_path) if from_path else None) or ("none", module)

    def users_of(self, key) -> list[str]:
        """The sources of the project's modules that import the module key
        (as module_key gives it) directly or through others, and its own
        source: those that can name what it declares."""
        imports: dict[str, list] = {}
        for path in self.sources():
            text = self.text_of(path)
            if text is not None:
                imports[path] = [self.module_key(imp.module, path)
                                 for imp in oberon.header(text).imports]
        reached = {key}
        users = [key] if isinstance(key, str) and key in imports else []
        grew = True
        while grew:
            grew = False
            for path, keys in imports.items():
                if path not in reached and any(k in reached for k in keys):
                    reached.add(path)
                    users.append(path)
                    grew = True
        return users

    def index_for(self, path: str) -> name_index.Index | None:
        """The name index of the module at path (its editor text if it is
        open), checking it if the last check was not of this text; its
        messages are not kept."""
        text = self.text_of(path)
        if text is None or not self.has_index:
            return None
        found = self.index_of(path, text)
        if found is None:
            self.forget_check(path)
            self.check(path)
            found = self.index_of(path, text)
        return found

    def show_module(self, module: str, from_path: str | None) -> str | None:
        """poc -show-module's text for module, None if poc finds none."""
        if from_path is not None:
            text = self.text_of(from_path)
            if text is not None:
                try:
                    self._write_interfaces(from_path, text, Result(), (from_path,), set())
                    self.save_modules()
                except (PocNotFound, subprocess.TimeoutExpired):
                    return None
        # Keyed by the interface poc reads, which another pocls sharing the
        # cache may rewrite; a failure is not kept, so the next hover asks
        # poc again.
        from_dir = os.path.dirname(from_path) if from_path else ""
        library = self.library_of(module)
        sym = (os.path.join(library, module + ".sym") if library is not None
               else self._sym_of(module, self.locate(module, from_dir or None)))
        key = (module, from_dir, _file_hash(sym) or "")
        if key in self._show_cache:
            return self._show_cache[key]
        try:
            proc = self._run(["-show-module", module], self.empty_dir)
        except (PocNotFound, subprocess.TimeoutExpired):
            return None
        if proc.returncode != 0:
            return None
        shown = self._show_cache[key] = positions.decode(proc.stdout)
        return shown

    def interface_file(self, module: str, from_path: str | None) -> tuple[str, str] | None:
        """A read-only file holding module's interface, as poc -show-module
        prints it, for a module with no source to go to (one from a
        library): (its path, its text), None if poc finds no module."""
        shown = self.show_module(module, from_path)
        if shown is None:
            return None
        text = INTERFACE_MARK + "%s's interface, from poc -show-module; its source was not found. *)\n%s" % (
            module, shown)
        d = os.path.join(self.base, "interfaces",
                         _hash(os.path.dirname(from_path) if from_path else "")[:16])
        path = os.path.join(d, module + ".Def")
        try:
            with open(path, "rb") as f:
                if positions.decode(f.read()) == text:
                    return path, text
        except OSError:
            pass
        os.makedirs(d, exist_ok=True)
        new = path + ".new-%d" % os.getpid()
        with open(new, "wb") as f:
            f.write(positions.encode(text))
        os.chmod(new, 0o444)
        os.replace(new, path)
        return path, text


def _interface_declarations(interface: str, name: str):
    """Each line of poc -show-module's text that declares name, as (line
    index, the line, its section keyword or None, the name's column)."""
    section = None
    pattern_decl = re.compile(r"^(\s+)(" + re.escape(name) + r")[*-]?\s*[,:=]")
    pattern_proc = re.compile(r"^\s+PROCEDURE\s*(?:\([^)]*\)\s*)?(" + re.escape(name) + r")[*-]?\s*[(;:]")
    for i, line in enumerate(interface.splitlines()):
        stripped = line.strip()
        if stripped in ("CONST", "TYPE", "VAR"):
            section = stripped
            continue
        m = pattern_proc.match(line)
        if m:
            yield i, line, None, m.start(1)
            continue
        m = pattern_decl.match(line)
        if m:
            yield i, line, section, m.start(2)


_PROCEDURE = re.compile(r"^\s+PROCEDURE\s*(\w+)[*-]?")


def interface_names(interface: str) -> list[tuple[str, str, str]]:
    """The names poc -show-module's text declares, as (name, CONST, TYPE,
    VAR or PROCEDURE, the declaration as written there, without its ";").
    Type-bound procedures, named through their receiver's type, are left
    out."""
    out = []
    section = None
    for line in interface.splitlines():
        stripped = line.strip()
        if stripped in _COUNTED:
            section = stripped
            continue
        m = _PROCEDURE.match(line)
        if m:
            section = None
            out.append((m.group(1), "PROCEDURE", stripped.rstrip(";")))
            continue
        if not line.startswith("    "):
            section = None
            continue
        if section is not None and _DECLARED.match(line):
            names = re.split(r"[:=]", stripped, maxsplit=1)[0]
            for name in re.findall(r"\w+", names):
                out.append((name, section, stripped.rstrip(";")))
    return out


SUMMARY_LINES = 24   # an interface this long or shorter is shown whole
SUMMARY_NAMES = 8    # names listed for each CONST, TYPE or VAR section
SUMMARY_PROCEDURES = 20

_DECLARED = re.compile(r"^\s+(\w+)[*-]?\s*[,:=]")


_COUNTED = {"CONST": ("constant", "constants"), "TYPE": ("type", "types"),
            "VAR": ("variable", "variables")}


def count_interface(interface: str) -> str:
    """How many constants, types, variables and procedures poc
    -show-module's text declares: "67 constants, 4 types, 4 procedures"."""
    counts = {"CONST": 0, "TYPE": 0, "VAR": 0, "PROCEDURE": 0}
    section = None
    for line in interface.splitlines():
        stripped = line.strip()
        if stripped in _COUNTED:
            section = stripped
        elif stripped.startswith("PROCEDURE"):
            section = None
            counts["PROCEDURE"] += 1
        elif section is not None and line.startswith("    ") and _DECLARED.match(line):
            counts[section] += 1
        elif not line.startswith("    "):
            section = None
    words = dict(_COUNTED, PROCEDURE=("procedure", "procedures"))
    parts = ["%d %s" % (n, words[k][n != 1]) for k, n in counts.items() if n]
    return ", ".join(parts) if parts else "nothing exported"


def summarize_interface(interface: str) -> str:
    """poc -show-module's text for a hover. Its first line, all that
    some clients show at once, also says how many of each kind of name
    the module exports. The rest is the text whole if short; else each
    CONST, TYPE and VAR section as one line of its names (the first few,
    and how many), and the procedures' headings (the first
    SUMMARY_PROCEDURES)."""
    lines = interface.rstrip("\n").splitlines()
    if lines and lines[0].startswith("MODULE "):
        lines[0] += "  (* %s *)" % count_interface(interface)
    if len(lines) <= SUMMARY_LINES:
        return "\n".join(lines)
    out: list[str] = []
    section: list | None = None   # [keyword, names]
    procedures = 0

    def close() -> None:
        nonlocal section
        if section is not None:
            keyword, names = section
            shown = ", ".join(names[:SUMMARY_NAMES])
            if len(names) > SUMMARY_NAMES:
                shown += ", \u2026 (* %d in all *)" % len(names)
            out.append("  %s %s" % (keyword, shown))
            section = None

    for line in lines:
        stripped = line.strip()
        if stripped in ("CONST", "TYPE", "VAR"):
            close()
            section = [stripped, []]
            continue
        if section is not None:
            m = _DECLARED.match(line)
            if m and line.startswith("    "):
                section[1].append(m.group(1))
                continue
            close()
        if stripped.startswith("PROCEDURE"):
            procedures += 1
            if procedures > SUMMARY_PROCEDURES:
                continue
        elif stripped.startswith("END ") and procedures > SUMMARY_PROCEDURES:
            out.append("  (* and %d more procedures *)" % (procedures - SUMMARY_PROCEDURES))
        out.append(line)
    close()
    return "\n".join(out)


def declaration_in_interface(interface: str, name: str) -> str | None:
    """The declaration of name in poc -show-module's text, under the
    keyword of its section: "PROCEDURE P*(x: INTEGER): INTEGER;" or
    "CONST\\n  max* = 10;"."""
    for _, line, section, _ in _interface_declarations(interface, name):
        stripped = line.strip()
        return "%s %s" % (section, stripped) if section else stripped
    return None


def declaration_position(interface: str, name: str) -> tuple[int, int] | None:
    """Where name is declared in poc -show-module's text: (line, column),
    both 0-based, the column in characters."""
    for i, _, _, column in _interface_declarations(interface, name):
        return i, column
    return None
