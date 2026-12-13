# pocls - a language server for Oberon-2 that uses poc

This software is developed with the aid of AI.

pocls is a language server (LSP) for Oberon-2. It uses `poc`, the
Peaseblossom Oberon-2 compiler, to check the modules being edited, so an
editor shows poc's own errors as you type, and it reads the interfaces of
imported modules from poc.

This is D1, the first stage in `PLAN.md`: a wrapper that runs
poc. It needs only Python 3.9 or later (no other packages) and an
installed `poc`; it changes nothing in poc.

## What it does

- **Diagnostics.** Every open module is checked with `poc -check` when it
  is opened, after each change (once typing pauses) and when it is saved.
  poc's notes become related information. A module's text in the editor
  is what is checked, saved or not, and a module that imports it sees
  that text as well: the interfaces of imported modules whose source is in
  the project are written by pocls itself, from the editor's text when the
  module is open. Errors in an imported module that is not open are shown
  in that module's file. A module that a library on poc's library path
  has is taken from the library, as poc takes it, even when its source is
  in the project. After an edit, poc runs again only on the open modules
  whose text, or an interface they read, has changed: an edit inside a
  procedure body checks that module alone. A check still running when
  the module, or a module it imports, is edited again is stopped, and
  the new text checked instead.
- **Hover.** On `M.x`, x's declaration as poc reports M's interface
  (`poc -show-module`); on a module name, its interface, summed up when
  it is long (each CONST, TYPE and VAR section as a line of names, and
  the procedures' headings); on a name of the module's own, its
  declaration as written.
- **Go to definition.** A module name goes to its source; `M.x` goes to
  x's declaration in M's source; a name of the module's own goes to the
  declaration nearest the position (by text, so a parameter or a record
  field is not found). A library's module goes to its source when the
  source found (beside the module, then on the import path) is the one
  the library was built from; otherwise, or with no source, as for `Out`
  from poc's own library, to a read-only `M.Def` file holding its
  interface as `poc -show-module` prints it, written under the cache
  directory; pocls never checks that file.
- **Outline** (document symbols): constants, types, variables and
  procedures, nested procedures under the one that holds them, and
  each record's fields, with their types, under the type, variable or
  field declared with it (by pocls's scanner; below, by poc). While a
  procedure is being written, it still ends at its `END P`, and the
  procedures after it stay in the outline.
- **Workspace symbols**: the top-level declarations of the project's
  modules (those in the root, in the open modules' directories and on
  the import path): each module, its constants, types, variables and
  procedures, and its type-bound procedures under their receiver's type
  (`Fill.Box`); also the records' fields and the constants, types and
  procedures declared inside procedures, under what contains them
  (`Inner.Outer`). A query matches a name with its letters in order, in
  any case. They come from pocls's scanner, so a query never waits on
  poc and a module that does not parse has them too; below, by poc. In Emacs, `M-x xref-find-apropos` (`C-M-.`).
- **Completion**: after `M.`, the names the imported module `M` exports,
  from its interface (`SYSTEM.`'s too); after `x.`, where `x` is a
  variable or a parameter of a record type or a pointer to one, its
  fields and type-bound procedures, its base types' included, also after
  selectors (`x.next^.box.`, `a[i, j].`, `s(Box).`), on one line or
  several (but a name does not join a `.` left at the end of the line
  above it), and inside `WITH x: T DO` those of `T`; in the IMPORT list, the modules that can be
  imported (the libraries', and those in the module's directory and on
  the import path); elsewhere the names in scope at the position, the
  innermost first: the enclosing procedures' parameters and
  declarations, the module's, the imported modules, poc's predeclared
  names and the keywords. None in a comment or a string, and only those
  with the letters of the part already written, in order, in any case
  (`cal` gives `countAll` and `CARDINAL`). It comes from
  pocls's scanner, so it works while the text is half typed. In Emacs,
  `completion-at-point` (`C-M-i`).
- **Signature help**: while the arguments of a call are typed, the
  called procedure's heading, with the parameter being typed marked:
  for a procedure of the module, of an imported module (`M.P(`), a
  type-bound procedure (`x.P(`), or a variable or field of a procedure
  type, or a predeclared one (`INC(`, `SYSTEM.MOVE(`: each of its
  forms, the one with the parameter being typed shown). It comes from
  the text, as completion does. In Emacs, eglot shows it in the echo
  area through eldoc.

With a poc that writes a name index (`poc -help` lists `-index`; poc
0.20.0 or later), pocls asks for one with each check of
an open module and uses it while the text is the one checked:

- **Go to definition** and **hover** are exact: a parameter, a local
  name and a global of the same name are told apart. Definition goes
  from a field or a type-bound procedure (`x.f`, `x.P()`) to its
  declaration, in another module's source too (by that module's index,
  poc checking it first if need be) or its interface. Hover shows
  parameters, fields and local names too, saying which procedure or
  record they belong to, and a record that a type, variable or field
  declares as it is written, to its `END` (its base type, fields and
  comments; a long one cut short). A name another module declares,
  `M.x` or a field of one of M's records, is described from M's source
  the same way, by M's index (poc checking M first if need be), with
  M named; from M's interface when M has no source (a library's).
- **Find references**: within the module for its local names; for a
  module's global names, a record's fields and its type-bound
  procedures, across the project's modules that can name them: those
  that import the module, directly or through others, in the root
  directory, the directories of the open modules and on the import path.
  pocls checks those that are not open (one `poc -check -index` each)
  while the editor is idle, after it starts and when a module is opened
  or closed, and again only when they change; one it has not reached
  yet is checked when a request needs it. A request that comes while
  one is being checked waits for that run only. pocls asks the editor
  to tell it of the sources changed on disk (`workspace/didChangeWatchedFiles`,
  which eglot does), those in the workspace and on the import path, so
  that a module changed by something else (`git checkout`, another
  editor) is checked again, and the open modules with it.
- **Outline**: a procedure, the module and a record end where poc says
  they do, and each record's fields, with their types, are under the
  type, variable or field declared with it (a pointer's or an array's
  record too), from poc once it has checked the module's text, and
  from pocls's scanner after an edit until then.
- **Workspace symbols**: the fields and inner declarations come from
  poc's index of a module's current text when there is one, and from
  pocls's scanner otherwise (an edit not checked yet, a module not
  reached yet by the indexing while idle).
- **Document highlights**: each place in the module naming the same
  thing.
- **Rename**, of a name not exported, a field's included, within its
  module; a procedure's name after its `END` too. A type-bound procedure
  is renamed with those it overrides and those that override it, when
  poc's index says which they are (format 2). It is refused for an
  exported name, a name from another module, an import, a type-bound
  procedure that is exported or overrides one another module declares,
  a parameter of a forward-declared procedure, a new name that is
  already one in the module or a member of a base type of the record
  (an imported base's from its interface, though the module never names
  it), and when the module has errors.
- **Rename across the project**, a command of its own
  (`pocls.renameAcrossProject`, by `workspace/executeCommand`): a name,
  exported or not, renamed in every module of the project that names it
  (those references find), from its declaration or any use of it; a
  type-bound procedure with the project's procedures that override it or
  that it overrides, in any module. Its one argument is an object with
  `textDocument`, `position` and `newName`, as rename's; with `preview`
  true pocls answers `{name, newName, modules: [{uri, path, count}],
  places, edit}` and changes nothing; otherwise it sends the edit by
  `workspace/applyEdit`, to be confirmed when the editor can ask
  (`changeAnnotations`, `needsConfirmation`), and refuses it if
  `expect`, the `places` of a preview, no longer holds. It is refused
  when a module that may name it has errors or does not parse (one
  whose text has neither the name nor, for a field or type-bound
  procedure, the new name, cannot, and is passed over), for a
  name declared in a library or a module whose source pocls does not
  find, for a type-bound procedure that overrides one of those, and for
  a new name the modules that declare it already have, or a member's
  name a module naming it declares, a base type of its record has, or
  an extension of its record declares in another module of the
  project. Code outside the project, such as
  another program importing the module, is not seen. In Emacs,
  `oberon-pocls.el` binds it to `C-c C-r`, and lists the modules and
  asks first.

A module that does not parse has no index; then, and with an older poc,
pocls uses the guesses above, and references, highlights and rename give
nothing. Completion and signature help are not done; `PLAN.md` says what is
left.

## Installing

    make check                      # optional: runs the tests (needs poc)
    make install                    # into ~/.local (bin/pocls, lib/pocls)
    sudo make install PREFIX=/usr/local

or run `bin/pocls` straight from this directory. `pocls --version` prints
the version; `pocls --log FILE` writes a log of what it does, the poc runs
and their times included.

### poclso

poclso, the same server written in Oberon-2 (`poclso/`), is built with
poc (0.20.0 or later) under `-OC`, from these libraries installed for
`-OC` in `~/.local/lib/poc` (`POCLIBDIR`):

| Library    | Modules                                    | Installed by, in its repository  |
|------------|--------------------------------------------|----------------------------------|
| ropes      | `Ropes`, `RopeTables`                      | `make -f pocGNUmakefile install` |
| pounix     | `UnixFiles`, `UnixProcesses`, `UnixErrors` | `make install`                   |
| podatetime | `Clocks`                                   | `make install`                   |
| pounicode  | `Utf8`                                     | `make install`                   |
| pojson     | `Json` (with `Json.Writer`)                | `make install`                   |
| argparser  | `ArgParser`                                | `make -f pocGNUmakefile install` |

`StopRequests` and `Platform` come with poc. Then:

    cd poclso
    make                            # build/poclso
    make check                      # optional: its unit tests and test_server.py
    make install                    # into ~/.local/bin (PREFIX=... to change)

Libraries installed elsewhere are named with `POCLIBDIR=DIR`, the only
library path the build uses (`POC_LIBRARY_PATH` is ignored). poclso
takes pocls's command line and settings, and shares its cache.

## Configuration

Settings can be given in three places, each overriding the one before:
`.pocls.json` in the root of the workspace, the client's
`initializationOptions`, and the client's `pocls` settings
(`workspace/didChangeConfiguration`).

| Setting      | Default            | Meaning                                          |
|--------------|--------------------|--------------------------------------------------|
| `poc`        | `"poc"`            | the poc to run                                   |
| `importPath` | `[]`               | directories of source and `.sym` files, relative to the root |
| `arguments`  | `[]`               | more arguments for poc, e.g. `["-OC"]`           |
| `strict`     | `false`            | check the open modules with `-strict`            |
| `debounceMs` | `300`              | how long typing must pause before a check        |
| `timeout`    | `60`               | seconds a poc run may take                       |
| `indexInBackground` | `true`      | check the project's modules that are not open while idle, for references and rename (with a poc that has `-index`) |
| `cacheDir`   | `~/.cache/pocls`   | where interfaces are written (`$XDG_CACHE_HOME/pocls` when set) |

`strict` reports each of poc's extensions to the report (variable
initializers, `HUGEINT`, `ASSERT` and the others) as an error in the
modules you are editing. As with `poc -strict`, the modules they import
are not held to it: their interfaces are written without it, so a module
kept to the report can still import one that is not. A `-strict` given
in `arguments` is taken as `strict`.

The interfaces pocls writes, and what each was written from, are kept
in the cache directory, so a pocls started again (a new Emacs, eglot
reconnecting) writes only those whose source, or an interface they
import, has changed since (a library rebuilt included); a poc
reinstalled or rebuilt writes them all again.

Each workspace folder is a root of the import path, after `importPath`,
so a module in one folder can import a module at the top of another
(and of its own, from a directory below). The first folder is the root:
its `.pocls.json` is read, and relative paths are taken from it. Folders
added and removed while pocls runs (`workspace/didChangeWorkspaceFolders`)
are followed; when the root is removed, the next folder becomes it.

A module that a library on poc's library path has is taken from the
library, as poc takes it, not from a source of it that pocls finds;
but when the workspace (its root and folders, and the import path
within them) holds the source of every module of such a library, it is
that library's own checkout, and pocls takes those modules from their
sources, so that an edit to one reaches the modules that import it.
Poc is then given a library path without that library (a copy of each
library directory that has it, made of links, in pocls's scratch
directory), and the other libraries there stay as they were. The log
says which: `libraries from source: ropes, ropesutf8`. A project that
cleared the library path by hand for this (`-clear-library-path` in
`arguments`, poc's own sources on the import path) no longer needs to.

`POC_IMPORT_PATH` is honoured, as poc honours it. Give the size model
(`-O2` or `-OC`) in `arguments` when the project uses `-OC`: it decides
which library interfaces poc reads.

For example, a project whose modules are in `src` and `lib`:

    {
      "importPath": ["src", "lib"],
      "arguments": ["-OC"]
    }

## Editors

pocls talks LSP on its standard input and output. Any client that can
start a server for a file type can use it: start `pocls` for `.Mod` (and
`.mod`) files, with the language id `oberon`.

### Emacs (eglot)

Emacs has no Oberon mode of its own; with one (or with a mode derived
from `prog-mode` for `.Mod` files, here `oberon-mode`):

    (with-eval-after-load 'eglot
      (add-to-list 'eglot-server-programs '(oberon-mode . ("pocls"))))
    (add-hook 'oberon-mode-hook #'eglot-ensure)

Settings for eglot go in `eglot-workspace-configuration`, e.g. in
`.dir-locals.el`:

    ((nil . ((eglot-workspace-configuration
              . (:pocls (:importPath ["src"] :arguments ["-OC"]))))))

### Others

Neovim (0.11 and later):

    vim.lsp.config('pocls', { cmd = { 'pocls' }, filetypes = { 'oberon' },
                              root_markers = { '.pocls.json', '.git' } })
    vim.lsp.enable('pocls')

with `vim.filetype.add({ extension = { Mod = 'oberon', mod = 'oberon' } })`.

## Files

- `pocls/server.py`: the LSP requests and notifications.
- `pocls/poc.py`: running poc, reading its messages, writing interfaces.
- `pocls/oberon.py`: a light scanner for the module header, the outline
  and the word at a position.
- `pocls/positions.py`: columns in poc's, pocls's and the client's counts.
- `pocls/rpc.py`: JSON-RPC framing.
- `tools/try-eglot.el`: drives pocls through eglot in batch Emacs on
  Peaseblossom's source.
- `PLAN.md`: the plan for pocls and for the changes to poc it needs.
- `AGENTS.md`: notes for whoever (or whatever) works on pocls.

## License

BSD 3-Clause; see `LICENSE`.
