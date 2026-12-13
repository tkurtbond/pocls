# The plan for pocls

pocls is to be a language server for Oberon-2 that gets everything it
knows about a program from poc, the Peaseblossom compiler, so that the
editor and the compiler never disagree. It is built in stages; each
is useful on its own, and the later ones are taken only if the earlier
ones leave something worth having.

- **D1.** A server that runs poc as a program and reads what it prints.
  Nothing in poc changes. (Done: this directory.)
- **D2.** Small changes to poc's front end, and a `-index` mode, so
  that poc can say what each name refers to; the server from D1
  reads the index. (Done; released in poc 0.20.0.)
- **D3.** Possibly: a server written in Oberon-2 that links poc's front
  end and keeps it in memory.
- **D4.** Possibly: poclso, D1's server rewritten in Oberon-2, still
  running poc through its command line (`docs/poclso.md`).

## Conventions for this plan

The plan is in three sections, numbered as Ropes's `PLAN.md` is:

- **Development**: the stages that build pocls, numbered D1, D2, D3, ...
- **Enhancements**: new functionality for the server as it is, numbered
  E1, E2, E3, ...
- **Bug Fixes**: defects found in pocls, numbered B1, B2, B3, ...

How the numbering works:

- An ID is never reused or renumbered, even after its work is done or
  dropped, so commit messages and notes can cite it.
- A phase is written as the effort's ID plus the phase number:
  Phase D2.3 is phase 3 of D2. An enhancement or a bug fix big enough
  to need phases uses the same scheme: Phase E4.1, Phase B3.1.
- An item within a phase adds a letter: D2.6a.
- Heading levels are fixed:

  | Level   | Holds                                                              |
  |---------|--------------------------------------------------------------------|
  | `##`    | the sections: Conventions, Development, Enhancements, Bug Fixes    |
  | `###`   | one effort: `Development D1: ...`, `Enhancement E1: ...`, `Bug B1: ...` |
  | `####`  | a phase, `Phase D2.3: ...`, or another part of an effort           |
  | `#####` | an item within a phase: `D2.6a. ...`                               |

Before 2026-12-12 the stages were phases A, B, C and D, and commit
messages up to then cite them so: phase A is D1, phase B is D2 (its
steps 1 to 5 are Phases D2.1 to D2.5, its step 2b is D2.2b), phase C is
D3 and phase D is D4. The items of phase A's "still to do" list are now
enhancements and bug fixes, and the list of pocls's uses of the index is
Phase D2.6.

## Development

### Development D1: the wrapper (was phase A)

Python 3, standard library only; LSP on standard input and output.

#### Phase D1.1: the first server

##### D1.1a. Diagnostics from `poc -check`

The editor's text is written to a scratch directory under its own file
name and checked there, and poc's file names are mapped back. Columns
are converted from poc's 1-based bytes to the encoding the client asked
for (utf-8 when offered, else utf-16). A message's range runs to the end
of the word it points at (`M.x` as a whole). Notes become related
information.

##### D1.1b. Interfaces of imported modules

`-check` reads `.sym` files and never compiles imported source, so pocls
writes them: for each module imported, it finds the source (open in the
editor first, then the importing module's directory, then the import
path), does the same for that module's imports, and runs
`-emit-interface` into a cache of its own that is first on the import
path. A module is redone only when its text, or an interface it imports,
has changed; on errors the last good interface stays and the module is
not tried again until something changes. Errors found in an imported
module are shown in that module's file. Modules with no source (the
runtime's, libraries') are left to poc's library path.

##### D1.1c. Rechecks

After an edit, once typing pauses (300 ms), every open module is checked
again, the edited one first, since a change to one module can break
those that import it.

##### D1.1d. Hover

From `poc -show-module` for `M.x` and module names; from the scanner for
the module's own names.

##### D1.1e. Definition

From the scanner: module names, `M.x` (top-level declarations of M's
source), and the module's own names, nearest scope first. For a module
with no source (from a library), a read-only `M.Def` holding `poc
-show-module`'s text, written under the cache directory and never
checked.

##### D1.1f. Outline

From the scanner.

##### D1.1g. Configuration

`.pocls.json`, `initializationOptions`, and `pocls` settings: poc's
path, the import path, extra arguments (the size model in particular),
`-strict` for the modules being edited, the pause, the cache directory.

#### D1 Tried on Peaseblossom's source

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
- Found and fixed: B1, the cache forgotten at the first
  `didChangeConfiguration`.

#### D1 Tried in an interactive Emacs

With a real Oberon-2 mode (MELPA's oberon.el, through
oberon-mode-tweaks' `oberon-pocls.el`). In daily use it found two bugs:
B5 (one Emacs ran four pocls for one project) and B6 (definition and
hover on the module's name in `IMPORT a := M`). Both fixed.

#### D1 What it cannot do well

What D1 cannot do well, because poc does not say it:

- what a name refers to (definition is a guess by text; references,
  renaming and completion are not possible);
- the type of an expression, for hover;
- where a procedure, record or statement ends, and which names are in
  scope at a position;
- more than the first parse error: one missing `;` gives many messages,
  and a parse error stops the semantic check of the whole module.

### Development D2: changes to poc (was phase B)

These go into Peaseblossom under its own rules (its `AGENTS.md`: checked
on atla, cymoril, artos and alerik before each commit, and measured on
the VAX/VMS guest). The rule for every one of them: **with the new flags
off, poc must compile as fast and in as little memory as it does now, on
every host and on VAX/VMS.**

#### D2 What is needed

The needs, numbered 1 to 5 here; the phases below build them.

1. **Collected diagnostics.** `Diagnostics.Error` writes straight to
   `Err`. Keep that as the default, and add a mode that also records
   each message (severity, file, line, column, text) so that
   `-dump-index` can include them, and so a later server (D3) can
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

#### D2 Design, from reading poc (Peaseblossom 04cad9b8, 2026-12-11)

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
  more. (Phase D2.3 changes that.)
- **No collected diagnostics:** `Diagnostics.Error` writes to `Err` and
  counts.

A change to the earlier sketch (need 3): **a field in the tree cannot hold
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

#### D2 The index as built

The index as built (Phases D2.1 and D2.2, on Peaseblossom's `pocls` branch,
not yet merged; Peaseblossom's `reference-guide.md`, section 8, "The name
index", is the full description). It goes to standard output in place
of "semantic OK"; messages stay on standard error. `@L:C` is a
declaration in this module, by its position:
```
poc-index 2                              (1 before D2.2b)
decl L C kind name mark scope [module]   (kind: const type var param proc module;
                                          mark: * - .; scope: @L:C or -)
decl L C field name mark scope record   (record: its path, T, P.base, T.f,
decl L C method name mark - record        A.element; - if it has none)
     [overrides @L:C | M.record.name | -] (D2.2b: the one it overrides)
use L C text @L:C                        (text as written: x or M.x)
use L C text M.x                         (M the imported module's own name)
use L C name M.record.name               (a field or type-bound procedure of
                                          a record M declares)
range L C endL endC                      (the procedure, record or module
                                          at L C: D2.4)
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
  and 0.07 s with `-index` (9309 lines of index, D2.2). Checked over
  all of poc's source: every entry's name is where the contract says, and
  every `@L:C` is a declaration of that name (100714 entries).

Merged into Peaseblossom's main on 2026-12-11 (37902763), Phases D2.1 to D2.4
and D2.2b. Each phase passed the host gate on atla, cymoril, artos and
alerik, and was measured on the VAX/VMS guest ("D2 Keeping VAX/VMS
as it is", and Peaseblossom's PLAN item 25): no slower, and the higher
peaks are when the heap grows, not what poc keeps. 2b is not in the VMS
image.

Open:
- a Peaseblossom release with `-index`, so that an installed poc has
  it; until then pocls uses it only with a poc built from main, and
  works without it as before.

#### Phase D2.1: the hook and `-index` for names

Done. Through `FindQualified`: declarations and every use of a declared
name. This alone gives exact definition, references, highlights and
rename within a module.

#### Phase D2.2: fields and type-bound procedures

Done. From the selector loop (on the branch, 2026-12-11).

##### D2.2b. Which procedure overrides which

Built on the branch 2026-12-11, with D2.4: a type-bound procedure's
`decl` line ends `overrides target` when it overrides one of a base
type, `target` as a member's use gives it, or `-` for one of an imported
record without a path. `NameIndex` finds it when it writes the index, as
the checker's `CheckOverride` does, so the checker is unchanged, and
nothing changes on VAX/VMS (`NameIndex` is the LLVM driver's). The index
is now format 2, so that a type-bound procedure without `overrides`
means one that overrides nothing; pocls reads 1 and 2. pocls renames a
type-bound procedure with its family (D2.6c). A procedure's rename now
changes the name after its `END` as well (`Index.end_name`, from the
`range` line), which it had left out; highlights show it, references do
not.

#### Phase D2.3: parser recovery

Done; need 2. Built on the branch 2026-12-11; the gate passed, and on
the VAX/VMS guest `POC.EXE` is 5 blocks larger and no slower. The fuzz
test over the conformance suite (81,888 runs) found two crashes, both in
the checker on main too, reached by source that parses: Peaseblossom's
bugs 48 and 49, fixed on its main (087ea064, b0bf21d6) and merged into
the branch (5b943b09); the fuzz test, rerun then, gave 82,008 runs, none
failed. What was built, and where it differs from the design, is in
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

#### Phase D2.4: a module's and a record's `END`

Done; need 4, for the outline's ranges (built on the branch 2026-12-11
as ed049840; the gate passed, and on the VAX/VMS guest it is one block
larger and no slower: Peaseblossom's PLAN item 25). Index format 1 gains
`range` lines, after the procedures': the module's at its `MODULE`, and
one at each type, variable or field declared with a record written there
(`RECORD`, `POINTER TO RECORD`, `ARRAY n OF RECORD`), to the record's
`END`. A record whose `END` a parse error left out has none. pocls's
outline uses them (`Index.module_end`, `Decl.end`, `server._ends`): the
module's range ends with the name after its `END`, a record type's or
variable's with the record's `END`; a poc without them leaves the
scanner's ranges. Small: part of the feature that goes to Peaseblossom's
main.

Main gets D2.1 to D2.4 and D2.2b together.

#### Phase D2.5: collected diagnostics

Open; need 1, only if D3 happens. pocls reads poc's messages well enough
as text.

#### Phase D2.6: pocls's use of the index

pocls reads the index (`pocls/index.py`) when `poc -help` lists
`-index`, and keeps D1's guesses otherwise: exact definition and
hover, references, document highlights, and rename within a module. A
member of a record with a path is named across modules as ("ext", M,
"record.name"). References to what a module declares at its top level,
its records' members included, reach every module of the project that
imports it, directly or through others (`Project.users_of`); a module
that is not open is checked for its index when first needed
(`Project.index_for`). Hover describes a parameter, a field or a local
name from its declaration's text; the outline's procedures end where the
index says.

What is built, and what is open, in each use:

##### D2.6a. References across the project, and indexing while idle

References across the project (built 2026-12-11) no longer wait for each
module that is not open to be checked the first time: while idle, pocls
lists the project's modules (`Project.sources`) whose index is not of
their text and checks them one at a time (`Server.warm_step`, between
messages), after the settings are read and each time a module is opened
or closed; the setting `indexInBackground` (default true) turns it off.
A request that comes during a run waits for that one run. A source
changed on disk by something other than the editor (built 2026-12-11) is
indexed again while idle, and the open modules are checked again: pocls
registers for `workspace/didChangeWatchedFiles` when the client can
register it (eglot can), the workspace's sources, and with relative
patterns the import path's directories outside it
(`server.file_watchers`), registered again when the import path changes.
Open: with a client that cannot, such a change is seen only at the next
open or close, or when a request needs it; the indexes are not kept on
disk, so a pocls started again checks the project again (below, "Open
questions").

##### D2.6b. Hover from a declaration's text

Hover describes a declaration from its text (`oberon.declaration_text`,
a guess by the scanner from where the index puts the name); a record
that a type, variable or field declares is shown as written, from its
`RECORD` to the `END` the index gives (built 2026-12-12;
`oberon.with_record`, dedented, cut after 40 lines). A name another
module with a source declares is described from that source by its
index, made for the request if need be, as definition does (built
2026-12-12; `server._external_hover`): a field of an imported record had
no hover before. A library module's names are still described from its
interface (`poc -show-module`). Open: the rest is still a guess, e.g. a
constant's expression runs to the scanner's idea of the statement's end.

##### D2.6c. Rename within a module

Rename is refused for an exported name, an import, and a parameter of a
forward-declared procedure (the forward declaration's parameters are not
in the index); an exported name is renamed across the project instead
(D2.6d). A type-bound procedure is renamed with those it overrides and
those that override it (`Index.override_family`), from a format 2 index
only, and refused when one of them is exported or overrides one an
import declares.

##### D2.6d. Rename across the project

Rename across the project (built 2026-12-11, as the user asked: an
action of its own, presented differently from ordinary rename, which
stays within one module and refuses an exported name, its message naming
the other action): the command `pocls.renameAcrossProject`
(`workspace/executeCommand`; README). The family of a type-bound
procedure reaches across modules by the importing modules' `overrides
M.record.name` (`Server._family_across`); the places are found as
references are (`Project.users_of`, `Project.index_for`). A preview
answers what would change; the edit goes by `workspace/applyEdit`,
annotated `needsConfirmation`. In Emacs, `oberon-pocls.el`'s
`oberon-pocls-rename-across-project` (`C-c C-r`) lists the modules and
the places in each, asks, then has pocls apply it with eglot's own
confirmation off. The modules that can name the target are checked while
idle beforehand (D2.6a), or, those not reached yet, when it is asked
for. A module whose text has neither the target's name nor, for a
member, the new name (an identifier token, by the scanner) is passed
over before its index is needed (built 2026-12-11): it can neither name
the target nor declare a member that clashes, so its errors no longer
stop the rename; before, any module with errors that imported the
declaring module did. Open: one with errors that has either name still
stops it; a new name is checked against the declaring modules' text, the
members their records' base types have (D2.6e), the members declared by
the modules that name the target, and (built 2026-12-11) the members of
an extension of the record in a module that does not name the target
(`Server._extending`, by `members.Resolver.base_names`: the names a
record's base types go by, through aliases, read by text); before, a
field there was a duplicate poc reported and a type-bound procedure
there with the same signature came to override the target silently.

##### D2.6e. Renaming a field or a type-bound procedure

Renaming a field or a type-bound procedure (built 2026-12-11) checks the
new name against the members of its record's base types, an imported
one's from its interface (`members.py`), so that a base this module
never names is seen too (`Server._base_with`); before, a type-bound
procedure could come to override one silently, and a field was a
duplicate poc reported. A base's member that its module does not export
is not seen, as poc does not see it.

##### D2.6f. Workspace symbols

Workspace symbols (built 2026-12-11): the project's modules' top-level
declarations, by the scanner's outline (kept per module while its text
is the same), never by poc, so a query does not wait and a module that
does not parse has them. Fields (also of records in VAR and in local
types) and the constants, types and procedures declared in procedures,
each under what contains it (`Inner.Outer.L`), come from the module's
index when there is one of its current text (built 2026-12-11; with a
poc that has `-index`): an open module's after its check, another's
after background indexing. Without one (an edit not checked yet, a
module not indexed yet, a poc without `-index`) they come from the
scanner's outline (built 2026-12-12; `server._inner_symbols`, with
`oberon.add_fields`), the same list for text that parses; before, there
were none. Local variables and parameters are left out on purpose. The
directories' listings are kept (D2.6g), and a module that is not open is
read again only when its file's modification time, size or inode changes
(built 2026-12-12; `poc.file_stamp`: a file changed within the last 2 s
has no stamp and is read each time, since a write in the same tick would
not show in its time).

##### D2.6g. Completion

Completion (built 2026-12-11): after `M.` the names in `M`'s interface
(`poc -show-module`, cached), else the names in scope by the scanner
(the enclosing procedures' parameters and declarations, the module's,
the imports, poc's predeclared names, the keywords), never waiting on a
check. After `x.` (with selectors: fields, `^`, indexes, type guards)
the fields and type-bound procedures of `x`'s record and its base types,
by text (`members.py`): the type of `x` from the `WITH` clause around
the position that guards it, else from its declaration, type names
followed through the module and the interfaces of those it imports. In
the IMPORT list, the modules poc would find (libraries' `.owner`s,
sources in the module's directory and on the import path, `.sym`s on the
import path, `SYSTEM`), but the module and those it imports. (A call's
result has no selectors: `F().f` is not Oberon-2, report 8.1, and poc
rejects it.) The designator may span lines (`r\n  .next.`, `a[i,\n
j].`), but a name never joins a `.` at the end of the line above it, a
`.` left while editing. Only the names with the letters of the part
already written, in order, in any case, are sent, the list marked
incomplete when some were left out (built 2026-12-11), so a client's own
filter, by prefix or by those letters, loses none. A directory's listing
(for the IMPORT list and the project's modules) is kept while its
modification time is the same and was not within 2 s of the listing
(built 2026-12-11).

##### D2.6h. Signature help

Signature help (built 2026-12-11): inside a call's arguments, the called
procedure's heading with the current parameter marked, by text: the
callee from the scanner's outline, an imported module's interface (or
its source), a type-bound procedure through `members.py` (a `WITH`
guard's type used), a variable or field of a procedure type, or a
predeclared procedure (`INC`, `SYSTEM.MOVE`), from a table in
`server.py`, one signature for each of its forms. The callee may span
lines as completion's designator does, but it ends on the line of its
`(` (a call's result is never called: `F()()` is not Oberon-2). The
predeclared procedures' headings were checked against poc 0.19.0
(2026-12-11), by what its messages say each takes and the types its
results have: `ASH`, `LONG`, `SHORT`, `ORD` (of a set too), `SIZE` (an
`INTEGER`), `SYSTEM.GET` and `SYSTEM.PUT` were corrected, and a test
keeps the table's names the predeclared procedures'. Open: their
parameter types are said in words, and a later poc's changes would not
be noticed.

##### D2.6i. Definition of what another module declares

Definition of a name or member that another module declares goes by that
module's index, made for the request when it is not of the module's text
(built 2026-12-12, as references do; before, a module not indexed was
searched by text). By text (`oberon.find_member`) still when poc has no
`-index`, for a library's interface, and when the check fails; that
guess now takes a name only where a field's name is, at the depth of the
record path, so a field named as a type used before it, or one of a
nested record, is no longer found in the wrong place (built 2026-12-12).
Open: the guess is still a guess.

##### D2.6j. The outline

The outline (document symbols) is the scanner's, with the ends of
procedures and records from the index and (built 2026-12-12) each
record's fields under the type, variable or field declared with it
(`server._add_fields`: the innermost declaration whose record, as the
index says where it ends, holds the field), their types by text
(`oberon.declaration_text`); a read-only export is shown with its `-`,
not `*`. When there is no index of the text (after an edit, until the
check; a poc without `-index`) the fields are the scanner's (built
2026-12-12; `oberon.add_fields`, the same tree as the index's for text
that parses; for a record not finished, the fields written so far; a
record then ends at the `END` the scanner finds). Without the index a
procedure's range is the scanner's (`oberon.outline`), the index's for
text that parses; while a body is being written (built 2026-12-12) an
`END P` ends the open procedure P whatever statements are left open in
it, a later `END P` past an `END` too many ends P there, and a
`PROCEDURE` met in a body ends the procedures whose body it is in.
Before, an `IF` not closed yet took P's `END P`, and the procedures
after P were left out of the outline until the check; on Peaseblossom's
468 modules only FORDEF.Mod's outline changed (its names like `FOR$_X`
read as `FOR` kept its module open: it now ends at `END FORDEF`). Open:
a text that is ambiguous without the index still gets a guess (two
`BEGIN`s, a nested procedure's and its holder's, read as the nested
one's).

##### D2.6k. An index only of the text checked

An index is kept only while the text is the one checked; after an edit,
a request waiting on a check runs the check at once.

#### D2 What it gives pocls

- exact go to definition, including parameters, record fields,
  type-bound procedures and names through `WITH` guards;
- find references and document highlights within a module, and across
  the open modules and the project's indexed ones;
- renaming (every reference is known);
- hover with the declaration and the type;
- completion after `M.` (from the interface) and of the names in scope
  (built from the interface and the scanner instead, 2026-12-11: D2.6g);
- workspace symbols, from the indexes of the project's modules (built
  from the scanner, with fields and inner declarations from the
  indexes, 2026-12-11: D2.6f).

#### D2 Keeping VAX/VMS as it is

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

Phase D2.2 (fields and type-bound procedures), measured on the guest on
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
  long-running server needs (D3) goes behind its own entry point.
- `ReleaseModule` already drops each procedure's body once it is
  generated; the recorded pointers must not keep those bodies alive when
  the flags are off (they are NIL then).
- **Measure** each change with `poc-memory.sh` on cymoril, and on the
  guest with interleaved `vax-stages` and self-compile runs, before and
  after, as for the earlier performance changes.

#### D2 Order, as first planned

Needs 1, 2 and 4 are independent and useful to poc's own users; do them first.
Then needs 3 and 5 together, with pocls reading the index as soon as there is
one (falling back to D1's guesses for a poc without it, detected
from `poc -version`).

pocls uses the index when `poc -help` lists `-index`, and otherwise works
as it does now. Before D2.1, measure: poc compiling itself, before and
after, with `-index` off, on cymoril and on the VAX/VMS guest. The record
sizes given under need 3 were not measured again; they matter only if a
field is ever added after all.

### Development D3: a native server (maybe; was phase C)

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

D3 is worth it only if D2's per-edit cost (a poc run per check
plus the index) turns out too slow on real projects; D1's numbers on
Peaseblossom's own source will say.

**Measured on 2026-12-12** on Peaseblossom's own source (65 modules,
56,000 lines) with the pocls branch's poc; the numbers and how they
were taken are in `docs/performance-results.md`. A check after an edit
costs poc about 0.08 s, well under the 0.3 s pause before it. The
slowest wait is an importer's check after an interface edit (0.8 s),
most of it spent writing the interfaces between. Indexing all 65
modules while idle takes 3.4 to 4.4 s. D3 is not needed at this
size. On pofltk (436 modules indexed, 65,000 lines of its own; measured
the same day with `tools/measure.py`), opening, edits and requests cost
the same as on Peaseblossom; only indexing grows, to 22 to 25 s while
idle, and pocls's peak memory to 253 MB. Not needed there either.

### Development D4: poclso, pocls in Oberon-2 (maybe; was phase D)

pocls rewritten in Oberon-2 with poc, doing what it does now (running
poc, reading its messages, interfaces and index) without linking poc's
front end as D3 would. `docs/poclso.md` (2026-12-12) is the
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
  D3 would need. Checks would not be faster: their time is poc's.
- **Risks:** two servers to keep in step while pocls still changes; no
  exceptions, so a trap ends the server; fixed-length strings in the
  runtime; a chain of five libraries to install.
- **If taken:** only as a replacement for pocls, once its features
  settle; the libraries first; `tests/test_server.py`, run against
  poclso through `POCLS_TEST_SERVER`, as the specification, with the
  log lines and cache layout it reads (D4.1).

Not started; no decision to start it yet. The plan below (2026-12-12)
turns the analysis into phases: decisions to make first (D4.0),
preparation in pocls's tests and tools (D4.1), the pounix additions and
poJson (D4.2, D4.3), then poclso itself (D4.4 to D4.9). Phases D4.1 to
D4.3 are useful whether or not poclso is ever built.

- Each phase from D4.4 on ends with named `test_server.py` tests
  passing under `POCLS_TEST_SERVER`, and the transcript diff (D4.1e)
  for those tests explained or empty.
- Work done in another repository (pounix, the new JSON library) is
  recorded in that repository's own plan, under its own numbering (for
  pounix, Phase 12 onward). The item here names the work.
- poclso's modules are named with the prefix `Pls` (D4.0g).

#### D4 What was checked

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

#### Phase D4.0: the decision to start, and the choices it needs

Done (2026-12-12): every choice below is decided. Each item gives a recommendation. Record the decision here, with
its date, before Phase D4.4 starts. Phases D4.1 to D4.3 need not wait.

##### D4.0a. When to start

Decided (2026-12-12): start now. pocls has not settled as recommended
below, so poclso follows pocls's later changes through the port
tracking (D4.1d), and E4 and E5 are left for poclso to follow.

The recommendation was: start Phase D4.4 only once pocls's behaviour has
settled. That means:

- `PLAN.md`'s open questions are decided: indexes on disk, and
  `-show-module` versus the index for hover.
- No new LSP method or setting has been added to pocls for two weeks.
- The open enhancements that change what the client sees (E4, E5) are
  either done or explicitly left for poclso.

##### D4.0b. Where poclso lives

Decided (2026-12-12): in `poclso/` in this repository, as recommended.

Recommendation: in this repository, in a directory `poclso/`
beside the Python package `pocls/`. This keeps the test suite, both
servers, `PLAN.md` and the port tracking (D4.1d) in one place. A
change to pocls and the same change to poclso can then be one commit.
The alternative is a repository of its own, as the other `po*` programs
have.

##### D4.0c. Size model

Recommendation: `-OC` only, because pounix is `-OC` only. Ropes,
RopeTables, ArgParser and pounicode are already installed under `-OC`.

##### D4.0d. Which libraries are separate, and which are poclso's modules

Decided, as recommended, by doing it: the pounix additions (D4.2) and
poJson (D4.3) were made so. Recommendation: keep the chain of installed libraries short.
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

##### D4.0e. The cache: shared with pocls or not

Decided (2026-12-12): the same as pocls's, as recommended.

Recommendation: **the same layout and formats as pocls.** That
means `<cacheDir>/<key>/sym/`, `modules.json` version 1,
`scratch-PID`, and keys and content stamps from SHA-256 as pocls makes
them. Then `test_server.py`'s cache checks hold, and a pocls and a
poclso on one project can share the cache (E2 already merges
`modules.json` from two servers). The cost: SHA-256 must be written
(D4.4e), and `modules.json` must be read and written exactly as pocls
does. Test this by running pocls and then poclso on one cache (D4.8c).

##### D4.0f. Which poc versions

Recommendation: as pocls does. Build with 0.20.0 or later. Run any poc
from 0.19.0 on, without the name index when `poc -help` lists no
`-index`. `test_server.py` already covers both through
`POCLS_TEST_POC`.

##### D4.0g. Names

The module prefix is decided (2026-12-12): `Pls`, for "pocls" (`PlsRpc`,
`PlsScanner`). No other Oberon project uses it, and it is easier than
`Pl` to tell from the runtime's `Platform`, which poclso imports.

The JSON library is poJson (`tkurtbond/poJson`, 2026-12-12).

#### Phase D4.1: make the test suite the specification

Done (2026-12-12; D4.1d with D4.4). Small changes to pocls's tests and tools, made before any
Oberon. They also make pocls's own behaviour easier to see.

##### D4.1a. `POCLS_TEST_SERVER`

Done (2026-12-12). `test_server.py` starts the server named by
`POCLS_TEST_SERVER` (a command, split with `shlex`), else `python3
bin/pocls`. It does this at both places it starts one. Beside
`POCLS_TEST_POC`. `make check-server SERVER=...` runs only
`test_server` with it.

##### D4.1b. The tests that import pocls

Done (2026-12-12). `Headings`, `Watchers` and `InnerDeclarations` test
Python functions. They are moved to a test file of their own
(`test_internals.py`), so `test_server.py` tests only what a server says
and writes; it still imports `pocls.rpc.Connection`, the test's own side
of the framing. Their cases are ported in D4.6 (`Headings`), D4.7
(`InnerDeclarations`) and D4.8 (`Watchers`; its outside-directory case
could also become an end-to-end test).

##### D4.1c. Write down what the tests read besides LSP

Done (2026-12-12). `AGENTS.md` has a section "What the tests read
besides LSP". It lists how the tests start a server (`--log`, the
initialization options and settings they give), the log lines they
parse, with their exact form (`HH:MM:SS checked PATH in N.NN s
(interfaces: ...)`, `unchanged`, `indexing`, `indexed`), and the cache
layout (`KEY/sym/M.sym`, `KEY/scratch-PID`, the `.Def` files), and
what the tests don't read but servers sharing the cache must agree on
(`KEY`, `modules.json`). A change to any of them is then a change to
the specification, for both servers.

##### D4.1d. Port tracking

Done (2026-12-12), with D4.4. Each poclso module begins with a comment naming the pocls file
and the commit it was ported from (`(* Ported from pocls/oberon.py at
5f95606. *)`). A script, `tools/port-status`, prints
`git log --oneline <commit>..HEAD -- <file>` for each module, so what
is still to port is never guessed. This is the main defence against
"two servers to keep in step". It prints "up to date" for a file with
nothing since its commit, and takes module files as arguments (all of
`poclso/src` without).

##### D4.1e. Transcripts

Done (2026-12-12). `tools/transcript.py` runs a scripted session
against a server (`--server CMD`, as D4.1a) and writes every message
both ways as normalized JSON lines: keys sorted, the server's request
ids renumbered, the root and cache written as `$ROOT` and `$CACHE`,
the cache's hashed names and the process id replaced. The log lines of
D4.1c are written too, without their times. The session is on
`test_server.py`'s modules, or on modules of a project given (e.g.
Peaseblossom's source, with `--every N` to ask at every Nth name only):
for each, open, outline, then at each name hover, definition,
references, highlights and prepareRename, signature help after each
`name(`, completion after each `name.`, one rename, a break and a mend
of the last `END`, close, workspace symbols. Background indexing is
off, and each notification waits for its check's log line and is
followed by a request in the same group, so a transcript doesn't depend
on how fast the server is: runs of pocls, one after another and four at
once, gave the same bytes. Diffing pocls's and poclso's transcripts
shows differences the tests don't assert. The analysis expects these:
order, number formatting, `split` rules, `normpath`.

##### D4.1f. `measure.py` for any server

Done (2026-12-12). `tools/measure.py` takes the server command
(`--server CMD`, started as `CMD --log FILE`, as D4.1a does), and
reports the server process's peak memory (VmHWM; it already did for
pocls), not its poc runs'. On Peaseblossom (`src/front/Parser.Mod`,
`src/front/Lexer.Mod`, a cold cache) pocls's peak was 193 MB, the same
started through `--server bin/pocls`. pocls and poclso are to be
measured on the same projects (Peaseblossom, pofltk) in
`docs/performance-results.md` once poclso indexes while idle and
answers references (D4.7), which the script waits for (D4.8b).

#### Phase D4.2: pounix additions

Done (2026-12-12) in `~/Repos/Oberon/pounix` under its `AGENTS.md`, as
its Phases 12 (`UnixFiles`) and 13 (`UnixProcesses`): `make test` and
`make valgrind` on Linux, `gmake test` on FreeBSD, NetBSD and OpenBSD,
amd64 and i386. `UnixErrors` gained `ERANGE` and `ENOTEMPTY`. Each item
is useful without poclso. In order of need:

##### D4.2a. `UnixFiles.Status` and `LinkStatus`

Done (2026-12-12), as an `Info` record that also has `device`;
`LinkStatus` gives the kind `link`. `stat` and `lstat`: kind, size,
inode, mode, and mtime in nanoseconds (seconds and nanoseconds as two
`LONGINT`s, so it means the same on every system). pocls's file stamp is
`(st_mtime_ns, st_size, st_ino)`.

##### D4.2b. `UnixFiles.RemoveDirectory` and `MakeDirectory`

Done (2026-12-12). A directory not empty is `ENOTEMPTY`, or `EEXIST`
where POSIX allows it. `rmdir` and `mkdir` with an `Error`. The
recursive remove (`rmtree`, never following a link) and `mkdir -p` are
loops in poclso over these, `NextName`, `Remove` and `LinkStatus`.

##### D4.2c. `UnixFiles.CurrentDirectory`

Done (2026-12-12). `getcwd` into the caller's array, failing with
`ERANGE` rather than cutting the path short. `Platform.CWD` holds 256
characters.

##### D4.2d. `UnixFiles.Executable`

Done (2026-12-12); FALSE for a directory too, as `shutil.which` has it.
`access(path, X_OK)`, for the `PATH` search (`shutil.which`) that finds
poc and stamps it.

##### D4.2e. `UnixProcesses.SetDirectory`

Done (2026-12-12), `""` for the caller's directory; a failure reads
"start PROGRAM in DIR: ...". The child's working directory, set in the C
start routine between `fork` and `exec`. A `chdir` failure is reported
through the same pipe as an `exec` failure is now.

##### D4.2f. `UnixProcesses.Poll` and a `Wait` with a time limit

Done (2026-12-12): `Poll`; the time limit is poclso's, as below.
`Poll(p, VAR done, VAR err)` uses `waitpid(WNOHANG)`. This answers
pounix's open question about a `Wait` that doesn't block. poclso builds
a time limit from it: read the pipes until they close or the time runs
out, then `Signal(p, kill)`, then `Wait`.

##### D4.2g. `UnixFiles.WaitAny`

Done (2026-12-12): `WaitAny(fds, n, ms, VAR ready, VAR count, VAR err)`,
up to `MaxWait` (64) descriptors, `ms` -1 for no limit, a negative
descriptor passed over. `poll` over a list of descriptors with a time
limit, giving which are ready. Reading poc's standard output and
standard error together needs either this or two `Tasks` tasks. This is
the simpler of the two for the single loop of D4.4. D4.9 can move to
tasks later.

##### D4.2h. `UnixProcesses.Alive(pid)`

Done (2026-12-12); a pid of 0 or less halts. `kill(pid, 0)` on a bare
pid. True on success or `EPERM`, false on `ESRCH`. Used to tell whether
the server that left a `scratch-PID` is still running.

#### Phase D4.3: poJson

Done, as poJson's Development D1 (`~/Repos/Oberon/poJson`, its
`PLAN.md`): one module, `Json`, about 1,100 lines, with 640 of tests, built under `-O2`
and `-OC`. A new library in its own repository, with its own `PLAN.md`
(numbered D/E/B), `AGENTS.md` and test suite. The design is
`docs/poclso.md`'s "JSON" section, in brief:

##### D4.3a. Values and the writer

Done (poJson D1.1). The writer writes what Python's `json.dumps(v,
ensure_ascii=False, separators=(",", ":"))` does, but a non-finite
real as `null`. `Value` with `Null`, `Bool`, `Number` (an integer kept as
`HUGEINT` when the text was an integer, else `LONGREAL`), `String` (a
rope, so `\u0000` is kept), `Array` (a growing vector) and `Object`
(keys in insertion order; a small list, since LSP objects are small,
with a RopeTables index past some size). The writer is compact, writes
UTF-8 as it is, and keeps keys in insertion order. It reuses
`PdJson`'s string escaping and shortest-digits reals. It writes to a
Ropes builder, so a reply is one rope.

##### D4.3b. The parser

Done (poJson D1.2). Bytes 80X and above are not checked for valid
UTF-8 (poJson E1, open). Recursive descent after AWFY's `Json.Mod`, over a rope or a byte
buffer. Strict RFC 8259. `\uXXXX` with surrogate pairs is decoded to
UTF-8 through pounicode's `Utf8`, and a lone surrogate is an error.
Nesting is limited (say 512), so a hostile message can't exhaust the
stack. Errors come back as a value with an offset and a message, never
as a trap. Duplicate keys are allowed, and the last one wins.

##### D4.3c. Accessors

Done (poJson D1.3), as `Int32Field`, `Int64Field`, `RealField` and
the rest, each with an `...Or` form. After polibfyaml's `Fyaml`: `StringField`/`StringFieldOr`,
`IntField`/`IntFieldOr`, `BoolField`, `ObjectField`, `ArrayField`, each
with `VAR` result and `VAR err` and a `BOOLEAN` result. `ByPath` takes
a JSON Pointer (RFC 6901). A default stands in for a missing key or
`null`, never for a value of the wrong type. An error names the pointer
of the value concerned. **No accessor halts on data.** Iteration
follows `Fyaml`: `Items(it)`, `Pairs(it)`, `it.Next(...)` over a
caller's record, with a `done` flag. Integer names give the width
(`Int32Field`, `Int64Field`) rather than the model's `INTEGER`, so
the library can be built under `-O2` for podoc as well.

##### D4.3d. Builders

Done (poJson D1.4), but the builders do not return the object: poc
0.20.0 parses no call after a call, so nothing could chain them, and
they are proper procedures (`reply.PutInt("id", 1)`). `NewObject`, `NewArray`, `Put`, `PutStr`, `PutInt`, `PutBool`,
`PutNull`, `Append`, returning the object so calls chain where Oberon
allows it.

##### D4.3e. Tests

Done (poJson D1.5): a 1 MB `didChange` parses in 2 ms, 4 MB in 8 ms;
valgrind finds nothing; libfyaml reads every y_ case alike but the two
with duplicate keys, which it rejects. JSONTestSuite's `y_` cases must parse, its `n_` cases must fail
without a trap, and its `i_` cases are recorded either way. Every
writer case is read back. polibfyaml serves as a second parser to check
against. The tests run under valgrind (no leaks, no invalid reads), as
pounix's do. A timing test parses a 1 MB `didChange` (full sync sends
the whole text on each edit). It must take a few milliseconds and stay
linear in the size.

#### Phase D4.4: a skeleton that gives diagnostics

Done (2026-12-12; D4.4h 2026-12-13). About 2,600 lines of server and 600
of tests (the estimate was 1,500). The goal is the smallest server the
editor can use. Every module is ported from pocls at fdb3ce5
(`tools/port-status`, D4.1d). Besides `Scratch` and the diagnostics part
of `test_everything` (which then stops at hover, D4.6), it passes
`test_only_what_changed`, `test_strict`, `test_many_opens` and
`test_no_watched_files`: `make check` runs these, `make check-all` all
of `test_server.py`. Where it differs from pocls for now:

- Interfaces are written bottom up with `-emit-interface` already, as
  diagnostics in a module that imports another need them, but without
  what D4.5 adds: library ownership, the poc stamp and `modules.json`.
  So each start writes the interfaces again, and a library module's
  source is treated as the project's. (D4.5 has added them since.)
- No name index (`-index`), so nothing is indexed while idle.
- Only `positionEncoding` and `textDocumentSync` are advertised;
  `documentSymbol` (not advertised) is answered with null until D4.6.

##### D4.4a. Build and layout

Done (2026-12-12). `poclso/` with its `GNUmakefile` built with `-OC`: `make`,
`make check` (its Oberon unit tests, then `test_server.py` with
`POCLS_TEST_SERVER`), and `make install`, which installs `poclso` in
`$(PREFIX)/bin`. Builds go in `build/`, never `/tmp`. The unit tests
are `test/*Test.Mod` (Sha256Test, PositionsTest, ScannerTest,
ParseOutputTest, on a small `Check` module) and
`test/sha256-compare.py`; `make check` then runs `SERVER_TESTS`, the
`test_server.py` tests the phases done should pass, to which each phase
adds its own, and `make check-all` runs them all.

##### D4.4b. `PlsRpc` (`rpc.py`)

Done (2026-12-12). Read headers to the blank line, then exactly `Content-Length`
bytes, from descriptor 0, with `UnixFiles.WaitReadable` for the time
limit. A malformed header is logged and skipped, not trapped. The
header and body are written to descriptor 1 in one write where
possible.

##### D4.4c. `PlsServer`: the loop, dispatch and settings (`server.py`, part)

Done (2026-12-12). Also `PlsLog` and `Poclso`, the program; the loop
waits in slices of 200 ms so that a stop request is seen. pocls has no
-32602 (bad params end in -32603 from the exception): poclso's says
what is missing, not a JSON Pointer. A RopeTables table from method name to handler. Unknown methods
get -32601, a request before `initialize` gets -32002, and bad params
get -32602 with the JSON Pointer of the bad value. `initialize`
(capabilities as pocls gives them, position encoding as agreed),
`initialized`, `shutdown`, `exit` and the settings from
`initializationOptions` and `didChangeConfiguration`. The log, in
pocls's format (D4.1c). `--stdio`, `--log FILE` and `--version`
through ArgParser.

##### D4.4d. `PlsPaths`, `PlsUris`, `PlsPositions`

Done (2026-12-12), and `PlsFiles` for what poc.py does with files. Paths over ropes (join, dirname, basename, splitext, normpath as
Python's `os.path` does, abspath, expanduser), with tests taken from
Python's behaviour. `file://` URIs both ways, with percent coding
(after `GeminiUrls`). Positions: utf-8 columns pass through, utf-16
columns are counted with `Utf8`, and an invalid byte counts as one
unit both ways. `test_positions.py`'s cases are ported first, as the
analysis advises.

##### D4.4e. `PlsSha256`

Done (2026-12-12). FIPS 180-4, tested with its vectors and against `hashlib` on
random inputs. Hex output as pocls's keys use it.

##### D4.4f. `PlsRun`

Done (2026-12-12). Runs poc with arguments as a list, a working directory, both
pipes read through `WaitAny` into ropes, and the time limit from
settings. It says whether the run ended, timed out or could not start.
"poc not found" is reported as pocls reports it.

##### D4.4g. Diagnostics for the open module

Done (2026-12-12; SIGHUP, D4.4h, 2026-12-13). `PlsPoc` holds `parse_output`
(`test/ParseOutputTest.Mod`) and the part of `Project` that checks; the
scanner's header and word at a position (`PlsScanner`, part of D4.6a,
with `test/ScannerTest.Mod`) were needed already, for the imports and
for where a misplaced message goes. `didOpen`/`didChange`/`didClose`/`didSave`, the pause before a
check, and `poc -check` on the scratch copy. `parse_output`
(`test_poc_output.py` ported) and `publishDiagnostics`. The scratch
directory is made at start, removed on `exit`, SIGTERM and SIGHUP
(through `StopRequests` and, for SIGHUP, `PlsStop`, noticed in the
loop), and a stale one is
removed at start through `Alive`.

Done when the `Scratch` test and the diagnostics part of
`test_everything` pass. From here on, poclso can be tried in Emacs.

##### D4.4h. SIGHUP

Done (2026-12-13). pocls removes its scratch directory on SIGHUP too;
poclso did on SIGTERM and SIGINT only, because `StopRequests`
(Peaseblossom's run-time library) catches only those two, so a hang-up
killed poclso and left the directory for the next server to remove.
poclso now has a handler of its own: `PlsStop`, whose part in C,
`PlsStop.c`, catches SIGHUP as `StopRequests.c` catches the other two
(once, `SA_RESETHAND`; system calls restarted) and only sets a flag.
`PlsStop.Requested` is TRUE after any of the three, and the server and
`PlsRun` ask it where they asked `StopRequests.Latest`. A SIGHUP
ignored when poclso starts (`nohup`) stays ignored, which pocls's
`signal.signal` does not do. Neither pounix nor Peaseblossom changed:
a module's part in C is how poc calls C (users' guide, section 9).
`Scratch.test_killed_and_stale` sends SIGHUP as well as SIGTERM.

#### Phase D4.5: the interface cache (`poc.py`'s `Project`)

Done (2026-12-12), but for the tests in D4.5a. About 600 lines, in
`PlsPoc` and `PlsFiles` (the estimate was 1,500, since D4.4 had already
ported the bottom-up writing). Added: the poc stamp (`Which`,
`Realpath`), library ownership (`LibraryDirs`, `LibraryOf`, and
`IsLibrarySource` and `SourceOf` for definition in D4.6), `modules.json`
read, merged and written as pocls does, file stamps (`GetStamp`), the
kept listings (`ListKept`) and `importable` (`GetImportable`, for
completion in D4.6d). `make check` now runs `test_restart` too. A copy
of `test_library_module` without its definition block passes.

`modules.json` is written byte for byte as Python's `json.dump` writes
it, `ensure_ascii` and all: a path that is not UTF-8 gets one `\udcXX`
for each byte that is not, as Python's surrogateescape gives it. A
throwaway test (not kept) ran pocls then poclso, and poclso then pocls,
on one cache. Its paths were non-ASCII, not UTF-8, and had `"`, `\` and
control characters, and the cache held entries another server wrote.
Each server read the other's file and wrote no interface, and the
merged file was the same as Python's. This is part of D4.8c. poJson
refuses a lone surrogate, so before parsing poclso turns each lone
`\udc80` to `\udcff` back into its byte. Any other lone surrogate still
makes the file unreadable, but none comes from a path.

Not ported yet, with the phase that needs it: `has_index` (D4.7).
(Clearing the `show_module` cache when an interface is written came
with D4.6c.)

Planned as:

About 1,500 lines. Interfaces are written bottom up with
`-emit-interface`. Also: file stamps (D4.2a), the poc stamp, library
ownership (`-print-library-path`, `poc -version`'s triple and model,
`<Module>.owner`; B7, B8), the dependency keys of E1, `modules.json`
of E2 (D4.0e), `-strict` on `-check` alone, and `importable`/`locate`.
Tests: `test_project`, `test_only_what_changed`, `test_restart`,
`test_library_module`, `test_library_interface`,
`test_stray_interface`, `test_hover_tries_again`, `test_strict` and
`test_many_opens`. The last guards against B2's quadratic time, which a
port can bring back unnoticed.

##### D4.5a. The interface cache's tests that need later phases

Done (2026-12-12) but for `test_project`, which waits for references
(D4.7). `test_library_interface`, `test_stray_interface`,
`test_hover_tries_again` and the whole of `test_library_module` pass
with D4.6 and are in `SERVER_TESTS`.

Was: `test_project`, `test_library_interface`, `test_stray_interface`
and `test_hover_tries_again` ask for hover, definition or references,
and so does the middle block of `test_library_module` (definition goes
to a library module's source only when it is the library's, through
`SourceOf`). Add each to `SERVER_TESTS` once D4.6 or D4.7 answers what
it asks.

#### Phase D4.6: the scanner and what it serves

Done (2026-12-12), but for the two tests that need poc's name index
(D4.7a). About 4,800 lines: `PlsScanner` 1,740, `PlsMembers` 410, 380
more in `PlsPoc` (`ShowModule` and its cache, `InterfaceFile`,
`SummarizeInterface`, `DeclarationPosition`), 920 more in `PlsServer`
(hover, definition, documentSymbol, completion, signatureHelp and the
predeclared headings), and 1,060 of tests (`OutlineTest`, `NoTrapTest`,
`MembersTest`, `InterfaceTest` and `interface-compare.py`, which runs
`InterfaceTest` on poc -show-module's text of 14 library modules and
compares its output with `poc.py`'s). `make check` runs them all, and
11 more of `test_server.py`'s tests. Was planned as:

##### D4.6a. `PlsScanner` (`oberon.py`)

Done. Port `test_oberon.py` to an Oberon test module first, then the
scanner: header, outline, word at a position, completion context. Each
hand-written scan keeps the Python pattern it replaces in a comment.
The scanner works on the document's rope through iterators, not by
copying it to an array.

##### D4.6b. The scanner never traps

Done. A test feeds the scanner every prefix of every module in
Peaseblossom's `src`, and that text with each line in turn deleted. It
asks for the header, the outline and the word at a sample of positions.
No input may trap. pocls's rule that "it must never fail on half-typed
text" is a crash in Oberon, so it needs a test of its own here.

##### D4.6c. Hover, definition, outline, signature help

Done. `-show-module` and its cache, `summarize_interface` (E3), the
predeclared headings (port `Headings` from D4.1b), and the `M.Def`
files (read-only, `ChangeMode`). Tests: `test_hover_record`,
`test_outline_fields`, `test_signature_help`,
`test_signature_help_predeclared`, `test_across_lines`.
`test_hover_record` asks for hover by the index, as its docstring says,
and so waits for D4.7a; the others pass.

##### D4.6d. Completion and `PlsMembers` (`members.py`)

Done. Fields and type-bound procedures after `x.`, imports, filtering.
`test_members.py` is ported (`MembersTest`). Tests: `test_completion`,
`test_completion_import`, `test_completion_filtered`, `test_members`.
`test_members` waits for D4.7a: its definition of `t.a` needs the index
(pocls without one gives null too), and it asks for documentHighlight
and rename.

#### Phase D4.7: the name index and what it serves

Done (2026-12-12). About 3,300 lines: `PlsIndex` 690 (and
`IndexTest` 530), `PlsSymbols` 220 (`InnerDeclarations`, the outline's
fields and ends by the index; `SymbolsTest`), 190 more in `PlsPoc` (the
index of each module, kept and forgotten as pocls keeps it), 1,400 more
in `PlsServer`. Every test listed passes and is in `SERVER_TESTS`, and
the whole of `test_server.py` passes against poclso with poc 0.20.0
(33 tests, one skipped: `test_no_background_index`, for a poc without
`-index`) and with 0.19.0, built from its tag (12 skipped, those that
need the index). The plan was:

About 1,500 lines. `PlsIndex` (`index.py`) reads `poc -check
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

##### D4.7a. The tests D4.5 and D4.6 leave for the index

Done (2026-12-12): the three pass and are in `SERVER_TESTS`; hover and
definition go through the index first, then the scanner, as pocls's do.
It was: Add each to `SERVER_TESTS` once it passes: `test_project` asks for
references; `test_hover_record` for hover by the index; `test_members`
for definition of a field by the index (`t.a`), documentHighlight and
rename. The parts of hover and definition that go through the index
(`_entry`, `_project_index` and what uses them) are ported with them;
until then poclso answers by the scanner alone, as pocls does with poc
0.19.0.

#### Phase D4.8: parity, and the switch

Open: D4.8e and D4.8g, which are the user's. The rest is done.

##### D4.8a. The whole suite, everywhere

Done. All of `test_server.py` passes under `POCLS_TEST_SERVER`, with
poc 0.20.0 and with 0.19.0. On Linux it already does at D4.7
(`test_everything` and `test_killed_and_stale` too). That holds on
Linux and on the three BSDs pounix supports, and on konrad, where the
user also runs pocls.

On 2026-12-13, with poc 0.20.0, each host gave 33 tests, OK (1 skipped):
Linux (here and konrad), FreeBSD, NetBSD and OpenBSD (alerik, artos,
jherek, yishana, cymoril). 0.19.0 was run on Linux only.
`SERVER_TESTS` is now all of them, so poclso's `make check` runs
the whole suite.

##### D4.8b. Transcripts and measurements

Done. The transcript diff (D4.1e) on Peaseblossom's source is empty or
each difference is explained. `measure.py` (D4.1f) on Peaseblossom and
pofltk goes in `docs/performance-results.md`. Expect check times equal
to pocls's, since the time is poc's, and memory well below pocls's 253
MB on pofltk.

On 2026-12-13 these were the results.

- **Transcripts.** They were taken of all 37 of Peaseblossom's `src`
  modules, asking at every 200th name: 89,107 lines. They differ only
  in `serverInfo.name`. An earlier run asking at every 10th name
  matched for its first 38,600 lines, then was stopped.
- **Measurements.** They are in `docs/performance-results.md`.
  - Checks take the same time.
  - Peak memory is 190 MB on pofltk against pocls's 253, and 111 MB
    on Peaseblossom against 193.
- **What measuring found.**
  - References took 0.33 s on pofltk, against pocls's 0.11 s. Now
    `PlsPoc.UsersOf` keeps each module's key for the call, and
    `OnReferences` splits each file into lines once.
  - poclso's peak was 333 MB. It shares the texts of tokens and index
    names that are the same, and keeps each kept token array at its
    exact size. A `Token` is 40 bytes, not 64.
- **Still slower** than pocls: indexing, references on Peaseblossom,
  and the first workspace-symbol request. They are E8.
- **poclso's log.** It logs its heap as it exits (`heap N MB, live M
  MB, K collections`), which pocls does not. The tests and transcripts
  don't read the line.

##### D4.8c. A cache shared with pocls

Done. pocls, then poclso, then pocls again on one project and one
cache. No interface is rewritten that need not be (if D4.0e chose a
shared cache). D4.5 has checked this for `modules.json` with a test
that was not kept. What is left is to check it on a real project
(Peaseblossom's source) once poclso has the name index.

The check ran on 2026-12-13 on Peaseblossom's Parser.Mod and Lexer.Mod:
`measure.py` with pocls, then poclso, then pocls, on one cache.
- Each server after the first opened with `(interfaces: none)`.
- The only `.sym` files rewritten between runs were the seven that the
  script's edit to Lexer's interface makes poc write again.
- `modules.json` came through unchanged.

##### D4.8d. A long run

Done. A soak test: `measure.py` drives 10,000 edits and checks on
pofltk and watches memory. The collector over hours and ropes edited
thousands of times are what the analysis says poclso stresses that
podoc and polout don't.

`measure.py --soak 10000 --debounce 20` ran on 2026-12-13, with the
results in `docs/performance-results.md`.
- poclso's memory grew in the first 1,000 edits, to 228 MB, and then
  stayed flat: 230 MB after 10,000. pocls stayed flat at 273 MB.
- At exit poclso's heap was 232 MB, with 103 MB live, after 1,576
  collections.
- No trap, and no error in the log.

##### D4.8e. Daily use

Open. Two weeks of poclso as the user's server in Emacs on Peaseblossom
and pofltk. Each oddity gets a B item.

##### D4.8f. The editor restarts a dead server

Done (2026-12-13). A trap ends poclso (no hook exists to recover). `oberon-pocls.el`
restarts the server when it exits without `shutdown` and lets the user
choose pocls or poclso. Recorded in oberon-mode-tweaks's `HANDOFF.md`.
Change `oberon-pocls.el` there, then copy it to emacs-config.

##### D4.8g. The switch

Open. When D4.8a to D4.8e are done, the user decides: poclso becomes
the server, and pocls is frozen as the reference, tagged, and kept for
the tests' transcripts. Or poclso is dropped. Keeping both developed is
not an option (`docs/poclso.md`, Risks). Install and packaging (E7)
then follow the chosen server.

#### Phase D4.9: answering while poc runs

Done (2026-12-13). Planned for after the switch (D4.8g), and moved
ahead of it at the user's asking. While poc runs (a check, an index
while idle or for a request, an interface written, `-show-module`),
poclso answers the requests that need no poc, and the rest wait for the
run to end, as before. E6's cancelling of a check made useless is kept
as it was. This is the gain pocls can't offer without threads.

##### D4.9.1. Tasks, or the watch E6 already keeps

Done: not `Tasks`. The plan was to read the editor in one `Tasks` task
and run poc in another. But a request may be answered early only if it
runs no poc and changes nothing a running check depends on. That holds
whichever way the waiting is written. E6 already wakes the server
whenever the editor writes while poc runs (`PlsRun.watch`, `Cancel`). So
D4.9 answers from there: `PlsServer.Probe`, the project's cancel now
for every run of poc, polls the input, answers what it can
(`AnswerEarly`), then asks E6's question. A run other than a check's
asks it too, but is not stopped (`PlsRun.stoppable`). Tasks would have
added a stack for each task and rewritten `PlsRun`'s waiting for no more
than this.

##### D4.9.2. Which requests are answered

Done. Only `documentSymbol`, `hover`, `definition` and `completion`
are answered, and only from the head of the queue: a request behind an
edit, or behind one that must wait, waits too, so no answer is given
for text other than the editor's. A request is handled with the
project read-only (`PlsPoc.Project.readOnly`). Anything that would run
poc or change the cache sets `wanted` instead and fails. That covers a
check (`Check`, `IndexFor`), `-show-module`, `-emit-interface` and the
library-source comparison. So does a document whose index is being
made, or waits for its check (`DocIndex`, `ProjectIndex`). Its answer
is then dropped, and the request waits at the head of the queue to be
handled after the run.

##### D4.9.3. Tests, docs, a soak

Done. `test_answer_while_checking` (`test_server.py`) checks this with
a poc wrapper whose `-check` sleeps 10 s, as `test_cancel`'s does.
Hover by Main's index and Main's outline are answered at once. Hover on
`L.P`, which needs Lib's index, comes after Lib's check. It fails
without D4.9 and is skipped for pocls (AGENTS.md). The transcripts of
pocls and poclso differ only in `serverInfo.name`. A soak of 200 edits
on pofltk holds at 155 MB resident, as after E10 (heap 157 MB, live
73 MB at exit). Indexing pofltk while idle takes as long as before:
17.7 and 19.5 s, against 20.8 and 22.6 s for the build before, run
alternately on a loaded host.

##### Where PlsServer departs from server.py

Each place is marked "D4.9, not in pocls" in its comments:

- `PlsServer`: `Probe` (in place of E6's `Useless`), `Answerable`,
  `AnswerEarly`, `early` and `deferred`; `Dispatch` sends nothing for a
  request deferred; `DocIndex` and `ProjectIndex` defer instead of
  checking; the project's `cancel` is set once, when it is made, not
  around each check.
- `PlsPoc`: `Project.readOnly` and `wanted`, and their tests in `Run`,
  `Check`, `IndexFor`, `ShowModule` and `IsLibrarySource`; `Run`
  passes the watch to every run of poc.
- `PlsRun`: `stoppable`.

#### D4 Rules for the port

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

#### D4 Size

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

## Enhancements

### Enhancement E1: Check again only what could change

Done. After an edit, run poc again only on the open modules whose check
could come out differently. `Project.check` keeps, for each open module,
a key made of its text, `-strict`, and the name, path and hash of every
interface poc reads for it (the cache's, a library's, or a `.sym` on the
search path), directly or not. When the key is the one poc was last run
with, the check is "unchanged" (the log says so) and its diagnostics
stand. `didOpen` forgets the key, so reopening a file shows its messages
again. So an edit inside a procedure body checks the edited module only;
an edit to what it exports checks its importers too.
`test_only_what_changed`. That made poc's part small, and showed the
Python's: every module the check visits was scanned whole, three times,
to read its header. `oberon.header` scans only as far as the header
goes. On Peaseblossom (`-OC`, Lexer, Parser and Poc open), an edit to a
procedure body in Lexer took 0.88 s to check all three; now 0.15 s,
Lexer checked and the other two unchanged.

### Enhancement E2: The cache's keys on disk

Done. Keep the cache's keys on disk, so a restarted server does not
rewrite every interface. `modules.json`, beside the `sym` directory,
holds for each module whose interface was written without errors the key
it was written from and the hash of the `.sym` it wrote; it is ignored
when poc's binary (its path, size and time) is not the one that wrote
it. A module whose `.sym` no longer has that hash (replaced by another
pocls using the same cache, or written from another source of the
module) is written again, which also fixes that case within one server.
Modules with errors are not kept, so a restarted server shows their
messages again. Two servers share the file by reading it again and
merging before each write. On Peaseblossom's front end (`-OC`, stage 1's
import path), the first check of Parser.Mod after a restart went from
1.4 s (24 interfaces) to 0.3 s (none). `test_restart`. A library rebuilt
since is noticed too: its interfaces are part of the key (B8).

### Enhancement E3: A module's hover summed up

Done. Hover on a module name showed the whole interface (Lexer's is 80
lines, SyntaxTree's 116). An interface longer than 24 lines is now
summed up (`poc.summarize_interface`): MODULE and IMPORT as they are,
each CONST, TYPE and VAR section as one line of its first 8 names and
how many there are, and the headings of the first 20 procedures. Lexer
is 9 lines, SyntaxTree 5; hover on `M.x` still gives x's whole
declaration.

### Enhancement E4: Workspace folders beyond the first

Done. Workspace folders beyond the first; a project with several import
path roots. Every workspace folder (`workspaceFolders` at `initialize`,
the root's included) is now a root of the import path, after the
setting's `importPath`, so a module in one folder imports one in
another, and the folders' modules are the project's for references,
rename and workspace symbols. The first folder stays the root: the
cache's key, `.pocls.json`, and relative paths. The server says it
takes `workspace/didChangeWorkspaceFolders` (capability
`workspace.workspaceFolders`) and follows it: the folders change the
settings, so the open modules are checked again and the file watchers
registered again (a folder is watched by the workspace's own pattern,
not a relative one); when the root is removed the next folder is the
root, under another key. One project for all the folders, not one each:
Oberon's modules share one name space, and poc one import path. In
poclso too. `test_workspace_folders`, `test_file_watchers`.

### Enhancement E5: Library projects

Done. Library projects: modules compiled with `-library` and found
through the library path rather than as source. When the library is
installed, poc takes its modules from the library, never from their
sources (B8), so in the library's own checkout an edit to one module
did not reach the modules importing it: they read the installed
interface (found in the Ropes checkout with Ropes installed in
`~/.local/lib/poc`; its `.pocls.json` worked round it by hand with
`-clear-library-path` and poc's runtime sources on the import path).
Now:
- a library on the library path (a `<L>.library` file in one of the
  library directories) is the workspace's own when every module it
  lists (`module M KEY` lines) has a source in the workspace: the root,
  the workspace folders, and the directories of the import path within
  them. A library of which the workspace has only some modules, and
  sources on the import path outside it (B8's case, ArgParser's
  directory), are not;
- poc is then given `-clear-library-path` and the whole library path
  again (`-clear-library-path` also forgets `POC_LIBRARY_PATH` and
  poc's own), each directory that has one of those libraries replaced
  by a copy made of symbolic links, under the scratch directory,
  without `L.library`, `M.owner` and `M.sym` of their modules. The other
  libraries in the same directory (ArgParser beside Ropes in
  `~/.local/lib/poc`) stay. poclso makes the links with one `ln -s` a
  directory, UnixFiles having no symlink;
- so the modules are no library's to pocls either: their interfaces
  are written from source, and definition goes to their sources;
- the server logs `libraries from source: L, M` after the settings; the
  settings now hold the workspace (root and folders), so a change of
  folders works it out again. A source added to the workspace later is
  noticed at the next change of settings or folders, not before.
In poclso too. `test_library_project`; `test_library_module` now puts
its other `Greet.Mod` on the import path, outside the workspace, as in
B8's case (in the root, it is now the library's checkout). The
transcripts of pocls and poclso on a copy of Ropes's modules (without
its `.pocls.json`) differ only in the server's name.

### Enhancement E6: Cancel a check a newer edit has made useless

Done (2026-12-13). A check that a newer edit has made useless is
stopped, and the new text is checked instead. Before, the loop finished
the check first, which was mostly harmless, as poc runs are short, but
a slow check (a large module, a slow machine) held up every edit
behind it.

- **What is stopped.** Only the final `poc -check` run, while it
  runs, and the check before each interface it would write. An
  `-emit-interface` run is never killed, so no `.sym` is left half
  written.
- **How it is noticed.** While `-check` runs, the server waits on poc's
  pipes and on the client's input together. When the client has
  written, its messages are read, without being handled, into a queue
  (`rpc.Connection.poll`, `PlsRpc.Poll`), which the main loop reads
  first.
- **What makes a check useless** (`Server._makes_useless`,
  `PlsServer.MakesUseless`): `didOpen`, `didChange` or `didClose` of
  the module checked, or of a module whose interface it reads
  (`Project.imported_sources`); `didChangeWatchedFiles` for one of
  them; `didChangeConfiguration`, `didChangeWorkspaceFolders`,
  `shutdown` and `exit`.
- **After.** The log says `cancelled PATH after N.NN s`. The module
  and the checks still waiting are put back, and handled after the
  queued messages, which schedule them again.

Checks while indexing in the background are not stopped: each is one
module and a step between messages. poclso does the same, with
`PlsRun`'s `watch` and `Cancel`. `test_cancel` runs a poc wrapper whose
`-check` sleeps 10 s. It edits the module being checked, and then a
module it imports, and expects the new diagnostics well within that
time.

### Enhancement E7: Packaging alongside poc's

Open. Packaging alongside poc's (Fedora, the BSDs).

### Enhancement E8: poclso's indexing and requests as fast as pocls's

Done (2026-12-13; `docs/performance-results.md`, "poclso as fast as
pocls"). Found in D4.8b, where poclso was slower than pocls at these:
- indexing while idle: 21.6 s against 17.3 s for pofltk's 436
  modules;
- references on Peaseblossom: 0.08 s against 0.03 s;
- the first workspace-symbol request: 0.7 s against 0.6 s.

A profile (gdb stack samples and `perf`) found other costs than the
ones guessed here. These changes fixed them:
- `PlsRun.Run` slept 5 ms before reaping each poc. Its pause now starts
  at 0.1 ms.
- `PlsPoc.TextOf` read each file again every time it was asked for.
  It now keeps the text by the file's stamp.
- `PlsSha256` hashed a character at a time. It now hashes 4 KB at a
  time. `PlsFiles.Hash` keeps each file's hash by stamp, and the hash
  state after each module's text is kept.
- `Locate` and workspace symbols each lost a smaller cost.

Now, on pofltk, indexing takes 17.8 s against pocls's 18.1 s,
references 0.04 s against 0.11 s, and workspace symbols 0.49 s against
0.56 s. On Peaseblossom, references take 0.02 s against 0.03 s.
Peaseblossom's first workspace-symbol request (0.48 s against 0.39 s)
and one check of Fl.Mod (0.43 s against 0.37 s) are still slower, by
about one garbage collection; E9.

### Enhancement E9: poclso allocating less

Done (2026-12-13; `docs/performance-results.md`, "poclso allocating
less"). Found in D4.8b and E8. Most of poclso's own time while indexing
went to allocation: the runtime's free-list search, splitting and
sweeping, and the collections that allocation starts. A collection in a
request made two steps slower than pocls's (E8): Peaseblossom's first
workspace-symbol request and a check of Fl.Mod. A profile found what
allocated most, and these changes reduced it:
- The scanner interns the texts of a module's tokens while it indexes
  it, so a name seen before makes no new rope. `Tokenize` fills an
  array it keeps and copies only the tokens it found. Workspace
  symbols use the tokens the module's index already has.
- A check finds each imported module's source once a walk, not once
  for each module that imports it. The places found are kept until a
  document is opened or closed, the settings change, or a directory
  searched changes. A module's header is kept while its text is the
  same.
- `PlsIndex.Parse` reads poc's index from its characters and makes a
  rope only for a new name. `PocToColumn` returns the column at once
  when the line is ASCII before it.
- `PlsRun` reads poc's output into buffers it keeps and makes one rope
  of each, not one piece for each read.

poclso's own CPU time while indexing pofltk fell from 3.3 s to
1.8–2.0 s (pocls: 3.8 s), and its collections from 52 to 20. Peaseblossom's
first workspace-symbol request takes 0.05 s (pocls: 0.40 s), and the
check of Fl.Mod is as fast as pocls's. Peak memory on pofltk fell from
183–188 MB to 145–149 MB. Keeping workspace symbols as records, and
making their JSON only when sent, was tried and dropped (E10).

### Enhancement E10: Workspace symbols kept as records and written as sent

Done (2026-12-13; `docs/performance-results.md`, "poclso's workspace
symbols written as sent"). Found in E9. poclso kept each module's
workspace symbols as JSON objects, about 1.3 KB each, 17 MB of pofltk's
live memory. Kept as records instead (name, kind, container, range:
about 60 bytes), with the JSON made again for each request, the heap
grew by the reply's objects. On pofltk the peak was then 175 MB instead
of 147 MB, and a second request took 0.09 s instead of 0.05 s.

Now a request returns one value, `WsReply`, that writes the matching
records straight into the reply. That value is a `Json.Writer`, added
to poJson for this (poJson E2), so poclso needs that poJson. On pofltk
the first request for every symbol takes 0.06–0.07 s (0.14–0.15 s after
E9; pocls: 0.57 s). The heap at exit is 144–148 MB (199–217 MB), and a
200-edit soak holds at 155 MB resident (212 MB).

## Bug Fixes

### Bug B1: The cache forgotten at the first `didChangeConfiguration`

Fixed. Found trying D1 on Peaseblossom's source: eglot sends
`didChangeConfiguration` straight after initialize, which made pocls
forget its cache and write every interface twice; settings that have not
changed are now ignored.

### Bug B2: Opening many files at once took quadratic time

Fixed. Opening many files at once took time quadratic in their number.
`didOpen` queued every open document for a check at once, and `run`
checked them all before reading the next message, so opening n files in
a row checked 1 + 2 + ... + n of them; `didClose` rechecked every open
document too. Found on 2026-12-10, testing pofltk's `.pocls.json` with a
driver that opened its 412 `.Mod` files at once: after 30 minutes pocls
had read only the 198th `didOpen`. An editor opening a few files
wouldn't notice; restoring a session with many buffers (Emacs' desktop)
would. Fixed:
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

### Bug B3: A module's hover stuck at `MODULE Modules`

Fixed. Found on konrad: a module hover gave only `MODULE Modules`, and
kept giving it. `show_module` remembered a failed `-show-module` for the
server's life, and a remembered answer outlived an interface rewritten
by another pocls sharing the cache. A failure is no longer kept, and an
answer is kept under the hash of the `.sym` poc reads.
`test_hover_tries_again`.

### Bug B4: Eglot's echo area showed only a hover's first line

Fixed. After B3, on konrad the hover still showed only `MODULE Lexer;`:
Emacs 30's eglot gives eldoc a hover's text up to its first newline for
the echo area (`eglot-hover-eldoc-function`, `:echo`), whatever the
eldoc settings; `C-h .` shows the rest. So a module hover's first line
now ends with what the module exports (`poc.count_interface`): `MODULE
Lexer;  (* 67 constants, 4 types, 4 procedures *)`. Any hover of more
than one line needs a first line that makes sense alone.

### Bug B5: One Emacs ran four pocls for one project

Fixed. One Emacs ran four pocls for one project: oberon-mode never runs
`after-change-major-mode-hook`, so eglot did not join a newly opened
file to the project's server, and `eglot-ensure` started another. Fixed
in `oberon-pocls.el` (see its HANDOFF.md).

### Bug B6: Definition and hover on `M` in `IMPORT a := M` found nothing

Fixed. Definition and hover on the module's name in `IMPORT a := M`
found nothing (only the alias `a` was looked up). Fixed;
`test_everything`.

### Bug B7: `_sym_of` looked where poc does not

Fixed. `_sym_of` looked for a `.sym` in the importing module's directory
too, which neither `-check` nor `-show-module` reads, since both run in
a scratch directory with only the cache and the import path given. So a
check key or a hover's cached answer could depend on a file poc never
reads, and miss a change to the one it does. It now looks where poc
looks: the cache, then the import path. `test_stray_interface`.

### Bug B8: A library's module written from its source too

Fixed. Take a module that a library on the library path has from that
library, as poc does (its users' guide: "A module a library on the path
has is always taken from it, never compiled"). pocls wrote an interface
for any module whose source it found, even one poc takes from a library:
in ova_cg_po (2026-12-10), with ArgParser's directory on the import
path, checking `ArgParser.Mod` found the voc-only `Err.Mod` beside it
while the project's modules found the runtime's `Err`, so pocls wrote
`Err`'s interface from both into the one cache. Now:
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

### Bug B9: An interface left in the cache after its source has gone

Fixed. A module's interface stayed in the cache's `sym` directory, first
on poc's import path, after its source was deleted or its folder left
the workspace (E4), so a module importing it was still checked against
the old interface instead of being told "unknown imported module".
Found in E4's test.

Now, when a module imported is not a library's and its source is not
found, pocls (`_drop_stale`) and poclso (`DropStale`) remove its
`.sym` from the cache if `modules.json`, or what the server itself
wrote, records it as written from a source (one named `M.Mod` or
`M.mod`, with the same hash) and no such source can still be reached:
none is open, or a file in the root, the directory of an open module,
or a directory of the import path (the workspace folders, since E4).
The record is then dropped from `modules.json`. An interface with no
record, or with another hash, is kept, as `test_stray_interface` and
`test_hover_tries_again` require: another server sharing the cache, or
a user, may have put it there. If another server sharing the cache
still reaches the source, it writes the interface again at its next
check, since the hash it recorded no longer matches. Tested by
`test_deleted_source` and `test_workspace_folders`.

## Open questions

- Should the project's indexes be kept on disk, so that a pocls started
  again need not check a big project's modules again? Now they are made
  while idle (since 2026-12-11) or when first needed, and kept while
  pocls runs. On Peaseblossom's source, indexing every module again
  after a restart took 3.4 s while idle (`docs/performance-results.md`),
  and on pofltk's 436 modules 25 s: still while idle, but a references
  or workspace-symbol request in that time waits for the modules it
  needs. Not yet.
- Should the index (D2) replace `-show-module` for hover, or keep
  both?
- Which editors matter beyond Emacs (eglot)? Emacs has no Oberon-2 mode
  in its distribution; one may be needed too.
