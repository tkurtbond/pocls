# The plan for poclso (D4)

poclso is pocls rewritten in Oberon-2 and built with poc. It still runs
poc through its command line, as pocls does. `docs/poclso.md`
(2026-12-12) is the analysis behind this plan: scope, gains, risks, and
the libraries. This file turns that analysis into phases, says what
each phase delivers and how it is tested, and lists the decisions to
make before work starts. It is Development D4 of `PLAN.md`. Each phase
and item below has an ID, to be cited in commit messages.

Written 2026-12-12. Not started; no decision to start yet.

## Conventions for this plan

- IDs follow `PLAN.md`'s scheme under D4: Phase D4.3 is phase 3, D4.3b
  is an item in it. An ID is never reused or renumbered. A new phase
  gets the next unused number, and a new item the next unused letter.
- Since this file holds only D4, heading levels shift up one from
  `PLAN.md`'s: `##` a section, `###` a phase, `####` an item.
- Each phase and item is marked Open, Done or Dropped. `PLAN.md`'s D4
  entry gives the overall state and points here.
- Work done in another repository (pounix, the new JSON library) is
  recorded in that repository's own plan, under its own numbering (for
  pounix, Phase 12 onward). The item here names the work and links to
  it.
- Problems found and left unfixed become items of their own, never
  asides (as in `PLAN.md`).

## What was checked for this plan

These facts, checked on 2026-12-12, shape the phases below:

- **pounix is installed only under `-OC`** (`~/.local/lib/poc/<triple>/OC`).
  Ropes, RopeTables, ArgParser and pounicode are installed under both
  `-O2` and `-OC`. So poclso is built with `-OC`.
- **pounix depends only on libc.** Anything that returns ropes (a
  `RunCapture` that hands back the output, `Paths` over ropes) can't
  go in pounix without adding Ropes as a dependency. Those pieces go in
  poclso, and pounix gets only the system calls under them.
- **pounix's plan already asks** "whether a program running tasks wants
  a `Wait` that doesn't block (`WNOHANG`...)". poclso is that program.
- **poc's runtime has no hook on a trap.** `Modules.Halt` and
  `AssertFail` write a message to standard error and exit. A trap in
  poclso leaves its `scratch-PID` directory behind. The next server to
  start removes it, as pocls already does for one killed outright.
- **`tests/test_server.py` is not quite "unchanged"-ready.** It starts
  `bin/pocls` with `sys.executable` at two places (`EndToEnd.start`,
  `Scratch.start`). Three of its classes (`Headings`, `Watchers`,
  `InnerDeclarations`) import pocls's Python and test it directly. It
  also reads the server's **log**: `checked PATH ... (interfaces: ...)`,
  `unchanged PATH` and the `indexed` lines. It reads the **cache's
  layout** too: `cache/*/sym/Lib.sym` and `cache/*/scratch-PID`. So the
  log lines and the cache layout are part of the specification poclso
  must meet, beside the LSP messages.
- `test_server.py` has 36 tests, 31 of them end to end. The other test
  files (`test_oberon`, `test_members`, `test_index`,
  `test_positions`, `test_poc_output`) call Python functions and must
  be ported, not reused.
- podoc's `PdJson` (479 lines) only writes JSON. `PdSha1` (109 lines)
  is SHA-1. AWFY's `Json.Mod` (1,071 lines) parses JSON into its own
  object model. polibfyaml's `Fyaml.Mod` (1,612 lines) has the accessor
  API to copy. pogeminilib's `GeminiUrls` has percent `Decode`/`Encode`
  over `ARRAY OF CHAR`.

## Decisions to make before starting

### Phase D4.0: the decision to start, and the choices it needs

Open. Each item gives a recommendation. Record the decision here, with
its date, before Phase D4.4 starts. Phases D4.1 to D4.3 can go ahead
first, since they are useful even if poclso is never built.

#### D4.0a. When to start

Open. Recommendation: start Phase D4.4 only once pocls's behaviour has
settled. That means:

- `PLAN.md`'s open questions are decided: indexes on disk, and
  `-show-module` versus the index for hover.
- No new LSP method or setting has been added to pocls for two weeks.
- The open enhancements that change what the client sees (E4, E5) are
  either done or explicitly left for poclso.

#### D4.0b. Where poclso lives

Open. Recommendation: in this repository, in a directory `poclso/`
beside the Python package `pocls/`. This keeps the test suite, both
servers, `PLAN.md` and the port tracking (D4.1d) in one place. A
change to pocls and the same change to poclso can then be one commit.
The alternative is a repository of its own, as the other `po*` programs
have.

#### D4.0c. Size model

Recommendation: `-OC` only, because pounix is `-OC` only. Ropes,
RopeTables, ArgParser and pounicode are already installed under `-OC`.

#### D4.0d. Which libraries are separate, and which are poclso's modules

Open. Recommendation: keep the chain of installed libraries short.
That chain is the "five libraries" risk in the analysis.

| Piece | Recommended home | Why |
|---|---|---|
| JSON | a new library (working name **poJson**), own repository | general use (podoc, pogemini); its API deserves its own tests |
| system calls (`stat`, `rmdir`, cwd for a child, wait with a time limit, poll on several descriptors, a pid alive, `getcwd`, `access`) | pounix, its Phase 12 onward | Unix services, pounix's purpose |
| `Run` (both pipes into ropes, time limit) | poclso | needs Ropes; pounix depends only on libc |
| Paths, `file://` URIs | poclso | needs Ropes; lift into a library when a second program wants them |
| SHA-256 | poclso | 200 lines; lift it beside `PdSha1` when podoc wants it |

The libraries poclso then needs installed are Ropes (with RopeTables),
pounix, pounicode, ArgParser and poJson. All but poJson exist.

#### D4.0e. The cache: shared with pocls or not

Open. Recommendation: **the same layout and formats as pocls.** That
means `<cacheDir>/<key>/sym/`, `modules.json` version 1,
`scratch-PID`, and keys and content stamps from SHA-256 as pocls makes
them. Then `test_server.py`'s cache checks hold, and a pocls and a
poclso on one project can share the cache (E2 already merges
`modules.json` from two servers). The cost: SHA-256 must be written
(D4.4e), and `modules.json` must be read and written exactly as pocls
does. Test this by running pocls and then poclso on one cache (D4.8c).

#### D4.0f. Which poc versions

Recommendation: as pocls does. Build with 0.20.0 or later. Run any poc
from 0.19.0 on, without the name index when `poc -help` lists no
`-index`. `test_server.py` already covers both through
`POCLS_TEST_POC`.

#### D4.0g. Names

Open. The user names the new library (poJson is a working name) and
chooses poclso's module prefix. This plan uses `Pl` (`PlRpc`,
`PlScanner`) as a placeholder.

## Preparation in pocls (Python, useful now)

### Phase D4.1: make the test suite the specification

Open. Small changes to pocls's tests and tools, made before any
Oberon. They also make pocls's own behaviour easier to see.

#### D4.1a. `POCLS_TEST_SERVER`

Open. `test_server.py` starts the server named by `POCLS_TEST_SERVER`
(a command, split with `shlex`), else `python3 bin/pocls`. It does this
at both places it starts one. Beside `POCLS_TEST_POC`.
`make check-server SERVER=...` runs only `test_server` with it.

#### D4.1b. The tests that import pocls

Open. `Headings`, `Watchers` and `InnerDeclarations` test Python
functions. Move them to a test file of their own (`test_internals.py`),
so `test_server.py` tests only what a server says and writes. Their
cases are ported in D4.6 and D4.7.

#### D4.1c. Write down what the tests read besides LSP

Open. Add a section "What the tests read" to `AGENTS.md`. It lists the
log lines the tests parse, with their exact form (`HH:MM:SS checked PATH
in N s (interfaces: ...)`, `unchanged`, `indexing`, `indexed`), and
the cache layout (`<key>/sym/M.sym`, `<key>/scratch-PID`,
`modules.json`). A change to any of them is then a change to the
specification, for both servers.

#### D4.1d. Port tracking

Open. Each poclso module begins with a comment naming the pocls file
and the commit it was ported from (`(* Ported from pocls/oberon.py at
5f95606. *)`). A script, `tools/port-status`, prints
`git log --oneline <commit>..HEAD -- <file>` for each module, so what
is still to port is never guessed. This is the main defence against
"two servers to keep in step".

#### D4.1e. Transcripts

Open. `tools/transcript.py` runs a scripted session (the
`test_server.py` projects, plus Peaseblossom's source) against a server
and writes every message both ways as normalized JSON lines: ids
renumbered, paths made relative, timings dropped. Diffing pocls's and
poclso's transcripts shows differences the tests don't assert. The
analysis expects these: order, number formatting, `split` rules,
`normpath`.

#### D4.1f. `measure.py` for any server

Open. `tools/measure.py` takes the server command, as D4.1a does, and
reports peak memory. pocls and poclso are then measured on the same
projects (Peaseblossom, pofltk) in `docs/performance-results.md`.

## Libraries

### Phase D4.2: pounix additions

Open. Done in `~/Repos/Oberon/pounix` under its `AGENTS.md`, with tests
on Linux and the three BSDs. Recorded there as Phase 12 onward. Each
item is useful without poclso. In order of need:

#### D4.2a. `UnixFiles.Status` and `LinkStatus`

Open. `stat` and `lstat`: kind, size, inode, mode, and mtime in
nanoseconds (seconds and nanoseconds as two `LONGINT`s, so it means the
same on every system). pocls's file stamp is `(st_mtime_ns, st_size,
st_ino)`.

#### D4.2b. `UnixFiles.RemoveDirectory` and `MakeDirectory`

Open. `rmdir` and `mkdir` with an `Error`. The recursive remove
(`rmtree`, never following a link) and `mkdir -p` are loops in poclso
over these, `NextName`, `Remove` and `LinkStatus`.

#### D4.2c. `UnixFiles.CurrentDirectory`

Open. `getcwd` into the caller's array, failing with `ERANGE` rather
than cutting the path short. `Platform.CWD` holds 256 characters.

#### D4.2d. `UnixFiles.Executable`

Open. `access(path, X_OK)`, for the `PATH` search (`shutil.which`) that
finds poc and stamps it.

#### D4.2e. `UnixProcesses.SetDirectory`

Open. The child's working directory, set in the C start routine between
`fork` and `exec`. A `chdir` failure is reported through the same pipe
as an `exec` failure is now.

#### D4.2f. `UnixProcesses.Poll` and a `Wait` with a time limit

Open. `Poll(p, VAR done, VAR err)` uses `waitpid(WNOHANG)`. This
answers pounix's open question about a `Wait` that doesn't block.
poclso builds a time limit from it: read the pipes until they close or
the time runs out, then `Signal(p, kill)`, then `Wait`.

#### D4.2g. `UnixFiles.WaitAny`

Open. `poll` over a list of descriptors with a time limit, giving which
are ready. Reading poc's standard output and standard error together
needs either this or two `Tasks` tasks. This is the simpler of the two
for the single loop of D4.4. D4.9 can move to tasks later.

#### D4.2h. `UnixProcesses.Alive(pid)`

Open. `kill(pid, 0)` on a bare pid. True on success or `EPERM`, false
on `ESRCH`. Used to tell whether the server that left a `scratch-PID`
is still running.

### Phase D4.3: poJson

Open. A new library in its own repository, with its own `PLAN.md`
(numbered D/E/B), `AGENTS.md` and test suite. The design is
`docs/poclso.md`'s "JSON" section, in brief:

#### D4.3a. Values and the writer

Open. `Value` with `Null`, `Bool`, `Number` (an integer kept as
`HUGEINT` when the text was an integer, else `LONGREAL`), `String` (a
rope, so `\u0000` is kept), `Array` (a growing vector) and `Object`
(keys in insertion order; a small list, since LSP objects are small,
with a RopeTables index past some size). The writer is compact, writes
UTF-8 as it is, and keeps keys in insertion order. It reuses
`PdJson`'s string escaping and shortest-digits reals. It writes to a
Ropes builder, so a reply is one rope.

#### D4.3b. The parser

Open. Recursive descent after AWFY's `Json.Mod`, over a rope or a byte
buffer. Strict RFC 8259. `\uXXXX` with surrogate pairs is decoded to
UTF-8 through pounicode's `Utf8`, and a lone surrogate is an error.
Nesting is limited (say 512), so a hostile message can't exhaust the
stack. Errors come back as a value with an offset and a message, never
as a trap. Duplicate keys are allowed, and the last one wins.

#### D4.3c. Accessors

Open. After polibfyaml's `Fyaml`: `StringField`/`StringFieldOr`,
`IntField`/`IntFieldOr`, `BoolField`, `ObjectField`, `ArrayField`, each
with `VAR` result and `VAR err` and a `BOOLEAN` result. `ByPath` takes
a JSON Pointer (RFC 6901). A default stands in for a missing key or
`null`, never for a value of the wrong type. An error names the pointer
of the value concerned. **No accessor halts on data.** Iteration
follows `Fyaml`: `Items(it)`, `Pairs(it)`, `it.Next(...)` over a
caller's record, with a `done` flag. Integer names give the width
(`Int32Field`, `Int64Field`) rather than the model's `INTEGER`, so
the library can be built under `-O2` for podoc as well.

#### D4.3d. Builders

Open. `NewObject`, `NewArray`, `Put`, `PutStr`, `PutInt`, `PutBool`,
`PutNull`, `Append`, returning the object so calls chain where Oberon
allows it.

#### D4.3e. Tests

Open. JSONTestSuite's `y_` cases must parse, its `n_` cases must fail
without a trap, and its `i_` cases are recorded either way. Every
writer case is read back. polibfyaml serves as a second parser to check
against. The tests run under valgrind (no leaks, no invalid reads), as
pounix's do. A timing test parses a 1 MB `didChange` (full sync sends
the whole text on each edit). It must take a few milliseconds and stay
linear in the size.

## poclso

Each phase ends with named `test_server.py` tests passing under
`POCLS_TEST_SERVER`, and the transcript diff (D4.1e) for those tests
explained or empty. The module names below use the placeholder prefix
of D4.0g.

### Phase D4.4: a skeleton that gives diagnostics

Open. About 1,500 lines. The goal is the smallest server the editor can
use.

#### D4.4a. Build and layout

Open. `poclso/` with its `GNUmakefile` built with `-OC`: `make`,
`make check` (its Oberon unit tests, then `test_server.py` with
`POCLS_TEST_SERVER`), and `make install`, which installs `poclso` in
`$(PREFIX)/bin`. Builds go in `build/`, never `/tmp`.

#### D4.4b. `PlRpc` (`rpc.py`)

Open. Read headers to the blank line, then exactly `Content-Length`
bytes, from descriptor 0, with `UnixFiles.WaitReadable` for the time
limit. A malformed header is logged and skipped, not trapped. The
header and body are written to descriptor 1 in one write where
possible.

#### D4.4c. `PlServer`: the loop, dispatch and settings (`server.py`, part)

Open. A RopeTables table from method name to handler. Unknown methods
get -32601, a request before `initialize` gets -32002, and bad params
get -32602 with the JSON Pointer of the bad value. `initialize`
(capabilities as pocls gives them, position encoding as agreed),
`initialized`, `shutdown`, `exit` and the settings from
`initializationOptions` and `didChangeConfiguration`. The log, in
pocls's format (D4.1c). `--stdio`, `--log FILE` and `--version`
through ArgParser.

#### D4.4d. `PlPaths`, `PlUris`, `PlPositions`

Open. Paths over ropes (join, dirname, basename, splitext, normpath as
Python's `os.path` does, abspath, expanduser), with tests taken from
Python's behaviour. `file://` URIs both ways, with percent coding
(after `GeminiUrls`). Positions: utf-8 columns pass through, utf-16
columns are counted with `Utf8`, and an invalid byte counts as one
unit both ways. `test_positions.py`'s cases are ported first, as the
analysis advises.

#### D4.4e. `PlSha256`

Open. FIPS 180-4, tested with its vectors and against `hashlib` on
random inputs. Hex output as pocls's keys use it.

#### D4.4f. `PlRun`

Open. Runs poc with arguments as a list, a working directory, both
pipes read through `WaitAny` into ropes, and the time limit from
settings. It says whether the run ended, timed out or could not start.
"poc not found" is reported as pocls reports it.

#### D4.4g. Diagnostics for the open module

Open. `didOpen`/`didChange`/`didClose`/`didSave`, the pause before a
check, and `poc -check` on the scratch copy. `parse_output`
(`test_poc_output.py` ported) and `publishDiagnostics`. The scratch
directory is made at start, removed on `exit`, SIGTERM and SIGHUP
(through `StopRequests`, noticed in the loop), and a stale one is
removed at start through `Alive`.

Done when the `Scratch` test and the diagnostics part of
`test_everything` pass. From here on, poclso can be tried in Emacs.

### Phase D4.5: the interface cache (`poc.py`'s `Project`)

Open. About 1,500 lines. Interfaces are written bottom up with
`-emit-interface`. Also: file stamps (D4.2a), the poc stamp, library
ownership (`-print-library-path`, `poc -version`'s triple and model,
`<Module>.owner`; B7, B8), the dependency keys of E1, `modules.json`
of E2 (D4.0e), `-strict` on `-check` alone, and `importable`/`locate`.
Tests: `test_project`, `test_only_what_changed`, `test_restart`,
`test_library_module`, `test_library_interface`,
`test_stray_interface`, `test_hover_tries_again`, `test_strict` and
`test_many_opens`. The last guards against B2's quadratic time, which a
port can bring back unnoticed.

### Phase D4.6: the scanner and what it serves

Open. About 3,500 lines, the biggest phase.

#### D4.6a. `PlScanner` (`oberon.py`)

Open. Port `test_oberon.py` to an Oberon test module first, then the
scanner: header, outline, word at a position, completion context. Each
hand-written scan keeps the Python pattern it replaces in a comment.
The scanner works on the document's rope through iterators, not by
copying it to an array.

#### D4.6b. The scanner never traps

Open. A test feeds the scanner every prefix of every module in
Peaseblossom's `src`, and that text with each line in turn deleted. It
asks for the header, the outline and the word at a sample of positions.
No input may trap. pocls's rule that "it must never fail on half-typed
text" is a crash in Oberon, so it needs a test of its own here.

#### D4.6c. Hover, definition, outline, signature help

Open. `-show-module` and its cache, `summarize_interface` (E3), the
predeclared headings (port `Headings` from D4.1b), and the `M.Def`
files (read-only, `ChangeMode`). Tests: `test_hover_record`,
`test_outline_fields`, `test_signature_help`,
`test_signature_help_predeclared`, `test_across_lines`.

#### D4.6d. Completion and `PlMembers` (`members.py`)

Open. Fields and type-bound procedures after `x.`, imports, filtering.
`test_members.py` is ported. Tests: `test_completion`,
`test_completion_import`, `test_completion_filtered`, `test_members`.

### Phase D4.7: the name index and what it serves

Open. About 1,500 lines. `PlIndex` (`index.py`) reads `poc -check
-index`, with a binary search over `(line, column)` packed into one
integer. `test_index.py` is ported. Then references, document
highlights, prepare-rename and rename (within a module, across the
project, fields and type-bound procedures), `executeCommand`,
workspace symbols (port `InnerDeclarations`), indexing while idle, and
watched files (port `Watchers`). Tests: `test_index`,
`test_background_index`, `test_background_index_open`,
`test_definition_member_indexed`, `test_hover_external_indexed`,
`test_rename_*`, `test_workspace_symbols*`, `test_watched_files`,
`test_no_watched_files`, `test_no_background_index`. Then the whole
file passes with poc 0.19.0 (no `-index`) as well.

### Phase D4.8: parity, and the switch

Open.

#### D4.8a. The whole suite, everywhere

Open. All of `test_server.py` passes under `POCLS_TEST_SERVER`, with
poc 0.20.0 and with 0.19.0. That holds on Linux and on the three BSDs
pounix supports, and on konrad, where the user also runs pocls.

#### D4.8b. Transcripts and measurements

Open. The transcript diff (D4.1e) on Peaseblossom's source is empty or
each difference is explained. `measure.py` (D4.1f) on Peaseblossom and
pofltk goes in `docs/performance-results.md`. Expect check times equal
to pocls's, since the time is poc's, and memory well below pocls's 253
MB on pofltk.

#### D4.8c. A cache shared with pocls

Open. pocls, then poclso, then pocls again on one project and one
cache. No interface is rewritten that need not be (if D4.0e chose a
shared cache).

#### D4.8d. A long run

Open. A soak test: `measure.py` drives 10,000 edits and checks on
pofltk and watches memory. The collector over hours and ropes edited
thousands of times are what the analysis says poclso stresses that
podoc and polout don't.

#### D4.8e. Daily use

Open. Two weeks of poclso as the user's server in Emacs on Peaseblossom
and pofltk. Each oddity gets a B item in `PLAN.md`.

#### D4.8f. The editor restarts a dead server

Open. A trap ends poclso (no hook exists to recover). `oberon-pocls.el`
restarts the server when it exits without `shutdown` and lets the user
choose pocls or poclso. Recorded in oberon-mode-tweaks's `HANDOFF.md`.
Change `oberon-pocls.el` there, then copy it to emacs-config.

#### D4.8g. The switch

Open. When D4.8a to D4.8e are done, the user decides: poclso becomes
the server, and pocls is frozen as the reference, tagged, and kept for
the tests' transcripts. Or poclso is dropped. Keeping both developed is
not an option (`docs/poclso.md`, Risks). Install and packaging (E7)
then follow the chosen server.

### Phase D4.9: tasks

Open. After the switch, not before. Read the editor in one `Tasks`
task while poc's pipes are read in others. Kill a check that a newer
edit has made stale (E6). Answer scanner-only requests (hover,
outline, completion) while indexing runs. This is the gain pocls can't
offer without threads, and it is new design. It gets its own phases
when it starts.

## Rules for the port

These hold through every phase.

- **No trap on input.** Everything from the client goes through
  poJson's accessors. Nothing indexes an array without a test.
  `ASSERT` is kept for what poclso itself guarantees. The scanner has
  its own test of this (D4.6b), and so does the JSON parser (D4.3e).
- **Ropes inside, arrays at the boundary.** A path or message becomes
  an `ARRAY OF CHAR` only to call the system, with its length checked
  first. Never rely on `Platform.CWD` or `getEnv`'s fixed buffers to be
  big enough.
- **The specification is pocls's behaviour**: `test_server.py`, the log
  lines and cache layout of D4.1c, and the transcripts. Where poclso
  should differ, change pocls and its tests first, or record why the
  two differ.
- **Port, then improve.** Keep pocls's structure and names (`Project`,
  `check`, `index_of`) so the two can be read side by side, until D4.8g.
- **Track every pocls change** through D4.1d. A change to pocls during
  the port is ported in the same commit, or listed in this plan as an
  item.
- **poc bugs go to Peaseblossom**, under its rules, after asking. Work
  around them in poclso meanwhile, with a comment naming the bug.
- **Temporary files on disk**: `build/tmp` for tests, as now, never
  `/tmp`.

## Size, in brief

| Phase | What | Lines (estimate) |
|---|---|---:|
| D4.1 | test and tool changes in pocls (Python) | 200-300 |
| D4.2 | pounix additions (Oberon and C) | 400-600 |
| D4.3 | poJson with tests | 800-1,200 |
| D4.4 | skeleton: rpc, loop, paths, URIs, positions, SHA-256, run, diagnostics | 1,500-2,000 |
| D4.5 | interface cache | 1,500-2,000 |
| D4.6 | scanner, hover, definition, outline, signatures, completion, members | 3,500-4,500 |
| D4.7 | index, references, rename, symbols, idle indexing | 1,500-2,000 |
| D4.8 | parity work, `oberon-pocls.el` | small, but the longest wait |

About 9,000 to 12,000 lines of Oberon-2 in all, as the analysis
estimates. D4.1 to D4.3 are worth doing whether or not D4.4 ever
starts.
