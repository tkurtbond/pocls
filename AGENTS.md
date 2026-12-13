# pocls

pocls is a language server (LSP) for Oberon-2 built on `poc`, the
Peaseblossom Oberon-2 compiler (`~/Repos/Oberon/Peaseblossom`). `PLAN.md`
is the plan, numbered as Ropes's is (D for development, E for
enhancements, B for bug fixes): D1, a wrapper that runs poc (this code),
then D2, changes to poc that let it say what each name refers to, then
possibly D3, a server in Oberon-2 linking poc's front end, or D4,
poclso, this server rewritten in Oberon-2. Each open item has its own
ID there; cite it in commit messages.

## Layout and tests

- `pocls/server.py`: the LSP handlers and the main loop (one thread,
  `select` with a timeout for the pause before a check).
- `pocls/poc.py`: runs poc, parses its messages, keeps the interface
  cache (`Project`).
- `pocls/oberon.py`: a scanner, not a parser: module header, outline,
  word at a position. It must never fail on half-typed text.
- `pocls/members.py`: for completion after `x.`, the type of `x` and
  its record's fields and type-bound procedures, by text, through the
  interfaces of imported modules.
- `pocls/positions.py`: columns: poc's (1-based bytes), pocls's (0-based
  characters), the client's (utf-8 or utf-16, agreed at initialize).
- `pocls/index.py`: reads poc's name index (`poc -check -index`, in
  pocls's `-check` when `poc -help` lists `-index`) and finds each
  name's place in the text.
- `pocls/rpc.py`: Content-Length framing.
- `tests/`: `unittest`. `make check` runs them all. `test_server.py`
  runs the real server against the real poc and is skipped without one;
  it looks only at what the server says and writes, so another server
  can be held to it, and tests of pocls's own Python go elsewhere
  (`test_internals.py` for `server.py`'s);
  `POCLS_TEST_POC` names another poc to run, e.g. 0.19.0, which has
  no `-index` (`test_index` is skipped without it). Give one with its libraries:
  Peaseblossom's `build/bin/poc`, not `build/stage2/bin/poc`.
  `POCLS_TEST_SERVER` names another server to run, as a command (split
  as a shell splits it), e.g. poclso (D4); `make check-server
  SERVER=...` runs only `test_server` with it.
- `tools/transcript.py`: not a test; runs a scripted session against a
  server (`--server`, default pocls) on `test_server.py`'s modules, or
  on modules of a project given, and writes every message and the log
  lines above as normalized JSON lines, the same at every run: diff two
  servers' transcripts (D4.1e). `--every N` asks at every Nth name only.
- `tools/port-status`: for each poclso module, the pocls commits since
  the one its "Ported from FILE at COMMIT" comment names, but those that
  changed poclso too (D4.1d).
- `poclso/`: poclso, the server in Oberon-2 (D4), built with poc `-OC`
  by its own `GNUmakefile`: `make`, `make check` (its unit tests in
  `test/`, then the `test_server.py` tests it should pass so far, listed
  in `SERVER_TESTS`), `make check-all`, `make install`. Each module
  begins with the "Ported from" comment; port a change to pocls in the
  same commit, or list it in `PLAN.md`. Where poclso does more than
  pocls, its comments say so ("D4.9, not in pocls"), and so does
  `PLAN.md`: while poc runs, poclso answers the requests that need no
  poc (D4.9), which pocls cannot, so `test_answer_while_checking` is
  skipped unless `serverInfo.name` is `poclso`.
- `tools/measure.py`: not a test; drives a server (`--server`, default
  pocls) on a project as an editor would, times each step and reports
  the server's peak memory (`docs/performance-results.md`). `--soak N`
  then makes N more edits, each checked, and reports memory as it goes
  (D4.8d); `--debounce MS` sets the server's pause before a check.
  poclso logs its heap as it exits (`heap N MB, live M MB, K
  collections`); the tests do not read that line.

Run one test file with `python3 -m unittest tests.test_oberon`.

## What the tests read besides LSP

`test_server.py` reads a server's log and cache as well as its messages,
so these are part of what it specifies, for pocls and for poclso (D4),
which must write them the same way. Change one only together with the
tests, as a change to the specification.

- **How it is started**: the command, then `--log FILE`. In
  `initialize`, `initializationOptions` gives `cacheDir`, `poc` and
  `debounceMs` (and settings such as `indexInBackground`); later
  settings come in `workspace/didChangeConfiguration` under `pocls`
  (`strict`, `arguments`).
- **The log**: one line a message, `HH:MM:SS message`. The tests look
  for these messages, by the words in them or by splitting the line on
  spaces (the path is the third field):
  - `checked PATH in N.NN s (interfaces: A.Mod, B.Mod)`, or
    `(interfaces: none)`; `unchanged PATH in ...` instead of `checked`
    for a check skipped because nothing it reads changed. The
    interfaces are the file names of the modules written for that
    check.
  - `indexing N module(s) while idle`
  - `indexed PATH while idle in N.NN s`, then ` (no index)` when poc
    wrote none
  - `indexing PATH for a request`
  - `libraries from source: L, M`, after the settings, when the
    workspace holds the sources of every module of libraries L and M
    on the library path (E5)
  - `cancelled PATH after N.NN s`, for a check stopped because a
    message that came in made it useless (E6): an edit of the module or
    of one it imports, or a change of settings or folders. It is not
    in `tools/transcript.py`'s transcripts, since when it happens
    depends on timing.
- **The cache**, under `cacheDir`:
  - `KEY/`, one directory for each project and set of poc arguments;
    `KEY` is 16 hexadecimal digits (the tests use any name).
  - `KEY/sym/M.sym`: the interfaces written, read by poc; the tests
    write and change files there as another server sharing the cache
    would.
  - `KEY/scratch-PID`: the running server's scratch directory, gone
    when it exits (also on SIGTERM); one whose process is gone, under
    any `KEY`, is removed by the next server to start.
  - `M.Def`, somewhere under `cacheDir`: a library module's interface,
    read-only, which definition goes to.

Not read by the tests, but shared by every server using the cache
(D4.0e), so also kept the same: how `KEY` is made, `KEY/modules.json`
(version 1: the poc's stamp, and for each module the key of what its
interface was written from and the hash of its `.sym`), and
`KEY/interfaces/` for the `.Def` files.

## Rules

- **Python standard library only**, Python 3.9 or later: no pygls, no
  other packages, so pocls installs wherever poc does.
- **Temporary files go on disk, never in `/tmp`** (a RAM-backed tmpfs on
  the development machine). The tests use `build/tmp` (or
  `$POCLS_TEST_TMP`), which `make check` removes afterwards. pocls's own
  scratch directory, `scratch-PID`, is under its cache directory and is
  removed when it exits, also on SIGTERM or SIGHUP; one left by a pocls
  that was killed outright is removed by the next pocls that starts.
- **Do not change Peaseblossom from here without asking.** Changes to poc
  (D2) are made in that repository under its own rules: its
  `AGENTS.md`, checked on its build hosts before a commit and measured on
  the VAX/VMS guest, because poc must stay as fast and as small there as
  it is now. They are made on a `pocls` branch in Peaseblossom, never on
  its main. `PLAN.md` lists what D2 needs.
- Use poc as a user would, through its command line; pocls must keep
  working with an installed poc of the version it was written against or
  later (0.20.0 now; with 0.19.0, which has no `-index`, it works
  without the name index).

## What poc does, as pocls relies on it

Found by running poc 0.19.0, and still so in 0.20.0; if a newer poc changes any of these, the
tests should catch it.

- Messages go to standard error as `file:line:column: error: message`,
  then `file:line:column: note: message` lines that belong to the error
  before them. A note about no place is `file: note: message`. The run
  ends with `N error(s)` and exit status 1. Columns are 1-based and count
  bytes; a tab is one column.
- `file` is the name poc was given, relative to its current directory, or
  the path of the file it read.
- `poc -check X.Mod` writes nothing. It reads the interface (`.sym`) of
  each imported module and never compiles an imported module's source: a
  module with no `.sym` gives "unknown imported module", with notes, and
  its uses are then not checked. So pocls writes the interfaces itself,
  bottom up, with `poc -output-dir DIR -emit-interface X.Mod`, which
  prints "semantic OK, wrote DIR/X.sym" on standard output and writes
  nothing when there are errors.
- A module is looked for in a library on the library path first, then in
  the current directory, then on the import path. `POC_IMPORT_PATH`'s
  directories come before `-import-path`'s, so pocls passes
  `-clear-import-path` and puts its own cache first.
- A module is a library's when `<Module>.owner` is in
  `<dir>/<triple>/<O2|OC>/` (`<O2|OC>-g/` first under `-g`) of a
  directory `poc -print-library-path` prints, the first that has one
  (driver's `Libraries.FindOwner`); `poc -version`'s second line is
  `target <triple>[ (clang's default)], size model -<O2|OC>` for the
  arguments given. The `.sym` that `-emit-interface` writes from a
  library module's source is byte for byte the library's when it is the
  same source; `-show-interface` and `-show-module` differ even then (a
  type alias by name or resolved, and the IMPORT list's order).
- The size model (`-O2`, `-OC`) decides which library interfaces are
  read, so it is part of the cache's key.
- `poc -show-module M` prints M's interface, one declaration to a line,
  indented under `CONST`, `TYPE` and `VAR`, procedures as
  `PROCEDURE P*(x: INTEGER): INTEGER;` (type-bound ones with their
  receiver). For an unknown module: "poc: no module M", status 1.
- `-strict` makes poc's extensions errors in the module named only, not
  in those it imports; pocls passes it to `-check` alone, never to
  `-emit-interface`, and the message ends "(-strict)".
- One parse error can give many messages (a missing `;` gave nine), and a
  parse error stops the semantic check. Semantic errors do not stop it.
- poc does not record what a name refers to, nor where a procedure ends;
  hence the scanner, and D2.
