# poclso: pocls in Oberon-2

An analysis, written 2026-12-12, of rewriting pocls in Oberon-2, built
with poc, as **poclso**. The rewrite does the same job pocls does: it
runs poc through its command line and reads poc's messages, interfaces
and name index. It is **not** D3 of `PLAN.md`, which links poc's
front end into the server. This report covers what the rewrite takes,
what it would gain, what could go wrong, and which libraries exist or
would have to be written.

## Summary

- **Scope.** About 3,800 lines of Python (`pocls/`, excluding tests)
  would become roughly 9,000 to 12,000 lines of Oberon-2. About 2,000
  to 3,000 more lines would go into libraries that don't exist yet. The
  largest new piece is a JSON value type with a parser and a writer.
  Next come small additions to pounix: a working directory and a time
  limit for a child process, `stat` with nanoseconds, `rmdir`, a signal
  sent to a bare pid, and a `PATH` search. Last is a SHA-256.
- **Libraries that already help:** Ropes (text, the builder,
  `Split`/`Lines`, `ReadFile`, the PieceList), RopeTables (every
  Python `dict` keyed by a string), pounix (child processes with pipes,
  waiting on a descriptor with a time limit, directories, renames,
  `chmod`), pounicode (`Utf8` for the UTF-16 columns), poc's runtime
  (`Platform`, `StopRequests` for SIGTERM and SIGHUP, `Tasks`), and
  ArgParser. podoc's `PdJson` and `PdSha1` are partial starting points.
- **Gains:** no Python needed where poc is installed; less memory
  (pocls peaked at 253 MB on pofltk); a server that can keep reading
  the editor while poc runs and cancel a check an edit has made stale;
  a large real program to test poc and the libraries; and the JSON,
  LSP and process layers that D3 would need anyway.
- **What it won't gain:** speed where it matters. A check is poc's time
  (about 0.08 s per check on Peaseblossom's source,
  `docs/performance-results.md`), not Python's.
- **Main risks:** two servers to keep in step while pocls is still
  changing daily (55 commits in four days). No exceptions: a trap ends
  the server, where pocls catches the error and keeps serving. Fixed
  `ARRAY OF CHAR` limits in the runtime (`Platform.CWD` is 256
  characters). And pounix and posockets are marked "early".
- **Recommendation:** worth doing only as a **replacement** that
  follows pocls once pocls's features settle, never as a second server
  developed alongside it. Build the libraries first, since each is
  useful on its own. Run the existing `tests/test_server.py` against
  poclso. It talks LSP over a pipe, so the language a server is written
  in doesn't matter to it, but it needs some changes first. It starts
  `bin/pocls` by name, so it needs a way to be given another server. It
  reads pocls's log lines and cache layout, which poclso must
  reproduce. Three of its classes import pocls's Python. With those
  changes, that suite is what makes the port safe.

## What pocls is now

| Module | Lines | What it does | Python it leans on |
|---|---:|---|---|
| `server.py` | 1,927 | LSP handlers (20 methods), main loop, settings, URIs | `dict`/`list`, `json`, `re`, `select`, `signal`, exceptions |
| `oberon.py` | 1,283 | scanner: header, outline, word at a position, completion context | `re` (identifiers, numbers), `str` slicing |
| `poc.py` | 893 | runs poc, parses its messages, interface cache, scratch dirs | `subprocess.run(timeout=)`, `os`, `shutil`, `hashlib.sha256`, `json` |
| `index.py` | 334 | reads `poc -check -index`, finds each name's place | `bisect`, `dataclass` |
| `members.py` | 258 | fields and type-bound procedures after `x.` | `str`, `dict` |
| `positions.py` | 65 | poc's byte columns, pocls's characters, the client's UTF-8/16 | `str`/`bytes` encode/decode |
| `rpc.py` | 64 | Content-Length framing | `os.read`, `select`, `json` |

Everything runs in one thread. Each poc run blocks the loop: it is
`subprocess.run(..., capture_output=True, timeout=...)`. The loop
waits on standard input with `select` and a timeout for the pause
before a check.

Python features it uses most, by count: `os.path.join` (29), `re`
(about 20 patterns), `os.path` basename, dirname and abspath, and
`time.monotonic`, then `subprocess`, `os.stat` (with `st_mtime_ns`),
`os.listdir`, `shutil.rmtree`, `os.replace` and `os.kill(pid, 0)`.

## The libraries, piece by piece

### Text: Ropes (exists, the main help)

`~/Repos/Oberon/Ropes`: `Ropes.Mod` (2,600 lines, 127 exported
procedures) and `RopeTables.Mod`, installed as the poc library `ropes`;
`RopesUtf8` is a second library. podoc and polout already depend on it.
It covers most of what pocls does with `str`:

- **Documents.** Ropes fit the editor's text. Sync is Full now: each
  change replaces the whole text. A rope makes incremental sync (`change: 2`)
  cheap later, with `Ropes.Remove` and `Ropes.Insert` at an offset,
  and `Substring` does it without copying. The scanner can read the
  text through `NewIterator`/`Fetch`, or through `IterateChunks` for speed.
- **Building replies.** Hover text, `M.Def` files and log lines come
  from `StartBuilder`/`PutString`/`PutInt`/`PutRope`/`Built`, `Join`
  and `CatSep`.
- **Parsing poc's output.** `Lines`, `Split`, `HasPrefix`,
  `IndexChar`, `Find`, `Trim` and `ParseInt` cover the
  `file:line:col: severity: message` lines, `poc -version`,
  `poc -help` and `-show-module`.
- **Files.** `ReadFile`, `WriteFile` and `ReadAll` (all of a child's
  output from a rider).
- **Tables.** `RopeTables` replaces every `dict` keyed by a string:
  the documents by URI, open texts by path, `_modules`, the
  `-show-module` cache, indexes by path, and the predeclared names.
  `Lookup` through a parent table also suits the scanner's nested
  scopes. A table keeps its entries in the order they went in, which
  matches Python's `dict` (pocls relies on that order when it lists
  symbols).
- **Sorting.** `Sort`, `SortList` (sorted directory names for the
  stamp of an import directory).

Not in Ropes, and not for Ropes to have: a binary search over sorted
`(line, column)` positions (Python's `bisect`, in `index.py` and
`members.py`), about 30 lines in poclso itself, with each pair stored
as a record or packed into one integer. A table with a tuple as its
key, such as `_show_cache`'s `(module, from_dir, hash of the .sym)`,
needs nothing new: RopeTables keys it by the parts joined with a `0X`
separator.

### JSON: to write (the largest new library)

Nothing in the Oberon repositories parses JSON for general use:

- `podoc/src/PdJson.Mod` only **writes**, and only pandoc's AST. Its
  string escaping (`EscapeChunk`, over `Ropes.IterateChunks`) and its
  shortest-digits real writer can be reused.
- `benchmarks/programs/json/oberon/Json.Mod` is the Are We Fast Yet
  parser. It is a correct recursive-descent parser on its own `Som`
  object model. It is a model for the parser, not a library.

What poclso needs, as a library of its own (`poJson`, useful to
podoc and pogemini too):

- A value type: `Value` with extensions `Null`, `Bool`, `Number`
  (integer kept as `HUGEINT` when it is one, else `LONGREAL`: LSP's
  ids, versions, lines and columns are integers), `String` (a rope),
  `Array` (a growing vector) and `Object` (insertion-ordered, from
  `RopeTables` or a small list, since LSP objects are small).
- A parser from a rope or a byte buffer: strict RFC 8259, `\uXXXX`
  with surrogate pairs decoded to UTF-8 (through pounicode's `Utf8`),
  and errors returned as a value with a position, never a trap.
- A writer: compact, `ensure_ascii=False` (UTF-8 as it is), keys in
  insertion order.
- **An accessor API that makes handlers readable**, which is the hard
  part of the design. pocls's handlers are full of
  `params["textDocument"]["uri"]` and `params.get("x") or {}`. In
  Oberon each of those is a type test; without accessors the handlers
  would grow three-fold. polibfyaml's `Fyaml` (below) has an accessor
  API that has been tried, and poJson should follow it:
  - A required and an optional form for each type, with the value and
    an error in `VAR` parameters and a `BOOLEAN` result:
    `o.StringField(key, VAR s, VAR err)` and
    `o.StringFieldOr(key, default, VAR s, VAR err)`. Since `OR` stops
    at the first failure, one condition checks all of a handler's
    parameters, and `err` is the first failure:
    ```oberon
    IF ~td.StringField("uri", uri, err) OR ~pos.Int32Field("line", line, err) THEN
      ReplyError(id, InvalidParams, err.msg); RETURN
    END;
    ```
  - A default stands in only for a missing key, and in poJson for
    `null` too: clients send `"rootUri": null` and
    `"initializationOptions": null`, which pocls's `.get("x") or {}`
    treats as missing. A value of the wrong type is an error, not the
    default; otherwise a client's mistake passes unseen.
  - Paths are JSON Pointers (RFC 6901), as `Fyaml`'s `ByPath("/a/0/b")`
    is: `p.ByPath("/textDocument/position")`. They take array indices
    and keys with dots, which a dotted path such as
    `"textDocument.uri"` cannot.
  - An error carries the path of the value concerned, so a -32602 reply
    reads `/textDocument/position/line: not an integer`.
  - `Fyaml`'s names say the Oberon type returned (`IntegerField`,
    `LongIntField`), but under `-O2` and `-OC` the same name is a
    different size. poJson names widths instead (`Int32Field`,
    `Int64Field`), the same under both models.
  - **No accessor halts on data.** `Fyaml` halts with an `ASSERT` when
    a node is of the wrong kind (`IntegerValue` on a mapping), counting
    that as the programmer's mistake. Everything in an LSP message
    comes from the client, and a trap ends the server (see "No
    exceptions" under Risks), so in poJson every accessor returns an
    error instead.
- Builders for replies: `Json.NewObject()`, `o.Put("key", v)`,
  `PutStr`, `PutInt`, `PutBool`, `a.Append(v)`. They are proper
  procedures: poc parses no call after a call, so they could not chain.

Size: about 800 to 1,200 lines with tests.

#### What polibfyaml teaches

`~/Repos/Oberon/polibfyaml` binds libfyaml, a YAML 1.2 parser and
emitter in C, for poc. Its API, in `src/Fyaml.Mod`, gives poJson more
than the accessors above:

- Iteration without closures: `n.Items(it); WHILE it.Next(item) DO ...
  END` and `n.Pairs(it)` with `it.Next(key, value)`, over a record
  the caller owns, with nothing allocated. A `done` flag keeps a
  `Next` after the end from starting again at the first item.
- Strings that may hold 0X: a JSON string can contain `\u0000`, as a
  YAML scalar can contain `"\0"`. `Fyaml` gives a length
  (`ScalarLen`) beside its 0X-terminated `String`. poJson needs the
  same unless its strings are ropes. `ScalarInto(VAR ARRAY)` copies
  into the caller's buffer without allocating.
- Numbers converted in a fixed 64-character buffer (`Text`), not on
  the heap.
- An `Error` record with a kind, file, line, column, path and a
  `file:line:column: error: text` message.

Two things not to take:

- Quoted text read as a number (`'8080'` as 8080) is right for YAML,
  but JSON's values have types, and poJson should keep to them.
- `Document`/`Close`, generation counts and orphan nodes exist because
  libfyaml's tree is in C's memory. poJson's values are on Oberon's
  heap and need none of them.

polibfyaml could parse and write JSON itself, since libfyaml reads
JSON (YAML 1.2 includes it) and writes it (`emitModeJson`). It is not
the right base for poclso: it adds a C library to install beside poc,
ties poclso to `-OC`, parses each message into a C document that must
be closed, rejects duplicate keys, which JSON allows, and makes
replies awkward to build (`CreateScalar` and a style per value). It is
more use as the model for poJson's API and as a second parser to check
poJson's tests against.

### The LSP layer: to write, small

- **Framing** (`rpc.py`, 64 lines): read headers to a blank line, then
  `Content-Length` bytes from file descriptor 0, with a time limit on
  the wait (`UnixFiles.WaitReadable(0, ms, ...)`). Write the header and
  body to descriptor 1 (`UnixFiles.Write`, or `Platform.Write`).
  About 150 lines.
- **Dispatch**: a table from method name to a handler procedure
  (`RopeTables` with entries that carry a procedure variable), and the
  error replies (`-32601`, `-32603`, `-32002`, `-32803`).
- **URIs**: `file://` to a path and back, with percent-encoding.
  pogeminilib's `GeminiUrls` has `Decode`/`Encode` for percent forms,
  but it is tied to Gemini's rules. Lift that code into a small,
  general `FileUris` module (about 100 lines).

This layer, with the JSON library, is shared with D3, should D3
come. It is the part of poclso that is not thrown away either way.

### Processes and files: pounix (exists; needs additions)

`~/Repos/Oberon/pounix`, used by pogemini and polibtls. What it covers:

- `UnixProcesses`: `NewCommand`, `Add` (arguments as a list, no shell),
  `SetOutput`/`SetError` to pipes, `Start`, `Wait`, `Signal`, with
  `Process.out` and `Process.err` descriptors. This is
  `subprocess.run` without its conveniences.
- `UnixFiles`: `WaitReadable` (fd, ms) for the main loop's `select`;
  `Read`/`Write` on descriptors; `Rename` (`os.replace`); `Remove`;
  `ChangeMode` (`os.chmod(0o444)` on `M.Def`); `Resolve` (realpath);
  `OpenDirectory`/`NextName` (`os.listdir`).
- `UnixErrors`: errno and its text, for the log and `window/showMessage`.

**To add to pounix** (each small, with its C part, tested on the four
systems as pounix's rules require):

1. **A working directory for the child.** pocls runs poc with `cwd=`
   (the module's directory, the scratch directory). `UnixProcesses`
   has no `SetDirectory`. A `chdir` in the parent around `Start` works
   in a single-threaded program but is fragile. Better to add it to the
   C start routine, between `fork` and `exec`.
2. **A time limit on a child.** `subprocess.run(timeout=)` is relied on
   (`settings.timeout`, default 60 s). `Wait` blocks in `waitpid`. It
   needs a `WaitWithin(p, ms, VAR done)` (`WNOHANG` with polling, or
   `poll` on the pipes until they close, then `waitpid`), then
   `Signal(p, kill)` and a final `Wait`.
3. **Reading two pipes together.** poc writes to both standard output
   and standard error. Reading one to its end and then the other can
   deadlock once the second fills its pipe. Either `UnixFiles` gets a
   wait on several descriptors (`poll` over a list), or poclso reads
   each pipe from its own `Tasks` task with `Tasks.AwaitReadableFor`
   (`SetNonBlockingPipes` exists for this). The tasks route is already
   in place. Wrapping it all as `RunCapture(cmd, dir, ms, VAR out, err:
   Rope, VAR status)` in pounix (or a `UnixRun` module) gives poclso
   `subprocess.run` in one call.
4. **`stat` with nanoseconds, size and inode.** pocls's file stamps are
   `(st_mtime_ns, st_size, st_ino)` and treat a file changed in the
   last moment as untrustworthy (`_RECENT`). `Platform.Identify` keeps
   whole seconds of mtime and no size. That would weaken the stamp
   enough to miss an edit and a save made in the same second. Add a
   `UnixFiles.Status(path, VAR st)` giving kind, size, inode, mtime in
   nanoseconds, and an `lstat` form.
5. **`rmdir`, and a recursive remove** built on it, `NextName`,
   `Remove` and `lstat`, never following a link (`shutil.rmtree` of
   the scratch directory and of stale `scratch-PID` directories).
6. **`kill(pid, 0)` on a bare pid,** to tell whether the pocls that
   left a `scratch-PID` is alive. `Signal` takes a `Process` that this
   program started.
7. **`mkdir -p`** (`os.makedirs`). `Directories.MakeDirectory` makes one
   level, so a loop over the path's parts is enough. That loop could
   live in poclso.
8. **A `PATH` search** (`shutil.which`) for the poc stamp: split
   `PATH`, test each `dir/poc` for being executable. About 40 lines,
   with `access(X_OK)` from C or the mode bits from `Status`.

About 400 to 600 lines of Oberon and C together, all useful to other
programs (pogemini's CGI, any build tool).

### Paths: to write, small

`os.path.join`, `dirname`, `basename`, `splitext`, `normpath`,
`abspath` and `expanduser` are used about 70 times.
`Directories.MakePath` and `NameStart` cover join and basename only.
A `Paths` module over ropes, 150 to 200 lines, belongs in pounix or
in a small library of its own.

### Hashing: to write, small

pocls uses SHA-256 for the cache directory's tag (root, poc and its
arguments) and for content stamps. Ropes has `Hash`, but it is a table
hash and not wide enough to name a directory. podoc has `PdSha1`
(SHA-1). Either generalize it into a library with SHA-256 beside it,
about 200 lines with the FIPS 180-4 test vectors, or use SHA-1. Its
weakness doesn't matter for a cache key, but the cache layout would then
differ from pocls's, which matters only if the two must share a cache
(they need not).

### Unicode and positions: pounicode (exists)

Python keeps text as code points, so `positions.py` converts poc's
byte columns to characters and characters to the client's units. In
Oberon the text is UTF-8 bytes, as poc's columns are, so:

- `utf-8` clients (eglot offers it): columns pass through unchanged.
  This is simpler than pocls.
- `utf-16` clients: count UTF-16 units over a line's bytes with
  `Utf8` from pounicode (a rune above U+FFFF counts 2), and back.
  About 60 lines.
- Invalid UTF-8 in a file: pocls decodes with `surrogateescape`.
  poclso must count an invalid byte as one unit in both directions.
  `Utf8Strings` can repair text, but columns must keep the original
  bytes.

### Regular expressions: not needed

About 20 patterns are in use: identifiers, numbers, poc's message
lines, `^target ([^\s,]+).*size model -(\w+)`, `scratch-(\d+)`, the
declaration patterns in `poc.py` for `-show-module` lines, and the
completion context. Each is a short hand-written scan in Oberon, and
`oberon.py` is already a scanner at heart. A regex library would be a
project in itself (it doesn't exist for poc), and these patterns don't
justify one. Keep the hand scans close to the Python patterns they
replace, with those patterns in comments, so the two can be compared.

### Signals, time, arguments, environment: the runtime (exists)

- **SIGTERM, SIGHUP**: `StopRequests.Catch` plus a `Notifier`, or a
  check of `StopRequests.Latest()` in the main loop. (`StopRequests`
  has no SIGHUP: poclso catches it in `PlsStop`'s part in C, D4.4h.) A stop must remove
  the scratch directory, so it is noticed in the loop, not acted on in
  the handler.
- **Monotonic time** for the pause before a check:
  `TaskWaiting.Now()` (a `HUGEINT`) or poDateTime's
  `Clocks.Monotonic`. The log's timestamp (`time.strftime`):
  poDateTime's `TimeStrings`, or seconds since start, which is simpler.
- **Command line** (`--stdio`, `--log FILE`, `--version`): ArgParser,
  which is installed as a poc library.
- **Environment** (`POC_IMPORT_PATH`, `XDG_CACHE_HOME`, `HOME`, `PATH`):
  `Platform.getEnv`, which tells unset from empty. Its result is a
  fixed array, so long `PATH`s need a big enough buffer.
- **Working directory**: `Platform.CWD` is `ARRAY 256 OF CHAR`. A
  project deeper than that would be cut off, so call `getcwd` into a
  bigger buffer (another small pounix addition).

### Concurrency: Tasks (exists; a chance to do better)

pocls blocks while poc runs (0.08 s for a check, 0.8 s for an
importer's check after an interface edit, up to 25 s of indexing on
pofltk while idle, in short runs). poc's cooperative `Tasks` let poclso
read the editor in one task while poc's pipes are read in others.
Editor messages are then never left waiting. A check made stale by a
new edit can be killed (`UnixProcesses.Signal`), and a request can be
answered from the scanner while indexing goes on. That is a real
improvement over pocls, but it also adds design work and new ways to
fail. Start with pocls's single loop and add tasks afterwards.

Done otherwise (D4.9, 2026-12-13): the single loop stayed, and poc's
runs watch the editor's input, as E6's cancelling already did. A
request that needs no poc is answered from that watch while poc runs;
one that does waits. Tasks would have changed how the waiting is
written, not what can be answered (`PLAN.md`, D4.9).

## Size and order of the work

| Piece | Where | Lines (estimate) |
|---|---|---:|
| JSON values, parser, writer, accessors | new library `poJson` | 800-1,200 |
| `stat`, cwd/time limit for children, rmdir, kill, `PATH`, getcwd | pounix | 400-600 |
| `RunCapture` (both pipes, time limit) | pounix or poclso | 150-250 |
| Paths | pounix or small library | 150-200 |
| SHA-256 | new small library (with `PdSha1`) | 200 |
| binary search on (line, column) positions | poclso | 30 |
| Framing, dispatch, URIs | poclso (shareable with D3) | 350 |
| positions | poclso | 100 |
| scanner (`oberon.py`) | poclso | 2,500-3,500 |
| poc runner, cache, messages (`poc.py`) | poclso | 1,800-2,500 |
| index, members | poclso | 1,200-1,600 |
| handlers, settings, loop (`server.py`) | poclso | 3,500-4,500 |

Oberon-2 needs two to three times Python's lines for this sort of
code: declarations, no literals for lists and maps, and explicit loops
where Python slices. The scanner and the handlers grow the most.

A suggested order, each step usable when it is done:

1. **pounix additions and `RunCapture`.** Small, testable on their own,
   useful elsewhere.
2. **poJson**, with a test suite (JSONTestSuite's cases are a good
   oracle).
3. **A skeleton poclso**: framing, dispatch, `initialize`/`shutdown`/
   `exit`, `didOpen`/`didChange`/`didClose`, and diagnostics from
   `poc -check` on the open module only. Teach `test_server.py` to
   start another server through an environment variable (a
   `POCLS_TEST_SERVER` holding the command, beside `POCLS_TEST_POC`;
   it now starts `bin/pocls` by name), point it at poclso, and watch
   the diagnostics tests pass.
4. **The interface cache** (`poc.py`'s `Project`): writing interfaces
   bottom up, stamps, library ownership, scratch directories.
5. **The scanner**, then outline, hover, definition, signature help and
   completion.
6. **The index** (`-index`), then references, highlights, rename and
   workspace symbols.
7. **Tasks**: reading the editor during poc runs, cancelling stale
   checks.

Steps 3 to 6 follow `test_server.py`'s classes. `test_oberon.py`,
`test_members.py`, `test_index.py` and `test_positions.py` test Python
functions directly. Port them to Oberon test modules, or have poclso
answer a debugging command line (`poclso -outline FILE`) that the
Python tests can call.

For scale: pocls itself took four days and 55 commits to reach its
present state, with the design worked out as it went. A port has the
design already made and a test suite to pass. The cost is in the
libraries and in Oberon's verbosity, not in finding out what to do.

## Potential

- **One less dependency.** pocls needs Python 3.9 wherever poc is
  installed. poclso needs only what poc already needs, and installs from
  a poc library's makefile. This matters most on the BSDs and on small
  machines where a Python install is unwelcome. (VAX/VMS is not a
  target: pounix is Unix only, and no LSP editor runs there.)
- **Memory.** pocls reached 253 MB on pofltk's 436 indexed modules,
  mostly Python objects for the indexes. Records and ropes in poc's
  collector should take a fraction of that.
- **Responsiveness**, through Tasks (above), which pocls's single
  Python thread can't give without threads.
- **Testing poc and its libraries.** podoc and polout found compiler
  and library bugs by being real programs. A long-running server
  stresses what they don't: the collector over hours, `Tasks` with
  child processes, and ropes edited thousands of times.
- **A path to D3.** The JSON library, the LSP layer, positions,
  URIs and the scanner carry over unchanged. D3 would replace only
  the poc runner with the linked front end, which turns a rewrite in a
  new language and an architecture change into two separate steps.
- **Dogfooding.** An Oberon-2 language server written in Oberon-2 can
  be edited with itself.

## Risks

- **Two servers to keep in step.** pocls is changing fast: the outline,
  workspace symbols and measurements all landed in the last two days,
  and `PLAN.md` still lists open questions (indexes on disk,
  `-show-module` versus the index for hover). Every change to pocls
  during the port must be ported too, or the port aims at a moving
  target. Mitigation: start poclso when pocls's feature list settles.
  Treat `test_server.py` as the specification, and when poclso reaches
  parity, retire pocls (or freeze it as the reference) rather than
  keep both.
- **No exceptions.** pocls catches every exception in a handler, logs
  it and keeps serving. In Oberon a NIL dereference, index out of range
  or failed `ASSERT` ends the server, and the editor loses diagnostics
  until it restarts it. Mitigations:
  - Write handlers in a defensive style: every JSON access goes
    through the accessors, which never halt, and nothing indexes an array
    without a test. Keep `ASSERT` for what poclso itself guarantees.
  - Make the editor restart a dead server. eglot doesn't do that by
    itself, so a line in `oberon-pocls.el` would.
  - Possibly run each request in a `Tasks` task. A trap still ends the
    process, so this doesn't help unless poc's runtime grows a way to
    recover from a trap, which would be a change to Peaseblossom and
    must be asked for there.
- **Fixed-length strings.** Fixed `ARRAY OF CHAR` buffers in the
  runtime and libraries (`Platform.CWD`, `getEnv`, `Directories`, the
  pounix path parameters) can silently cut paths or messages. Use ropes
  inside poclso, and convert to arrays only at the system boundary,
  with a check of the length.
- **Library maturity and the dependency chain.** pounix and posockets
  call themselves "early". poclso would depend on Ropes, pounix,
  pounicode, ArgParser and a new poJson, each to be installed under the
  same size model. The rule that pocls "installs wherever poc does"
  becomes "wherever poc and five libraries do". Mitigation: a release
  tarball that builds the libraries it needs, as podoc's does, or
  vendoring.
- **Unicode edge cases.** The column conversions are where pocls's
  tests found bugs (tabs, invalid UTF-8, astral characters). Moving
  from code points to bytes changes every conversion. Port
  `test_positions.py`'s cases first.
- **Behaviour that depends on Python.** Ordering (`dict` order,
  `sorted`), number formatting in JSON (an `int` versus a float),
  `str.split` versus `split(None)`, and `os.path.normpath`'s rules all
  shape what pocls sends. `test_server.py` checks much of it, but not
  all. Differences will turn up as editor oddities rather than test
  failures.
- **Effort spent on infrastructure.** Most of the new lines are
  infrastructure (JSON, paths, processes) rather than language-server
  logic. The infrastructure is reusable, so this is a cost only if no
  other program wants it. podoc, pogemini and the build tools probably
  would.
- **poc bugs.** A program this size will find some (polout and podoc
  did). That is good for poc, but each one stalls poclso until it's
  fixed in Peaseblossom, under that repository's own rules.

## Libraries at a glance

| Need | Python now | Oberon-2 | Status |
|---|---|---|---|
| Text, building strings | `str` | Ropes (builder, `Split`, `Lines`, `Find`, `Trim`) | exists |
| Maps keyed by strings | `dict` | RopeTables | exists |
| Sets of names | `frozenset` | RopeTables (or a sorted array) | exists |
| Sorted search | `bisect` | ~30 lines | to write |
| JSON | `json` | poJson (from `PdJson`'s writer, AWFY's parser, `Fyaml`'s accessors) | to write |
| Framing, dispatch | `rpc.py` | poclso | to write |
| `file://` URIs | `urllib.parse` | small module (from `GeminiUrls`' coding) | to write |
| Child processes | `subprocess.run` | `UnixProcesses` + cwd, time limit, `RunCapture` | exists, to extend |
| Waiting on stdin | `select` | `UnixFiles.WaitReadable`, `Tasks.AwaitReadableFor` | exists |
| `stat` (ns, size, inode) | `os.stat` | `UnixFiles.Status` | to add |
| Directories | `listdir`, `makedirs`, `rmtree` | `UnixFiles.OpenDirectory`/`NextName` + `rmdir`, loop | to extend |
| Rename, chmod, remove | `os.replace`, `chmod`, `remove` | `UnixFiles` | exists |
| Process alive? | `os.kill(pid, 0)` | pounix | to add |
| `which` | `shutil.which` | pounix or poclso | to add |
| Paths | `os.path` | Paths module | to write |
| SHA-256 | `hashlib` | with `PdSha1`, as a library | to write |
| UTF-8/UTF-16 | `str.encode` | pounicode `Utf8` | exists |
| Signals | `signal` | `StopRequests` | exists |
| Monotonic clock | `time.monotonic` | `TaskWaiting.Now`, poDateTime `Clocks` | exists |
| Arguments | `argparse` | ArgParser | exists |
| Environment | `os.environ` | `Platform.getEnv` | exists |
| Patterns | `re` | hand-written scans | none needed |
| Concurrency | none (one thread) | `Tasks` | exists, optional |
