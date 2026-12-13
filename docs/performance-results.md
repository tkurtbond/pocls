# pocls performance results

PLAN.md says D3 (a native server) is worth it only if D2's
per-edit cost (a poc run per check, plus the index) is too slow on real
projects. These are the numbers that decide that.

## 2026-12-12: Peaseblossom's own source

**What was measured.** Peaseblossom's compiler, its back ends, its
runtime and its driver: 65 modules, about 56,000 lines. Parser.Mod, the
module opened first, has 1,454 lines.

**Setup.**

- pocls: main at 95cf7c9, plus the hover and outline changes committed
  with these results.
- poc: Peaseblossom's pocls branch (f2b7c4d2), whose `build/bin/poc` has
  `-index`.
- Host: a 13th Gen Intel Core i9-13900HX (32 threads) running Linux
  x86-64, with Python 3.14.
- pocls settings: `-O2`, and an import path of `src/front`,
  `src/back/llvm`, `src/back/vax`, `src/back/vax/host`, `rtl/llvm`,
  `src/driver`, `src/driver/llvm` and `build/gen`.

**Method.**

- A script drove `python3 -m pocls --stdio --log LOG` as an editor
  would: open, change, and the requests below. (The second measurement
  below used `tools/measure.py`, the same steps in a script kept in the
  repository.)
- Each time runs from the request, or from the edit, to the line in
  pocls's log that says the work was done. Clean modules get no
  diagnostics, so the log is the only signal.
- The "poc" times are the ones pocls logs for its own run of poc.
- The script ran twice:
  - first with an empty cache directory;
  - then with pocls started again on the same cache, as after
    restarting the editor.

| Step | Empty cache | Started again |
|---|---|---|
| open Parser.Mod, checked | 0.64 s (poc 0.57 s; 12 interfaces written) | 0.16 s (poc 0.08 s; none written) |
| background indexing, all 65 modules, while idle | 4.40 s | 3.40 s |
| one module's index: median | 0.04 s | 0.04 s |
| one module's index: largest (VaxCodeGenerator, LLVMCodeGenerator, Poc) | 0.41, 0.38, 0.37 s | 0.24, 0.24, 0.14 s |
| a blank line added to a procedure body, checked | 0.38 s (poc 0.08 s) | 0.38 s (poc 0.07 s) |
| the edit undone, checked | 0.38 s | 0.38 s |
| open Lexer.Mod, checked | 0.06 s | 0.04 s |
| an exported constant added to Lexer.Mod in the editor: Lexer checked | 0.40 s (poc 0.08 s) | 0.34 s (poc 0.04 s) |
| ... then Parser.Mod, which imports it, checked | 0.80 s (poc 0.40 s; 7 interfaces written) | 0.79 s (poc 0.44 s) |
| the constant removed: Lexer checked | 0.34 s | 0.34 s |
| ... then Parser.Mod checked | 0.38 s | 0.42 s |
| references to `Lexer.NewText`, project-wide (6 in 4 modules) | 0.03 s | 0.03 s |
| the same again | 0.03 s | 0.03 s |
| workspace symbols, every symbol (5,336) | 0.38 s | 0.39 s |
| the same again | 0.02 s | 0.02 s |
| workspace symbols matching "parse" | 0.00 s | 0.00 s |
| outline of Parser.Mod | 0.01 s | 0.01 s |
| completion in Parser.Mod's body | 0.01 s | 0.01 s |
| the whole script | 10.95 s | 9.49 s |

All times include the 0.3 s pause pocls waits after an edit before it
checks.

### What they say

- **A check after an edit is cheap.** poc takes about 0.08 s; most of
  the 0.38 s an editor sees is the pause before the check.
- **The slowest wait is an importer's check after an interface edit.**
  It takes about 0.8 s, and most of that is poc writing the interfaces
  of the 7 modules between Lexer and Parser again.
- **Indexing is not something anyone waits for.** It runs while idle,
  one module at a time; no module took more than 0.41 s.
- **Requests that use the indexes are fast** (0.03 s or less), once the
  indexes exist. The first workspace-symbol request takes 0.38 s,
  because it reads every module's text.
- **D3 is not needed at this size.** A native server would save
  poc's start-up and re-reading of interfaces, but the per-edit cost is
  already well under the pause before a check.
- **Keeping the indexes on disk** (an open question in PLAN.md) would
  save only the 3.4 s of indexing while idle after a restart, which
  nobody waits for.

### Not measured

- pocls with the installed poc (0.19.0, without `-index`).
- Other hosts, and the VAX/VMS guest; pocls does not run there.
- Projects much larger than this one (but see pofltk, below).

## 2026-12-12: pofltk, a project six times larger

**What was measured.** pofltk, Oberon-2 bindings to the FLTK toolkit
and their tests and examples: 407 modules of its own, about 65,000
lines, plus the 31 of Peaseblossom's runtime on its import path. pocls
indexed 436 modules besides the one open. FlBrowsers.Mod (1,335 lines)
was opened first, then Fl.Mod (3,408 lines), which it imports.

**Setup.**

- pocls: main at 88110ec, plus the workspace-symbol and outline changes
  committed with these results.
- poc and host: as above (the pocls branch's poc, f2b7c4d2; the
  i9-13900HX; Python 3.14).
- pocls settings: pofltk's own `.pocls.json`: `-OC -clear-library-path`,
  and an import path of its source, test and example directories and
  `Peaseblossom/rtl/llvm`.

**Method.** `tools/measure.py`, run as

    python3 tools/measure.py --poc POC --cache DIR --log LOG \
        ~/Repos/Oberon/pofltk src/FlBrowsers.Mod src/Fl.Mod

It starts pocls on the project's root, so pocls reads the project's
`.pocls.json`; the script itself gives only poc and the cache
directory. The steps are those above: the interface edit adds an
exported constant after the second module's IMPORT list, the body edit
a blank line after the first module's first BEGIN, and the references
are to the second module's first exported procedure (`Fl.Live` here).
It ran with an empty cache, then started again on the same cache.

| Step | Empty cache | Started again |
|---|---|---|
| open FlBrowsers.Mod, checked | 0.35 s (poc 0.32 s; 6 interfaces written) | 0.10 s (none written) |
| background indexing, all 436 modules, while idle | 22.07 s | 25.12 s |
| one module's index: median | 0.04 s | 0.06 s |
| one module's index: largest | 0.69 s (examples' Unittests.Mod) | 0.13 s |
| a blank line added to a procedure body, checked | 0.36 s (poc 0.06 s) | 0.40 s |
| the edit undone, checked | 0.36 s | 0.40 s |
| open Fl.Mod, checked | 0.08 s | 0.10 s |
| an exported constant added to Fl.Mod: Fl checked | 0.40 s | 0.40 s |
| ... then FlBrowsers.Mod, which imports it, checked | 0.52 s (1 interface written) | 0.52 s |
| the constant removed: Fl, then FlBrowsers checked | 0.40 s, 0.52 s | 0.41 s, 0.54 s |
| references to `Fl.Live`, project-wide (665 in 18 modules) | 0.11 s | 0.12 s |
| workspace symbols, every symbol (12,810) | 0.55 s | 0.55 s |
| the same again | 0.04 s | 0.05 s |
| outline of FlBrowsers.Mod | 0.01 s | 0.01 s |
| completion in FlBrowsers.Mod's body (243 items) | 0.01 s | 0.01 s |
| pocls's peak memory (VmHWM) | 253 MB | 254 MB |
| the whole script | 25.26 s | 28.20 s |

The same script on Peaseblossom, with `-OC -clear-library-path` and
Parser.Mod and Lexer.Mod (not quite the settings of the run above):
open 1.14 s with an empty cache (24 interfaces written), 0.11 s started
again; indexing 65 modules 5.82 s and 3.66 s; Parser's check after
Lexer's interface edit 0.93 s and 0.97 s; peak memory 192 MB; the whole
script 10.35 s and 7.11 s.

### What they say

- **Opening, checking and the requests do not grow with the project.**
  They depend on the modules involved: an edit costs what it did on
  Peaseblossom, and references across 18 modules take 0.11 s.
- **Indexing does grow with it**: 22 to 25 s for 436 modules, at about
  0.05 s a module, one at a time while idle. Nobody waits for it, but a
  references or workspace-symbol request in those first 25 s waits for
  the modules it needs to be indexed first.
- **Starting again does not shorten indexing**, since the indexes are
  not on disk (the second run was a little slower, within the noise of
  a machine doing other work). That is the open question in PLAN.md;
  25 s while idle is still not something anyone waits for.
- **Memory stays modest**: 253 MB at the peak with 436 modules indexed,
  against 192 MB for 65.
- **D3 is not needed at this size either.**

## 2026-12-13: poclso against pocls (D4.8b, D4.8d)

**What was measured.** poclso, the server in Oberon-2 (D4), against
pocls, on the projects of the two sections above: Peaseblossom's source
(Parser.Mod, then Lexer.Mod) and pofltk (FlBrowsers.Mod, then Fl.Mod).

**Setup.**

- pocls and poclso: main at dbb0f73, plus the poclso changes committed
  with these results (references, and smaller tokens and names).
- poc: the installed 0.20.0 (e7fd1f17).
- Host: as above (the i9-13900HX; Python 3.14).
- Settings: each project's `.pocls.json`, both `-OC
  -clear-library-path`.

**Method.** `tools/measure.py` as above, with `--server` for poclso,
each server with an empty cache and then started again on it. Then
`--debounce 20 --soak 10000` on pofltk (D4.8d): after the steps, 10,000
more edits, each waited for until checked. Nine in ten add or take away
the blank line in FlBrowsers.Mod's body. Every tenth adds or takes away
Fl.Mod's exported constant, which checks FlBrowsers.Mod again too. A
references request follows every hundredth edit.

| Step | pocls, empty cache | poclso, empty cache | pocls, started again | poclso, started again |
|---|---|---|---|---|
| **pofltk** | | | | |
| open FlBrowsers.Mod, checked | 0.22 s | 0.24 s | 0.05 s | 0.06 s |
| indexing 436 modules while idle | 17.34 s | 21.55 s | 15.48 s | 19.60 s |
| a blank line added to a body, checked | 0.35 s | 0.37 s | 0.35 s | 0.37 s |
| an exported constant added to Fl.Mod: Fl checked | 0.37 s | 0.47 s | 0.37 s | 0.42 s |
| ... then FlBrowsers.Mod checked | 0.46 s | 0.57 s | 0.45 s | 0.52 s |
| references to `Fl.Live` (665 in 18 modules) | 0.12 s | 0.12 s | 0.12 s | 0.05 s |
| workspace symbols, every symbol (12,810) | 0.59 s | 0.72 s | 0.58 s | 0.70 s |
| the same again | 0.04 s | 0.06 s | 0.04 s | 0.06 s |
| peak memory (VmHWM) | 253 MB | 190 MB | 252 MB | 189 MB |
| the whole script | 20.33 s | 24.74 s | 18.25 s | 22.53 s |
| **Peaseblossom** | | | | |
| open Parser.Mod, checked | 0.73 s (24 interfaces written) | 0.82 s | 0.07 s | 0.07 s |
| indexing 65 modules while idle | 3.96 s | 4.92 s | 3.06 s | 3.71 s |
| a blank line added to a body, checked | 0.37 s | 0.38 s | 0.37 s | 0.43 s |
| an exported constant added to Lexer.Mod: Lexer checked | 0.40 s | 0.34 s | 0.35 s | 0.35 s |
| ... then Parser.Mod checked (7 interfaces written) | 0.70 s | 0.66 s | 0.70 s | 0.72 s |
| references to `Lexer.NewText` (6 in 4 modules) | 0.03 s | 0.08 s | 0.03 s | 0.08 s |
| workspace symbols, every symbol (5,336) | 0.39 s | 0.55 s | 0.40 s | 0.65 s |
| peak memory (VmHWM) | 193 MB | 111 MB | 193 MB | 113 MB |
| the whole script | 7.53 s | 8.77 s | 5.98 s | 6.96 s |

The soak on pofltk, from the warm state the steps leave:

| | pocls | poclso |
|---|---|---|
| 10,000 edits | 1,025 s | 1,150 s |
| mean check, FlBrowsers.Mod (10,005) | 0.069 s | 0.077 s |
| mean check, Fl.Mod (1,003) | 0.090 s | 0.114 s |
| memory (VmRSS) at the start | 252 MB | 192 MB |
| after 1,000 edits | 273 MB | 228 MB |
| after 10,000 edits | 273 MB | 230 MB |
| poclso's heap at exit | | 232 MB, 103 MB live, 1,576 collections |

The two soaks ran one after the other, with other measurements on
other cores (32 threads, load about 4).

### What they say

- **Checks take the same time**, within the noise: the time is poc's
  and the pause's. An edit costs about 0.37 s in either, as before.
- **poclso needs a quarter less memory on pofltk** (190 MB against 253
  MB), and two fifths less on Peaseblossom (111 MB against 193 MB).
  Its collector keeps up to twice what is live (D4.8b's census: live
  data at most about 100 MB on pofltk).
- **Memory stays flat over 10,000 edits** in both. Each grows in the
  first thousand, then stops: poclso at 230 MB, pocls at 273 MB.
- **poclso is slower at indexing, at references on the smaller
  project, and at the first workspace-symbol request**. Indexing takes
  about a fifth longer, references 0.08 s against 0.03 s, and workspace
  symbols 0.7 s against 0.6 s. None of these is something anyone waits
  for long. They are Enhancement E8.
- **Getting here took three changes found by measuring**:
  - References across the project took 0.33 s on pofltk. poclso
    looked up every module's imports again on every request, and each
    lookup made path ropes for every candidate. It now remembers each
    lookup for the request.
  - poclso's peak on pofltk was 333 MB. It now shares the texts of
    tokens and index names that are the same, and keeps each token
    array at its exact size.
  - A token took 64 bytes. With its positions in INTEGER, it now takes
    40.

## 2026-12-13: poclso as fast as pocls (E8)

**What was measured.** The same as the section above, after E8's
changes to poclso.

**Setup.** pocls and poclso: main at bcc10c6, plus the poclso changes
committed with these results. poc, host and settings as above.

**Method.** `tools/measure.py` as above, without the soak. To find the
costs, a scratch driver repeated one request (or one round of indexing)
while gdb sampled poclso's stack, or `perf record` its own time. The
driver also read the CPU time of the server and of its children (poc)
from `/proc`.

| Step | pocls, empty cache | poclso, empty cache | pocls, started again | poclso, started again |
|---|---|---|---|---|
| **pofltk** | | | | |
| open FlBrowsers.Mod, checked | 0.23 s | 0.24 s | 0.05 s | 0.06 s |
| indexing 436 modules while idle | 18.05 s | 17.84 s | 15.78 s | 15.68 s |
| a blank line added to a body, checked | 0.36 s | 0.36 s | 0.35 s | 0.36 s |
| an exported constant added to Fl.Mod: Fl checked | 0.37 s | 0.43 s | 0.37 s | 0.45 s |
| ... then FlBrowsers.Mod checked | 0.45 s | 0.53 s | 0.45 s | 0.55 s |
| references to `Fl.Live` (665 in 18 modules) | 0.11 s | 0.04 s | 0.12 s | 0.02 s |
| workspace symbols, every symbol (12,810) | 0.56 s | 0.49 s | 0.56 s | 0.49 s |
| the same again | 0.04 s | 0.05 s | 0.04 s | 0.05 s |
| peak memory (VmHWM) | 253 MB | 183 MB | 253 MB | 188 MB |
| the whole script | 20.99 s | 20.63 s | 18.56 s | 18.32 s |
| **Peaseblossom** | | | | |
| open Parser.Mod, checked | 0.67 s | 0.71 s | 0.08 s | 0.06 s |
| indexing 65 modules while idle | 3.81 s | 4.06 s | 3.06 s | 3.26 s |
| references to `Lexer.NewText` (6 in 4 modules) | 0.03 s | 0.02 s | 0.03 s | 0.01 s |
| workspace symbols, every symbol (5,336) | 0.39 s | 0.48 s | 0.40 s | 0.56 s |
| peak memory (VmHWM) | 193 MB | 108 MB | 193 MB | 107 MB |
| the whole script | 7.29 s | 7.49 s | 5.91 s | 6.11 s |

The CPU time while indexing pofltk, from the scratch driver:

| | pocls | poclso before E8 | poclso after E8 |
|---|---|---|---|
| the server itself | 3.81 s | 4.53 s | 3.36 s |
| poc, its children | 15.23 s | 15.30 s | 15.78 s |

### What they say

- **poclso is now as fast as pocls**, or faster, at nearly everything.
  Indexing pofltk takes the same time. References take a third of
  pocls's time, and workspace symbols on pofltk a tenth less.
- **What made it slow, and the changes**:
  - **Each run of poc cost 5 ms more.** Once poc closed its pipes,
    PlsRun slept 5 ms before reaping it, and it was seldom reaped
    sooner. Over pofltk's 436 modules that came to 2 s. The pause now
    starts at 0.1 ms and doubles.
  - **Each file was read again whenever it was needed.** References
    read every module three times, and the garbage collections those
    reads started were most of the request. Each new rope also made
    `IndexOf` compare whole texts. `TextOf` now keeps a file's text
    while its stamp is unchanged and more than two seconds old (as
    `ListKept` keeps a listing). It returns the same rope, which the
    index already holds, so memory did not grow.
  - **SHA-256 went a character at a time through a rope iterator.**
    That was most of poclso's own time while indexing. It now copies
    4 KB at a time with `Ropes.Blit`. It also keeps each file's hash
    by stamp, because a check hashes the `.sym` of every library
    module it imports. And it keeps the hash state after each
    module's text for as long as the text is the same rope.
  - Smaller costs: `Locate` made each search directory absolute for
    each candidate. Workspace symbols lowered every name for an empty
    query, and found the modules gone with a quadratic search.
- **Two steps are still slower, by about one garbage collection.** They
  are Peaseblossom's first workspace-symbol request (0.48–0.56 s against
  0.39 s; the scratch driver, run alone, gave 0.46 s against 0.45 s)
  and the check of Fl.Mod after its interface changes (0.43 s against
  0.37 s). poclso's own time left while indexing is mostly allocation:
  the runtime's free-list search, splitting and sweeping. Allocating
  less is Enhancement E9.

## 2026-12-13: poclso allocating less (E9)

**What was measured.** The same as the section above, after E9's
changes to poclso.

**Setup.** pocls and poclso: main at 09fa63a, plus the poclso changes
committed with these results. poc, host and settings as above. A run
made while other programs loaded the machine was thrown away and made
again.

**Method.** `tools/measure.py` as above. The costs were found with
`perf record --call-graph lbr` of poclso while it indexed pofltk, from
the scratch driver of E8, which also read the server's CPU time from
`/proc`. A soak of 200 edits (`--soak 200`) on pofltk followed.

| Step | pocls, empty cache | poclso, empty cache | pocls, started again | poclso, started again |
|---|---|---|---|---|
| **pofltk** | | | | |
| open FlBrowsers.Mod, checked | 0.21 s | 0.20 s | 0.06 s | 0.06 s |
| indexing 436 modules while idle | 17.79 s | 16.54 s | 16.03 s | 14.17 s |
| a blank line added to a body, checked | 0.36 s | 0.35 s | 0.35 s | 0.35 s |
| an exported constant added to Fl.Mod: Fl checked | 0.37 s | 0.36 s | 0.37 s | 0.37 s |
| ... then FlBrowsers.Mod checked | 0.46 s | 0.45 s | 0.46 s | 0.46 s |
| references to `Fl.Live` (665 in 18 modules) | 0.12 s | 0.03 s | 0.12 s | 0.06 s |
| workspace symbols, every symbol (12,810) | 0.57 s | 0.14 s | 0.57 s | 0.15 s |
| the same again | 0.04 s | 0.04 s | 0.04 s | 0.05 s |
| peak memory (VmHWM) | 254 MB | 149 MB | 253 MB | 145 MB |
| the whole script | 20.74 s | 18.75 s | 18.81 s | 16.26 s |
| **Peaseblossom** | | | | |
| open Parser.Mod, checked | 0.72 s | 0.72 s | 0.07 s | 0.06 s |
| indexing 65 modules while idle | 3.86 s | 3.46 s | 2.96 s | 2.51 s |
| an exported constant added to Lexer.Mod: Lexer checked | 0.38 s | 0.33 s | 0.34 s | 0.34 s |
| ... then Parser.Mod checked | 0.66 s | 0.63 s | 0.67 s | 0.63 s |
| references to `Lexer.NewText` (6 in 4 modules) | 0.03 s | 0.05 s | 0.03 s | 0.02 s |
| workspace symbols, every symbol (5,336) | 0.40 s | 0.05 s | 0.40 s | 0.05 s |
| peak memory (VmHWM) | 194 MB | 103 MB | 193 MB | 100 MB |
| the whole script | 7.40 s | 6.40 s | 5.81 s | 4.79 s |

poclso while indexing pofltk, from the scratch driver and from the
heap line poclso logs as it exits:

| | before E9 | after E9 |
|---|---|---|
| the server's own CPU time (pocls: 3.81 s) | 3.31 s | 1.83–2.03 s |
| samples in the collector and allocator, of all | 7,961 of 14,525 | 2,077 of 6,677 |
| garbage collections | 52 | 20 |

### What they say

- **poclso is now faster than pocls at every step measured**, or the
  same, and its peak memory is a little over half of pocls's. The two steps E8 left slower
  are fixed. Peaseblossom's first workspace-symbol request takes
  0.05 s (0.48–0.56 s before, pocls 0.40 s). The check of Fl.Mod after
  its interface changes takes the same time as pocls's (0.43 s before).
- **What allocated most, and the changes**:
  - **Every token was a new rope.** The scanner now interns token texts
    while indexing, so a name seen before makes no new rope. `Tokenize`
    fills an array it keeps and copies only the tokens found.
    Workspace symbols use the tokens the module's index already holds,
    instead of scanning the text again.
  - **Each check found every imported module's source again** for each
    module importing it, making paths absolute each time. It now finds
    each once, and keeps what it found until a document is opened or
    closed, the settings change, or a directory searched changes. A
    module's header is kept while its text is the same rope.
  - **Reading poc's index made a rope of every field of every line.**
    It now reads the fields from the characters and makes a rope only
    for a new name. Column conversion returns at once when the line
    before the column is ASCII.
  - **poc's output was read into a new piece for each read.** PlsRun
    now reads into buffers it keeps and makes one rope of each.
- **Workspace symbols kept as records** instead of JSON were tried and
  dropped. Every request then made its JSON again, so a request for
  every symbol raised pofltk's peak to 175 MB, and the second request
  took 0.09 s. Writing the JSON straight into the reply needs a change
  to poJson; E10.
- **The soak** of 200 edits on pofltk held at 212 MB resident from the
  80th edit on (heap 214 MB, live 73 MB at exit).

## 2026-12-13: poclso's workspace symbols written as sent (E10)

**What was measured.** The same as the section above, after E10: poclso
keeps workspace symbols as records and writes the reply straight from
them through a `Json.Writer` (poJson E2), instead of keeping them as
JSON objects.

**Setup.** poclso: main at 602b7f4, plus the changes committed with
these results, built against poJson with E2. poc, host and settings as
above. pocls was not measured again; its figures are in the section
above.

**Method.** `tools/measure.py` as above, then a soak of 200 edits
(`--soak 200`) on pofltk. The heap figures are from the line poclso
logs as it exits.

| Step | after E9, empty cache | after E10, empty cache | after E9, started again | after E10, started again |
|---|---|---|---|---|
| **pofltk** | | | | |
| indexing 436 modules while idle | 16.54 s | 16.44 s | 14.17 s | 14.02 s |
| an exported constant added to Fl.Mod: Fl checked | 0.36 s | 0.37 s | 0.37 s | 0.37 s |
| workspace symbols, every symbol (12,810) | 0.14 s | 0.06 s | 0.15 s | 0.07 s |
| the same again | 0.04 s | 0.03 s | 0.05 s | 0.04 s |
| peak memory (VmHWM) | 149 MB | 141 MB | 145 MB | 143 MB |
| the heap at exit, and what was live | 213 MB, 100 MB | 144 MB, 68 MB | 198 MB, 93 MB | 148 MB, 69 MB |
| the whole script | 18.75 s | 18.60 s | 16.26 s | 16.02 s |
| **Peaseblossom** | | | | |
| workspace symbols, every symbol (5,336) | 0.05 s | 0.04 s | 0.05 s | 0.04 s |
| peak memory (VmHWM) | 103 MB | 95 MB | 100 MB | 93 MB |
| the heap at exit, and what was live | 130 MB, 61 MB | 105 MB, 49 MB | 132 MB, 62 MB | 101 MB, 47 MB |
| the whole script | 6.40 s | 6.23 s | 4.79 s | 4.63 s |

The 200-edit soak on pofltk held at 155 MB resident from the 160th edit
on, against 212 MB after E9 (heap 156 MB, live 73 MB at exit).

### What they say

- **A request for every symbol no longer grows the heap.** After E9 it
  built a JSON object for each symbol, kept from request to request:
  17 MB of pofltk's live memory. Now the reply is written from records
  of about 60 bytes each, and the request takes half the time. On
  pofltk the heap at exit is a third smaller, and what stays
  resident through a long session of edits a quarter smaller.
- **Records alone were not enough** (E9): with the JSON objects made
  again for each request, the peak rose to 175 MB. The objects had to
  go from the reply too, hence `Json.Writer`, a value whose program
  writes it.
- The other steps are unchanged.
