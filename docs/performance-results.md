# pocls performance results

PLAN.md says phase C (a native server) is worth it only if phase B's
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
- **Phase C is not needed at this size.** A native server would save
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
- **Phase C is not needed at this size either.**
