# The plan for pocls

pocls is to be a language server for Oberon-2 that gets everything it
knows about a program from poc, the Peaseblossom compiler, so that the
editor and the compiler never disagree. It is built in phases; each
is useful on its own, and the later ones are taken only if the earlier
ones leave something worth having.

- **A.** A server that runs poc as a program and reads what it prints.
  Nothing in poc changes. (Done: this directory.)
- **B.** Small changes to poc's front end, and a `-dump-index` mode, so
  that poc can say what each name refers to; the server from phase A
  reads the index.
- **C.** Possibly: a server written in Oberon-2 that links poc's front
  end and keeps it in memory.
- **D.** Possibly: poclso, phase A's server rewritten in Oberon-2, still
  running poc through its command line (`docs/poclso.md`).

## Phase A: the wrapper

Python 3, standard library only; LSP on standard input and output.

1. **Diagnostics from `poc -check`.** The editor's text is written to a
   scratch directory under its own file name and checked there, and poc's
   file names are mapped back. Columns are converted from poc's 1-based
   bytes to the encoding the client asked for (utf-8 when offered, else
   utf-16). A message's range runs to the end of the word it points at
   (`M.x` as a whole). Notes become related information.
2. **Interfaces of imported modules.** `-check` reads `.sym` files and
   never compiles imported source, so pocls writes them: for each module
   imported, it finds the source (open in the editor first, then the
   importing module's directory, then the import path), does the same for
   that module's imports, and runs `-emit-interface` into a cache of its
   own that is first on the import path. A module is redone only when its
   text, or an interface it imports, has changed; on errors the last good
   interface stays and the module is not tried again until something
   changes. Errors found in an imported module are shown in that
   module's file. Modules with no source (the runtime's, libraries') are
   left to poc's library path.
3. **Rechecks.** After an edit, once typing pauses (300 ms), every open
   module is checked again, the edited one first, since a change to one
   module can break those that import it.
4. **Hover** from `poc -show-module` for `M.x` and module names; from
   the scanner for the module's own names.
5. **Definition** from the scanner: module names, `M.x` (top-level
   declarations of M's source), and the module's own names, nearest
   scope first. For a module with no source (from a library), a
   read-only `M.Def` holding `poc -show-module`'s text, written under
   the cache directory and never checked.
6. **Outline** from the scanner.
7. **Configuration**: `.pocls.json`, `initializationOptions`, and
   `pocls` settings: poc's path, the import path, extra arguments (the
   size model in particular), `-strict` for the modules being edited,
   the pause, the cache directory.

Tried on Peaseblossom's own source in eglot (Emacs 30.2, batch, driven
by `tools/try-eglot.el`, with stage 1's import path and `-OC`):

- Parser.Mod and Poc.Mod check clean, as they should. A check of
  Parser.Mod takes 1.4 s the first time (24 interfaces written, the
  runtime's from `rtl/llvm` among them) and 0.18 s after; Poc.Mod 1.5 s
  the first time, 0.5 s after an edit to Parser.Mod (one interface
  rewritten).
- An unsaved error shows 0.5 s after the edit (0.3 s of that is the
  pause). Renaming an exported procedure of Parser.Mod, unsaved, shows
  both uses in Poc.Mod as errors 1 s later.
- Hover and definition on `M.x`, module names, local variables and
  procedures all answered correctly; the outline has the module's 61
  declarations.
- Found and fixed: eglot sends `didChangeConfiguration` straight after
  initialize, which made pocls forget its cache and write every
  interface twice; settings that have not changed are now ignored.

Still to do in phase A:

- [done] Bug: opening many files at once took time quadratic in their
  number. `didOpen` queued every open document for a check at once, and
  `run` checked them all before reading the next message, so opening n
  files in a row checked 1 + 2 + ... + n of them; `didClose` rechecked
  every open document too. Found on 2026-12-10, testing pofltk's
  `.pocls.json` with a driver that opened its 412 `.Mod` files at once:
  after 30 minutes pocls had read only the 198th `didOpen`. An editor
  opening a few files wouldn't notice; restoring a session with many
  buffers (Emacs' desktop) would. Fixed:
  - `run` checks only once no message is waiting (or `MAX_DELAY`, 2 s,
    past the pause, should the client never stop), so a burst of opens
    gets one round of checks;
  - `didOpen` and `didClose` of a file whose editor text is the file's
    on disk check only that file: the other open modules saw that text
    already. Otherwise every open module is checked again, as before.
    (Except where another source of the module comes before the opened
    one on an importer's search path: `Project.locate` takes an open
    source first, so the importer sees it only at its next check.)
  `test_many_opens` opens 30 modules in a burst and counts the log's
  `checked` lines: 30, where the old server gave 465. pofltk's 412,
  opened in one burst, now take 41 s, one check each.
- [done] After an edit, run poc again only on the open modules whose
  check could come out differently. `Project.check` keeps, for each
  open module, a key made of its text, `-strict`, and the name, path and
  hash of every interface poc reads for it (the cache's, a library's,
  or a `.sym` on the search path), directly or not. When the key is the
  one poc was last run with, the check is "unchanged" (the log says so)
  and its diagnostics stand. `didOpen` forgets the key, so reopening a
  file shows its messages again. So an edit inside a procedure body
  checks the edited module only; an edit to what it exports checks its
  importers too. `test_only_what_changed`.
  That made poc's part small, and showed the Python's: every module the
  check visits was scanned whole, three times, to read its header.
  `oberon.header` scans only as far as the header goes. On Peaseblossom
  (`-OC`, Lexer, Parser and Poc open), an edit to a procedure body in
  Lexer took 0.88 s to check all three; now 0.15 s, Lexer checked and
  the other two unchanged.
- [done] Keep the cache's keys on disk, so a restarted server does not
  rewrite every interface. `modules.json`, beside the `sym` directory,
  holds for each module whose interface was written without errors the
  key it was written from and the hash of the `.sym` it wrote; it is
  ignored when poc's binary (its path, size and time) is not the one
  that wrote it. A module whose `.sym` no longer has that hash (replaced
  by another pocls using the same cache, or written from another source
  of the module) is written again, which also fixes that case within one
  server. Modules with errors are not kept, so a restarted server shows
  their messages again. Two servers share the file by reading it again
  and merging before each write. On Peaseblossom's front end (`-OC`,
  stage 1's import path), the first check of Parser.Mod after a restart
  went from 1.4 s (24 interfaces) to 0.3 s (none). `test_restart`.
  A library rebuilt since is noticed too: its interfaces are part of
  the key (below).
- [done] Hover on a module name showed the whole interface (Lexer's is 80
  lines, SyntaxTree's 116). An interface longer than 24 lines is now
  summed up (`poc.summarize_interface`): MODULE and IMPORT as they are,
  each CONST, TYPE and VAR section as one line of its first 8 names and
  how many there are, and the headings of the first 20 procedures. Lexer
  is 9 lines, SyntaxTree 5; hover on `M.x` still gives x's whole
  declaration.
  Found on konrad: a module hover gave only `MODULE Modules`, and kept
  giving it. `show_module` remembered a failed `-show-module` for the
  server's life, and a remembered answer outlived an interface rewritten
  by another pocls sharing the cache. A failure is no longer kept, and
  an answer is kept under the hash of the `.sym` poc reads.
  `test_hover_tries_again`.
  Then on konrad the hover still showed only `MODULE Lexer;`: Emacs 30's
  eglot gives eldoc a hover's text up to its first newline for the echo
  area (`eglot-hover-eldoc-function`, `:echo`), whatever the eldoc
  settings; `C-h .` shows the rest. So a module hover's first line now
  ends with what the module exports (`poc.count_interface`):
  `MODULE Lexer;  (* 67 constants, 4 types, 4 procedures *)`. Any
  hover of more than one line needs a first line that makes sense alone.
- [done] Try it in an interactive Emacs, with a real Oberon-2 mode
  (MELPA's oberon.el, through oberon-mode-tweaks' `oberon-pocls.el`).
  In daily use it found two bugs:
  - one Emacs ran four pocls for one project: oberon-mode never runs
    `after-change-major-mode-hook`, so eglot did not join a newly
    opened file to the project's server, and `eglot-ensure` started
    another. Fixed in `oberon-pocls.el` (see its HANDOFF.md);
  - definition and hover on the module's name in `IMPORT a := M` found
    nothing (only the alias `a` was looked up). Fixed; `test_everything`.
- [done] `_sym_of` looked for a `.sym` in the importing module's directory
  too, which neither `-check` nor `-show-module` reads, since both run in
  a scratch directory with only the cache and the import path given. So
  a check key or a hover's cached answer could depend on a file poc never
  reads, and miss a change to the one it does. It now looks where poc
  looks: the cache, then the import path. `test_stray_interface`.
- Workspace folders beyond the first; a project with several import
  path roots.
- Library projects: modules compiled with `-library` and found through
  the library path rather than as source. (Definition already falls
  back to a library module's interface, `M.Def`.)
- [done] Take a module that a library on the library path has from that
  library, as poc does (its users' guide: "A module a library on the
  path has is always taken from it, never compiled"). pocls wrote an
  interface for any module whose source it found, even one poc takes
  from a library: in ova_cg_po (2026-12-10), with ArgParser's directory
  on the import path, checking `ArgParser.Mod` found the voc-only
  `Err.Mod` beside it while the project's modules found the runtime's
  `Err`, so pocls wrote `Err`'s interface from both into the one cache.
  Now:
  - when its settings are set, pocls asks poc (with the settings'
    arguments) for its library path (`-print-library-path`) and its
    target and size model (`-version`); a module is a library's when
    `<dir>/<triple>/<model>/<Module>.owner` exists under one of those
    directories (`<model>-g` first under `-g`), as poc's
    `Libraries.FindOwner` decides;
  - no interface is written for a library's module, and the key of a
    module that imports one holds the library's `.sym`, so a library
    rebuilt is noticed;
  - definition goes to a library module's source (as found beside the
    importer, then on the import path) only when the `.sym` that
    `-emit-interface` writes from it is the library's byte for byte;
    else to `M.Def`. (Comparing `-show-interface` with `-show-module`
    does not do: the one names a type by its alias,
    `CardinalTypes.Card64`, the other by what it stands for,
    `SYSTEM.CARD64`.)
  On Peaseblossom's front end Parser.Mod's first check writes 12
  interfaces, not 24 (the runtime's come from poc's library), in 0.8 s
  rather than 1.4 s; definition of `Files.Old`, `Out` and `Err` from
  Poc.Mod reaches `rtl/llvm`'s sources. `test_library_module`.
  `-library-path` and `-import-path` in `arguments` are now made
  absolute against the root, since poc runs in other directories.
- Cancel a check that a newer edit has made useless (poc runs are short
  now, so the loop simply finishes the check first).
- Packaging alongside poc's (Fedora, the BSDs).

What phase A cannot do well, because poc does not say it:

- what a name refers to (definition is a guess by text; references,
  renaming and completion are not possible);
- the type of an expression, for hover;
- where a procedure, record or statement ends, and which names are in
  scope at a position;
- more than the first parse error: one missing `;` gives many messages,
  and a parse error stops the semantic check of the whole module.

## Phase B: changes to poc

These go into Peaseblossom under its own rules (its `AGENTS.md`: checked
on atla, cymoril, artos and alerik before each commit, and measured on
the VAX/VMS guest). The rule for every one of them: **with the new flags
off, poc must compile as fast and in as little memory as it does now, on
every host and on VAX/VMS.**

### What is needed

1. **Collected diagnostics.** `Diagnostics.Error` writes straight to
   `Err`. Keep that as the default, and add a mode that also records
   each message (severity, file, line, column, text) so that
   `-dump-index` can include them, and so a later server (phase C) can
   collect them without parsing text. Warnings as a severity, if poc
   gets any.
2. **Parser recovery.** Resynchronize at statement and declaration
   boundaries (`;`, `END`, `ELSE`, `ELSIF`, `UNTIL`, `BEGIN`, `PROCEDURE`,
   `CONST`, `TYPE`, `VAR`), so that one mistake gives one message, and
   let the semantic check run on what parsed. This helps every user of
   poc, not just pocls.
3. **What each name refers to.** When it resolves a name, the checker
   knows the `Object` it found but keeps nothing; the back ends look the
   name up again. Under a flag, record it:
   - in `DesignatorDesc` and `FieldSelectorDesc` as one pointer field
     each: they are 28 and 24 bytes in a 32-byte block on VAX/VMS (16-byte
     granules, 8-byte header, 4-byte pointers under `-OC`), so the field
     costs no memory there;
   - not on expression nodes: `BinaryExprNode` fills its block exactly,
     and a field there would make every one 16 bytes larger. Types of
     expressions for hover can be recomputed for the one expression asked
     about instead.
4. **Ends of things.** AST nodes have a start (`line`, `column`) only.
   Record the line and column of a procedure's `END`, a record's `END`
   and a module's `END`, for outline ranges and scopes. A procedure is
   one node per procedure, so this is cheap; statements need not change.
5. **`-dump-index`.** After a successful (or recovered) check, write for
   the module: every declaration (name, kind, export mark, position, end,
   type as poc prints it in `-show-module`, enclosing scope); every use
   of a name (position, length, and the declaration it refers to, as
   module + scope path + name for imported ones); the diagnostics. A
   simple line-oriented text format, versioned, written by a new module
   that only the LLVM driver imports.

### Design, from reading poc (Peaseblossom 04cad9b8, 2026-12-11)

Read without changing anything. The work itself goes on a `pocls` branch
in Peaseblossom (`AGENTS.md`).

What poc has already:
- **The end of a procedure:** `ProcDeclNodeDesc.endLine`/`endColumn`
  (its `END`, for the trap at a function's end). A module's `END` and a
  record's `END` are not recorded: `ModuleNodeDesc` has only `endName`,
  and `RecordTypeNodeDesc` has `baseType` and `fields`.
- **Where each declaration is:** `SymbolTable.ObjectDesc.declLine`/
  `declColumn`, set by `Insert` for every class. A field has its
  declaration through `Types.FieldDesc.fieldList` (a
  `SyntaxTree.FieldListNode`), when it was read from source.
- **One place where names are looked up:** `SemanticActions.FindQualified
  (scope, qualifier, name, line, column)`, called from 8 places:
  designators (`CheckDesignator`), qualified types, procedure values,
  `WITH` guards and others. Fields and type-bound procedures are found
  in `CheckDesignator`'s loop over the selectors.
- **No parser recovery:** `ExpectToken` reports and advances, nothing
  more. (Step 3 below changes that.)
- **No collected diagnostics:** `Diagnostics.Error` writes to `Err` and
  counts.

A change to the earlier sketch (item 3): **a field in the tree cannot hold
what a name refers to.** `SymbolTable` imports `SyntaxTree`, so
`DesignatorDesc` cannot have a `SymbolTable.Object` field; it would take a
base record that `ObjectDesc` and `Types.FieldDesc` both extend. Instead:
- **A hook, not a field.** `SemanticActions` gets an exported procedure
  variable, NIL by default:
  `recordUse*: PROCEDURE (line, column, length: INTEGER; obj: SymbolTable.Object)`,
  with another for fields and type-bound procedures. `FindQualified`
  calls it when it finds something and it is not NIL; so does the
  selector loop.
- **Costs nothing when off.** One test of a global per lookup. No memory
  in the tree, no lists, no `.sym` change. Nothing is new in the VMS
  image except that test and the variables.
- **The index writer** is a new module, imported only by the LLVM
  driver. It sets the hooks when `-index` is given with `-check`, and
  writes the index to standard output. Messages stay on standard error.
  A lookup made twice for one name (`CheckDesignator`, then
  `CheckProcedureValue`) is written once, deduplicated by position.

The index as built (steps 1 and 2, on Peaseblossom's `pocls` branch,
not yet merged; Peaseblossom's `reference-guide.md`, section 8, "The name
index", is the full description). It goes to standard output in place
of "semantic OK"; messages stay on standard error. `@L:C` is a
declaration in this module, by its position:
```
poc-index 2                              (1 before step 2b)
decl L C kind name mark scope [module]   (kind: const type var param proc module;
                                          mark: * - .; scope: @L:C or -)
decl L C field name mark scope record   (record: its path, T, P.base, T.f,
decl L C method name mark - record        A.element; - if it has none)
     [overrides @L:C | M.record.name | -] (step 2b: the one it overrides)
use L C text @L:C                        (text as written: x or M.x)
use L C text M.x                         (M the imported module's own name)
use L C name M.record.name               (a field or type-bound procedure of
                                          a record M declares)
range L C endL endC                      (the procedure, record or module
                                          at L C: step 4)
```
- A procedure's `L C` is its name's. Any other `L C` is the name's or
  before it (a receiver's `(`, a `WITH` guard's `WITH`, a member's `.`):
  the name is the first one so spelt at or after it. No length is given.
- A procedure declared forward, type-bound or not, is declared at its
  body; the forward declaration's name is a use of it. A receiver's type
  name is a use at the receiver's `(`.
- A member of an imported record with no path (a variable's own record
  type) is left out. `x.P^` is a use of the base type's `P`.
- A `WITH` guard's narrowed variable is not a declaration: its uses point
  to the variable narrowed.
- A module with semantic errors still has an index; one that does not
  parse has none. Predeclared names are left out.
- Cost: on atla, checking `SemanticActions.Mod` takes 0.05-0.06 s plain
  and 0.07 s with `-index` (9309 lines of index, step 2). Checked over
  all of poc's source: every entry's name is where the contract says, and
  every `@L:C` is a declaration of that name (100714 entries).

pocls reads the index (`pocls/index.py`) when `poc -help` lists
`-index`, and keeps phase A's guesses otherwise: exact definition and
hover, references, document highlights, and rename within a module. A
member of a record with a path is named across modules as ("ext", M,
"record.name"). References to what a module declares at its top level,
its records' members included, reach every module of the project that
imports it, directly or through others (`Project.users_of`); a module
that is not open is checked for its index when first needed
(`Project.index_for`). Hover describes a parameter, a field or a local
name from its declaration's text; the outline's procedures end where the
index says.

Merged into Peaseblossom's main on 2026-12-11 (37902763), steps 1 to 4
and 2b. Each step passed the host gate on atla, cymoril, artos and
alerik, and was measured on the VAX/VMS guest (below, "Keeping VAX/VMS
as it is", and Peaseblossom's PLAN item 25): no slower, and the higher
peaks are when the heap grows, not what poc keeps. 2b is not in the VMS
image.

Open:
- a Peaseblossom release with `-index`, so that an installed poc has
  it; until then pocls uses it only with a poc built from main, and
  works without it as before.

Open, in pocls's use of the index:
- references across the project (built 2026-12-11) no longer wait for
  each module that is not open to be checked the first time: while
  idle, pocls lists the project's modules (`Project.sources`) whose
  index is not of their text and checks them one at a time
  (`Server.warm_step`, between messages), after the settings are read
  and each time a module is opened or closed; the setting
  `indexInBackground` (default true) turns it off. A request that comes
  during a run waits for that one run. A source changed on disk by
  something other than the editor (built 2026-12-11) is indexed again
  while idle, and the open modules are checked again: pocls registers
  for `workspace/didChangeWatchedFiles` when the client can register it
  (eglot can), the workspace's sources, and with relative patterns the
  import path's directories outside it (`server.file_watchers`),
  registered again when the import path changes. Open: with a client
  that cannot, such a change is seen only at the next open or close, or
  when a request needs it; the indexes are not kept on disk, so a pocls
  started again checks the project again (below, "Open questions");
- hover describes a declaration from its text (`oberon.declaration_text`,
  a guess by the scanner from where the index puts the name); a record
  that a type, variable or field declares is shown as written, from
  its `RECORD` to the `END` the index gives (built 2026-12-12;
  `oberon.with_record`, dedented, cut after 40 lines). A name another
  module with a source declares is described from that source by its
  index, made for the request if need be, as definition does (built
  2026-12-12; `server._external_hover`): a field of an imported
  record had no hover before. A library module's names are still
  described from its interface (`poc -show-module`). Open: the rest
  is still a guess, e.g. a constant's expression runs to the scanner's
  idea of the statement's end;
- rename is refused for an exported name, an import, and a parameter of
  a forward-declared procedure (the forward declaration's parameters are
  not in the index); an exported name is renamed across the project
  instead (below). A type-bound procedure is renamed with those it overrides and those
  that override it (`Index.override_family`), from a format 2 index
  only, and refused when one of them is exported or overrides one an
  import declares;
- rename across the project (built 2026-12-11, as the user asked: an
  action of its own, presented differently from ordinary rename, which
  stays within one module and refuses an exported name, its message
  naming the other action): the command `pocls.renameAcrossProject`
  (`workspace/executeCommand`; README). The family of a type-bound
  procedure reaches across modules by the importing modules'
  `overrides M.record.name` (`Server._family_across`); the places are
  found as references are (`Project.users_of`, `Project.index_for`). A
  preview answers what would change; the edit goes by
  `workspace/applyEdit`, annotated `needsConfirmation`. In Emacs,
  `oberon-pocls.el`'s `oberon-pocls-rename-across-project` (`C-c C-r`)
  lists the modules and the places in each, asks, then has pocls apply
  it with eglot's own confirmation off. The modules that can name the
  target are checked while idle beforehand (above), or, those not
  reached yet, when it is asked for. A module whose text has neither the
  target's name nor, for a member, the new name (an identifier token,
  by the scanner) is passed over before its index is needed (built
  2026-12-11): it can neither name the target nor declare a member that
  clashes, so its errors no longer stop the rename; before, any module
  with errors that imported the declaring module did. Open: one with
  errors that has either name still stops it; a new name is
  checked against the declaring modules' text, the members their
  records' base types have (below), the members declared by the
  modules that name the target, and (built 2026-12-11) the members of
  an extension of the record in a module that does not name the target
  (`Server._extending`, by `members.Resolver.base_names`: the names a
  record's base types go by, through aliases, read by text); before,
  a field there was a duplicate poc reported and a type-bound procedure
  there with the same signature came to override the target silently;
- renaming a field or a type-bound procedure (built 2026-12-11) checks
  the new name against the members of its record's base types, an
  imported one's from its interface (`members.py`), so that a base this
  module never names is seen too (`Server._base_with`); before, a
  type-bound procedure could come to override one silently, and a field
  was a duplicate poc reported. A base's member that its module does
  not export is not seen, as poc does not see it;
- workspace symbols (built 2026-12-11): the project's modules'
  top-level declarations, by the scanner's outline (kept per module
  while its text is the same), never by poc, so a query does not wait
  and a module that does not parse has them. Fields (also of records
  in VAR and in local types) and the constants, types and procedures
  declared in procedures, each under what contains it
  (`Inner.Outer.L`), come from the module's index when there is one of
  its current text (built 2026-12-11; with a poc that has `-index`):
  an open module's after its check, another's after background
  indexing. Without one (an edit not checked yet, a module not indexed
  yet, a poc without `-index`) they come from the scanner's outline
  (built 2026-12-12; `server._inner_symbols`, with `oberon.add_fields`),
  the same list for text that parses; before, there were none. Local
  variables and parameters are left out on purpose.
  The directories' listings are kept (below, completion), and a module
  that is not open is read again only when its file's modification
  time, size or inode changes (built 2026-12-12; `poc.file_stamp`: a
  file changed within the last 2 s has no stamp and is read each time,
  since a write in the same tick would not show in its time);
- completion (built 2026-12-11): after `M.` the names in `M`'s
  interface (`poc -show-module`, cached), else the names in scope by
  the scanner (the enclosing procedures' parameters and declarations,
  the module's, the imports, poc's predeclared names, the keywords),
  never waiting on a check. After `x.` (with selectors: fields, `^`,
  indexes, type guards) the fields and type-bound procedures of `x`'s
  record and its base types, by text (`members.py`): the type of `x`
  from the `WITH` clause around the position that guards it, else from
  its declaration, type names followed through the module and the
  interfaces of those it imports. In the IMPORT list, the modules poc
  would find (libraries' `.owner`s, sources in the module's directory
  and on the import path, `.sym`s on the import path, `SYSTEM`), but
  the module and those it imports. (A call's result has no selectors:
  `F().f` is not Oberon-2, report 8.1, and poc rejects it.) The
  designator may span lines (`r\n  .next.`, `a[i,\n  j].`), but a
  name never joins a `.` at the end of the line above it, a `.` left
  while editing. Only the names with the letters of the part already
  written, in order, in any case, are sent, the list marked incomplete
  when some were left out (built 2026-12-11), so a client's own
  filter, by prefix or by those letters, loses none. A directory's
  listing (for the IMPORT list and the project's modules) is kept
  while its modification time is the same and was not within 2 s of
  the listing (built 2026-12-11);
- signature help (built 2026-12-11): inside a call's arguments, the
  called procedure's heading with the current parameter marked, by
  text: the callee from the scanner's outline, an imported module's
  interface (or its source), a type-bound procedure through
  `members.py` (a `WITH` guard's type used), a variable or field of a
  procedure type, or a predeclared procedure (`INC`, `SYSTEM.MOVE`),
  from a table in `server.py`, one signature for each of its forms.
  The callee may span lines as completion's designator does, but it
  ends on the line of its `(` (a call's result is never called:
  `F()()` is not Oberon-2). The predeclared procedures' headings were
  checked against poc 0.19.0 (2026-12-11), by what its messages say
  each takes and the types its results have: `ASH`, `LONG`, `SHORT`,
  `ORD` (of a set too), `SIZE` (an `INTEGER`), `SYSTEM.GET` and
  `SYSTEM.PUT` were corrected, and a test keeps the table's names the
  predeclared procedures'. Open: their parameter types are said in
  words, and a later poc's changes would not be noticed;
- definition of a name or member that another module declares goes by
  that module's index, made for the request when it is not of the
  module's text (built 2026-12-12, as references do; before, a module
  not indexed was searched by text). By text (`oberon.find_member`)
  still when poc has no `-index`, for a library's interface, and when
  the check fails; that guess now takes a name only where a field's
  name is, at the depth of the record path, so a field named as a
  type used before it, or one of a nested record, is no longer found
  in the wrong place (built 2026-12-12). Open: the guess is still a
  guess;
- the outline (document symbols) is the scanner's, with the ends of
  procedures and records from the index and (built 2026-12-12) each
  record's fields under the type, variable or field declared with it
  (`server._add_fields`: the innermost declaration whose record, as the
  index says where it ends, holds the field), their types by text
  (`oberon.declaration_text`); a read-only export is shown with its
  `-`, not `*`. When there is no index of the text (after an edit,
  until the check; a poc without `-index`) the fields are the
  scanner's (built 2026-12-12; `oberon.add_fields`, the same tree as
  the index's for text that parses; for a record not finished, the
  fields written so far; a record then ends at the `END` the scanner
  finds). Without the index a procedure's range is the scanner's
  (`oberon.outline`), the index's for text that parses; while a body
  is being written (built 2026-12-12) an `END P` ends the open
  procedure P whatever statements are left open in it, a later `END P`
  past an `END` too many ends P there, and a `PROCEDURE` met in a
  body ends the procedures whose body it is in. Before, an `IF` not
  closed yet took P's `END P`, and the procedures after P were left
  out of the outline until the check; on Peaseblossom's 468 modules
  only FORDEF.Mod's outline changed (its names like `FOR$_X` read as
  `FOR` kept its module open: it now ends at `END FORDEF`). Open: a
  text that is ambiguous without the index still gets a guess (two
  `BEGIN`s, a nested procedure's and its holder's, read as the
  nested one's);
- an index is kept only while the text is the one checked; after an
  edit, a request waiting on a check runs the check at once.

The order of the work is now:
1. **The hook and `-index` for names** (`FindQualified`): declarations
   and every use of a declared name. This alone gives exact definition,
   references, highlights and rename within a module.
2. **Fields and type-bound procedures**, from the selector loop (done
   on the branch, 2026-12-11).
3. **Parser recovery** (item 2). Built on the branch 2026-12-11; the
   gate passed, and on the VAX/VMS guest `POC.EXE` is 5 blocks larger
   and no slower. The fuzz test over the conformance suite (81,888
   runs) found two crashes, both in the checker on main too, reached by
   source that parses: Peaseblossom's bugs 48 and 49, fixed on its main
   (087ea064, b0bf21d6) and merged into the branch (5b943b09); the fuzz
   test, rerun then, gave 82,008 runs, none failed.
   What was built, and where it differs from the design, is in
   Peaseblossom's `PLAN.md`, item 25, step 3, on the `pocls` branch. In
   short:
   - `ExpectToken` and `ExpectIdent` keep a token that ends a construct
     or begins a statement; a missing `;` before `BEGIN` is now one
     message, not ten.
   - The statement and declaration loops get sync points; an IF (or
     CASE, WHILE, ...) with no `END` is reported where the block's name
     is read as a statement; text between procedures is skipped.
   - One message per mistake, by a flag in the parser cleared when it
     takes an expected token.
   - Under `-index` only, the check runs after a parse error, silently:
     only the parse errors are reported, and the index is of what
     parsed. The parser gives a name it did not find as `Names.missing`
     ("?"), not NIL, so the checker does not trap; the index leaves it
     out. `tools/parse-fuzz` deletes or inserts a token at every place
     in the sources given and checks that poc never traps.
   - Fixture `parser-recovery`; four fixtures' expected output is now
     fewer messages.
   pocls needs no change for it: it uses an index made with errors as
   any other, and refuses a rename in a module with errors either way.
   Its test of a text that does not parse accepts both pocs.
4. **A module's and a record's `END`** (item 4), for the outline's
   ranges (built on the branch 2026-12-11 as ed049840; the gate passed,
   and on the VAX/VMS guest it is one block larger and no slower:
   Peaseblossom's PLAN item 25). Index format
   1 gains `range` lines, after the procedures': the module's at its
   `MODULE`, and one at each type, variable or field declared with a
   record written there (`RECORD`, `POINTER TO RECORD`, `ARRAY n OF
   RECORD`), to the record's `END`. A record whose `END` a parse error
   left out has none. pocls's outline uses them (`Index.module_end`,
   `Decl.end`, `server._ends`): the module's range ends with the name
   after its `END`, a record type's or variable's with the record's
   `END`; a poc without them leaves the scanner's ranges. Small: part of
   the feature that goes to Peaseblossom's main. With it, **2b, which
   procedure overrides which** (built on the branch 2026-12-11): a
   type-bound procedure's `decl` line ends `overrides target` when it
   overrides one of a base type, `target` as a member's use gives it, or
   `-` for one of an imported record without a path. `NameIndex` finds
   it when it writes the index, as the checker's `CheckOverride` does,
   so the checker is unchanged, and nothing changes on VAX/VMS
   (`NameIndex` is the LLVM driver's). The index is now format 2, so
   that a type-bound procedure without `overrides` means one that
   overrides nothing; pocls reads 1 and 2. pocls renames a type-bound
   procedure with its family (above). A procedure's rename now changes
   the name after its `END` as well (`Index.end_name`, from the `range`
   line), which it had left out; highlights show it, references do not.
   Main gets steps 1 to 4 and 2b together.
5. **Collected diagnostics** (item 1), only if phase C happens. pocls
   reads poc's messages well enough as text.

pocls uses the index when `poc -help` lists `-index`, and otherwise works
as it does now. Before step 1, measure: poc compiling itself, before and
after, with `-index` off, on cymoril and on the VAX/VMS guest. The record
sizes given under item 3 were not measured again; they matter only if a
field is ever added after all.

### What it gives pocls

- exact go to definition, including parameters, record fields,
  type-bound procedures and names through `WITH` guards;
- find references and document highlights within a module, and across
  the open modules and the project's indexed ones;
- renaming (every reference is known);
- hover with the declaration and the type;
- completion after `M.` (from the interface) and of the names in scope
  (built from the interface and the scanner instead, 2026-12-11: above);
- workspace symbols, from the indexes of the project's modules (built
  from the scanner, with fields and inner declarations from the
  indexes, 2026-12-11: above).

### Keeping VAX/VMS as it is

The figures to hold to are those in Peaseblossom's
`doc/developer/performance-comparisons-after.md` (VAX/VMS guest):

| Run                      | CPU    | Virtual pages | Working set |
|--------------------------|--------|---------------|-------------|
| poc compiling itself     | 99.9 s | 29,074        | 24,050      |
| 400-function module      | 16.36 s| 24,051        | 13,618      |
| "hello"                  | 0.21 s | –             | –           |

Measured on the guest on 2026-12-11, main (352161ea) against the
`pocls` branch (5d7cc63a), alternated:

- poc compiling itself: 106.2 s against 105.9 s, the medians of three.
- The 400-function module: 16.12 s against 16.65 s, the last pair. The
  guest was busy during the other runs.
- Virtual peak: 28,492 pages against 28,985 (+493), the same in every
  run. Those pages are not data poc keeps. With `POC_MEMORY_CENSUS`
  set, the branch had about 3 KB less live data at every module, but
  its heap grew one more step during the check. The peak depends on
  when collections happen; the census alone moved it to 28,971 against
  29,009. Details are in Peaseblossom's `PLAN.md`, item 25.

Step 2 (fields and type-bound procedures), measured on the guest on
2026-12-11, main (352161ea) against the branch, alternated A B B A A B,
CPU time:

- poc compiling itself: 126.9, 115.4 and 149.2 s against 128.0, 115.9
  and 138.4 s.
- The 400-function module: 19.2, 17.7 and 24.1 s against 19.8, 18.7
  and 20.6 s. The guest's load moves single runs more than the change
  does.
- Virtual peak: 28,492 pages against 28,685 compiling poc, and for the
  400-function module 20,282 against 24,067, the same in every run.
  With `POC_MEMORY_CENSUS` set, the module's peaks were 20,795 against
  20,801, with the same heap (7,172,568 bytes) and the same live data
  once every module was checked, and at the end the branch had less.
  So again, the peak depends on when collections happen.

- **Nothing new in the VMS image.** The index writer is a separate module
  imported only by the LLVM driver; the VMS driver gets a stub, as
  `src/driver/no-llvm/LLVMBackEnd.Mod` stubs the LLVM back end.
- **No `.sym` changes.** The interface format stays as it is, so nothing
  already compiled has to be rebuilt and the VMS reader is untouched.
- **No new work when the flags are off.** Recording what a name refers
  to is one pointer store, guarded by a flag tested once per designator;
  no lists, no tables.
- **`INTEGER`, never `LONGINT`,** in new code: under `-OC`, `LONGINT`
  multiplication is a call on the VAX.
- **The interfaces cache** that persists across `CheckModule` calls must
  not gain invalidation work on poc's normal path; whatever a
  long-running server needs (phase C) goes behind its own entry point.
- `ReleaseModule` already drops each procedure's body once it is
  generated; the recorded pointers must not keep those bodies alive when
  the flags are off (they are NIL then).
- **Measure** each change with `poc-memory.sh` on cymoril, and on the
  guest with interleaved `vax-stages` and self-compile runs, before and
  after, as for the earlier performance changes.

### Order

1, 2 and 4 are independent and useful to poc's own users; do them first.
Then 3 and 5 together, with pocls reading the index as soon as there is
one (falling back to phase A's guesses for a poc without it, detected
from `poc -version`).

## Phase C: a native server (maybe)

An Oberon-2 program that imports poc's front-end modules and keeps
parsed modules and interfaces in memory, so a check after an edit
re-parses only the edited module.

- **Building it.** poc's front end is not a library, but poc builds
  whole programs from source on the import path, so the server is built
  with `poc -OC -import-path .../Peaseblossom/src/front -o pocls X.Mod`.
  The front end imports only front-end and runtime modules.
- It needs its own `ParseModuleProc` adapter, as `Poc.Mod` has
  (`ParseModuleAdapter`), to load imported modules.
- Library lookup is in `src/driver/Libraries.Mod`, which imports
  `Version` and the generated `BuildInfo` (from `$BUILD/gen`): either
  build in Peaseblossom's build tree, or move what the server needs into
  the front end.
- **Version coupling.** The server must be built from the same poc
  source as the poc that wrote the `.sym` files it reads.
- The front end's global state (the checker's globals, the interfaces
  cache) must be reset between modules, or made per-session.
- JSON and the LSP framing would have to be written in Oberon-2.
- Later, `poc -library` could build the front end as a library that the
  server links.

Phase C is worth it only if phase B's per-edit cost (a poc run per check
plus the index) turns out too slow on real projects; phase A's numbers on
Peaseblossom's own source will say.

**Measured on 2026-12-12** on Peaseblossom's own source (65 modules,
56,000 lines) with the pocls branch's poc; the numbers and how they
were taken are in `docs/performance-results.md`. A check after an edit
costs poc about 0.08 s, well under the 0.3 s pause before it. The
slowest wait is an importer's check after an interface edit (0.8 s),
most of it spent writing the interfaces between. Indexing all 65
modules while idle takes 3.4 to 4.4 s. Phase C is not needed at this
size. On pofltk (436 modules indexed, 65,000 lines of its own; measured
the same day with `tools/measure.py`), opening, edits and requests cost
the same as on Peaseblossom; only indexing grows, to 22 to 25 s while
idle, and pocls's peak memory to 253 MB. Not needed there either.

## Phase D: poclso, pocls in Oberon-2 (maybe)

pocls rewritten in Oberon-2 with poc, doing what it does now (running
poc, reading its messages, interfaces and index) without linking poc's
front end as phase C would. `docs/poclso.md` (2026-12-12) is the
analysis: scope, potential, risks, and the libraries it needs.

- **Size.** About 9,000 to 12,000 lines of Oberon-2 for pocls's 3,800
  of Python, and 2,000 to 3,000 more in libraries.
- **Libraries that exist:** Ropes and RopeTables (text, tables keyed by
  strings), pounix (child processes, waiting on a descriptor,
  directories), pounicode (UTF-16 columns), poc's runtime
  (`StopRequests`, `Tasks`, `Platform`), ArgParser.
- **Libraries to write:** a JSON library with accessors that keep the
  handlers readable (the largest piece), paths, SHA-256, `file://` URIs.
- **Additions to pounix:** a child's working directory and time limit,
  both pipes read together, `stat` with nanoseconds, size and inode,
  `rmdir`, a signal to a bare pid, a `PATH` search, `getcwd`.
- **Gains:** no Python needed, less memory, reading the editor while
  poc runs (through `Tasks`), and the JSON, LSP and scanner layers that
  phase C would need. Checks would not be faster: their time is poc's.
- **Risks:** two servers to keep in step while pocls still changes; no
  exceptions, so a trap ends the server; fixed-length strings in the
  runtime; a chain of five libraries to install.
- **If taken:** only as a replacement for pocls, once its features
  settle; the libraries first; `tests/test_server.py`, run unchanged
  against poclso, as the specification.

Not started; no decision to start it yet.

## Open questions

- Should the project's indexes be kept on disk, so that a pocls started
  again need not check a big project's modules again? Now they are made
  while idle (since 2026-12-11) or when first needed, and kept while
  pocls runs. On Peaseblossom's source, indexing every module again
  after a restart took 3.4 s while idle (`docs/performance-results.md`),
  and on pofltk's 436 modules 25 s: still while idle, but a references
  or workspace-symbol request in that time waits for the modules it
  needs. Not yet.
- Should the index (phase B) replace `-show-module` for hover, or keep
  both?
- Which editors matter beyond Emacs (eglot)? Emacs has no Oberon-2 mode
  in its distribution; one may be needed too.
