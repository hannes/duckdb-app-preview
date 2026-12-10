# Architecture of the UI mode

DuckDB.app has two kinds of window: the terminal (the bundled command line client on a
pseudo-terminal; `docs/DEVELOPING.md`) and a native window with
a sidebar, a SQL editor and a result grid that runs DuckDB inside the app's process. This file
describes the second kind: its modules and the contracts between them. `docs/DEVELOPING.md` is the
description of the app as a whole, of how it is built and how it is released.

Everything is AppKit (SwiftUI only for leaf panels), built with the Command Line Tools, for
macOS 13, arm64 and x86_64. No web views, no third-party editor or grid component.

## Modules

| Target | Path | What | Imports |
| --- | --- | --- | --- |
| `CDuckDB` | `Sources/CDuckDB` | C module over DuckDB's headers; link flags of the engine (`build/engine`, from `scripts/fetch-duckdb.sh`) | – |
| `DuckDBEngine` | `Sources/DuckDBEngine` | The engine: `Contract/` (protocols, value types: the only thing other modules use) and `Local/` (the implementation on DuckDB) | `CDuckDB`, Foundation |
| `DuckDBEngineMock` | `Sources/DuckDBEngineMock` | The same contract with canned data, delays, progress; for building and testing the interface | `DuckDBEngine` |
| `Assistant` | `Sources/Assistant` | Asking in plain language: the contract with a local model, and a scripted stand-in (see "Asking DuckDB") | Foundation |
| `Workbench` | `Sources/Workbench` | Models and controllers of the windows: query tabs, live querying, result paging, statistics scheduling. No views; tested without a screen | `DuckDBEngine`, `Assistant`, Foundation |
| `AppViews` | `Sources/AppViews` | Views that are tested without the app (the executable cannot be imported by tests): the line that says the app is working | AppKit, QuartzCore |
| `AssistantLlama` | `Sources/AssistantLlama` | The runtime behind `Assistant`: a local model run by llama.cpp's `llama-server` on 127.0.0.1 | `Assistant`, Foundation |
| `AskCommandLine` | `Sources/AskCommandLine` | `--ask`: a conversation without a window, printed and written as JSON. One implementation for the app and for `duckdb-ask` | `Workbench`, `AssistantLlama`, `DuckDBEngine`, `Assistant` |
| `duckdb-ask` | `Sources/DuckDBAsk` | The Ask agent as a command-line program; builds on Linux too (`docs/DEVELOPING.md`, "duckdb-ask on Linux") | `AskCommandLine` |
| `SHA256Fallback` | `Sources/SHA256Fallback` | SHA-256 where there is no CryptoKit; only Linux imports it | Foundation |
| `DuckDB` (the app) | `Sources/DuckDB` | AppKit views and the existing terminal | `Workbench`, `DuckDBEngine`, AppKit |
| `LauncherCore`, `CPty` | as before | The terminal side's logic | – |
| `PreviewSupport` | `Sources/PreviewSupport` | Quick Look: which of DuckDB's built-in extensions the extension's process registers, a connection for fixed statements with bound values, the time limit | `CDuckDB`, Foundation |
| `ParquetPreview` | `Sources/ParquetPreview` | Quick Look: the first rows of one Parquet file, with DuckDB locked down | `PreviewSupport` |
| `SQLPreview` | `Sources/SQLPreview` | Quick Look: a SQL file laid out and coloured as the editor does it; the text is tokenized and parsed, never run | `Workbench`, `DuckDBEngine` (the contract), `PreviewSupport`, `CDuckDB` |
| `DatabasePreview` | `Sources/DatabasePreview` | Quick Look: the structure and the first rows of a DuckDB or a SQLite database file, read-only and locked down | `PreviewSupport`, `CPreviewSQLite` |
| `CPreviewSQLite` | `Sources/CPreviewSQLite` | The system's SQLite (`/usr/lib/libsqlite3.dylib`) for Swift, and the one call of it that Swift cannot make | the system's `sqlite3` |
| `QuickLookViews` | `Sources/QuickLookViews` | Quick Look: the table, the text view and the view of a database, the short overview each of them is where it has little room, and the controller that hosts them | `ParquetPreview`, `SQLPreview`, `DatabasePreview`, `LauncherCore` (the colours), AppKit |
| `QuickLookPreview` | `Sources/QuickLookPreview` | The extension's executable (`Contents/PlugIns/QuickLook.appex`) | `QuickLookViews`, QuickLookUI |
| `quicklook-check` | `Sources/QuickLookCheck` | The previews' reading as a program: the build's checks, pictures. Not in the bundle | the six above |

DuckDB itself is one dynamic library on the Mac, `libduckdb-app.dylib` in `Contents/Frameworks`
(`scripts/build-duckdb-dylib.sh` links it from the official static archives and the app's own
httpfs and fts; it exports the C API only). `CDuckDB` links against it; in development and in
tests it is loaded from `build/engine/lib`. On Linux the archives are linked statically.

Quick Look (what the Finder shows for a Parquet file, a SQL file and a DuckDB or SQLite
database file when Space is pressed) is an app extension, a process of its own in the App Sandbox, on files somebody else made.
It must not carry the app's engine there, so `PreviewSupport` and `SQLPreview` are the TWO
exceptions to the rule below, on purpose. The Parquet preview opens DuckDB in memory, allows
it the one file, turns external access off, locks the configuration and runs three fixed
statements with the path bound. The SQL preview uses `Workbench`'s formatter and colouring
over a syntax object of its own (`SealedSyntax`), which gives the file's text to DuckDB's
tokenizer, parser and formatter and to nothing that could run it; the head comments of
`ParquetPreview.swift` and `SealedSyntax.swift` have the whole of it. The extension's process
registers only core_functions, parquet, icu and autocomplete with DuckDB. Nothing of the app
imports these targets.

The database preview (`DatabasePreview`) reads a DuckDB file with the same one DuckDB, opened
read-only on that file with external access off and the configuration locked, and asks the
catalog (`duckdb_tables()` and its like) and one fixed statement for the first rows of the
chosen table; a view's statement is shown and never run. A SQLite file is NOT read with
DuckDB (its sqlite extension is not in the app and nothing is downloaded) but with the
system's own SQLite, `/usr/lib/libsqlite3.dylib`: part of macOS, so no package dependency,
no code added to the bundle, and linked by the extension alone, not by the app's executable
(`scripts/build-app.sh` checks both). It is opened read-only and immutable, with views,
triggers, virtual tables and extension loading off and an authorizer that allows reading
and six built-in functions. Which of the two a file is, is told by its first bytes. The head
comments of `DatabasePreview.swift`, `DuckDBFileReader.swift` and `SQLiteFileReader.swift`
have the whole of it.

Rules: only `DuckDBEngine` imports `CDuckDB`. Views and `Workbench` talk to
`DuckDBEngine/Contract` and nothing else of the engine; they take an `Engine` from outside
(`LocalEngine()` in the app, `MockEngine()` in tests and while building), never construct
engine classes themselves. `Workbench` does not import AppKit.

Everything in the table except the app and `LauncherCore`/`CPty` is portable: Foundation only,
and built on Linux as well (`Package.swift` leaves the app, Sparkle and SwiftTerm out there).
What differs on Linux is behind `#if canImport(Darwin)` and is listed in `docs/DEVELOPING.md`; a new
Apple-only API in these targets breaks `scripts/build-linux.sh`.

## The contract (`Sources/DuckDBEngine/Contract`)

| File | Types |
| --- | --- |
| `Engine.swift` | `Engine`, `Instance`, `Session`, `DatabaseLocation`, `InstanceOptions`, `EngineError`, `QueryProgress`, `RunOutcome`, `StatementCheck`, `UTF16Range` |
| `Syntax.swift` | `SQLSyntax`, `Token`, `TokenKind`, `StatementSpan`, `StatementKind`, `SQLError` (`Kind`, `Cause`, `candidates`, `modelFeedback`) |
| `Preview.swift` | `PreviewPolicy`, `PreviewRefusal`, `PreviewOutcome` |
| `Exploring.swift` | `RunOptions`, `SQLError.readOnlyRefused`, `DirectoryListing`, `DirectoryEntry`, `FilePeek` |
| `SyntaxTree.swift` | `SyntaxTree`, `SyntaxNode` |
| `Secrets.swift` | `SecretInfo`, `SecretTypeInfo`, `SecretSpec` |
| `ResultFilter.swift` | `ResultFilter`, `FilterValue`, `ResultFilterError` |
| `SessionState.swift` | `SessionState`, `SessionStateScript`, `RestoreReport`, `RestoreEvent`, `RemoteRestore`, `ScratchDatabase` |
| `PreviewTargets.swift` | `PreviewTarget`, `PreviewSQL`, `SQLSyntax.previewTargets(in:)`, `SQLSyntax.previewSQL(for:in:)` |
| `Results.swift` | `ResultHandle`, `ResultPage`, `ResultColumn`, `ColumnClass`, `ColumnAlignment`, `SortKey`, `PersistedResult` |
| `NestedValues.swift` | `NestedValue`, `NestedField`, `NestedEntry`, `ScalarKind`, `NestedBounds`, `NestedKind`, `ResultColumn.nestedKind`, `ResultColumn.shortTypeName` |
| `Catalog.swift` | `Catalog`, `CatalogSnapshot` (databases → schemas → tables/views → columns), `Completion`, `Suggestion`, `SuggestionKind` |
| `Statistics.swift` | `ColumnStatistics` (summary, histograms, top values), `StatisticsBasis`, `Extensions`, `ExtensionInfo`, `ExtensionUpdate`, `ExtensionChange`, `OperatorProfile`, `ResultProfile`, `RunStatistics`, `PipelineProgress` (reserved) |

The doc comments in those files are the specification. In short:

- **One `Instance` per database window, one `Session` per query tab.** An instance is one
  open database plus whatever is attached to it. One instance per file: `Engine.open` throws
  `alreadyOpen` for a file an instance holds; ask `Engine.openInstance(at:)` first and bring
  that window forward. A session has its own current schema, settings, variables, temporary
  tables and transaction.
- **Threading.** Everything may be called from any thread, the main thread included.
  `async` functions take as long as the database needs and never block the caller. Functions
  that are not `async` return at once and are fine per keystroke on the main thread
  (`SQLSyntax`, `PreviewPolicy.refusal`, `Session.interrupt`, `isBusy`). Progress closures
  arrive on a queue of the engine: hop to the main actor.
- **One statement at a time per session.** `run`, `preview` and `check` of one session wait
  for each other. To replace what runs: `session.interrupt()` (returns at once), then call
  again; the interrupted call returns `.interrupted` within milliseconds.
- **Offsets and ranges are UTF-16 code units** of the string passed in (`UTF16Range =
  Range<Int>`, same numbers as `NSRange`). DuckDB reports bytes; the engine converts.
- **Results** are complete before a `ResultHandle` exists (rows are in the instance's result
  store on disk), so `rowCount` is known and `page(offset:count:)` is fast anywhere. Cells are
  display text (`nil` = NULL) as DuckDB casts values to VARCHAR; a text longer than 1,000
  characters is cut in a page (`ResultPage.fullLength(row:column:)` says so), and
  `cell(row:column:)` has the whole value. Dispose of handles that leave the screen.
- **Sorting and filtering** are done in the store over all rows, never over a page:
  `sorted(by:)` and `filtered(by:)` each write a list of row ids in the wanted order (a table
  with one column), and the handle they return pages through that list; they combine in
  either order and share the rows. A `ResultFilter` is a value (Codable): conditions on
  columns and on places inside nested columns, and a search in all columns; values are
  always written as literals. `sqlPredicate(columns:)` gives it as a WHERE clause, the same
  text the engine filters with. Statistics of a filtered handle are about the rows that
  passed; a top value or a histogram bin turns into a condition
  (`ColumnTopValues.condition(forEntry:)`, `ColumnHistogram.conditions(forBin:of:)`).
  The window sorts (a click on a column's header) and does not filter: `ResultFilter` is
  not used by it. A result's order is kept across a relaunch (`PersistedResultView`: the
  column, the direction, and the names and types of the columns it was made for): a kept
  result's with the result in the result store (`ResultClientInfo.view`), the live
  preview's with the tab (`PersistedTab.previewView`, put on the next preview that has the
  same columns). (Filtering in the window was built and taken out again: commit `a4a5b47`.)
  What the window tells the store about a kept result (its order, a pin) is written one
  after the other, and `DatabaseWindowModel.closeInstance` writes every order as it was
  asked for and waits for the store (`ResultPersisting.settle`) before the instance closes:
  nothing asked for in the last moment before a quit or a close is lost.
- **The result store is a DuckDB instance of its own**, with the store's file attached. A
  statement's rows are read chunk by chunk as DuckDB produces them and appended as they are,
  through the C API (`Local/NativeStream.swift`): queries, and the rows of RETURNING, EXPLAIN,
  CALL and PRAGMA alike. So the user's statements cannot see, use or detach the store; a
  query that writes as a side effect (`nextval`) or runs inside a transaction is kept like
  any other; and paging, sorting and statistics run with DuckDB's own settings whatever a
  session has set. Measured: 22 million rows of five columns (900 MB in the store) in 7.4 s,
  100 million rows of three integers in 3.6 s. The store's instance has a quarter of the
  memory. A column of a type the store cannot have (a type of an extension, a type made
  with CREATE TYPE, an ENUM of more than 10,000 values, a struct without names) is kept as
  its text, under its own type's name. Timestamps with time zone are shown in the store's
  time zone (the system's), not in one a session has SET.
- **Errors** of statements are `SQLError` values with a kind, DuckDB's message and, when
  DuckDB gives one, the range to underline. `missingExtension` names an extension to offer.
  For whoever repairs the statement (a person, or the language model that wrote it), an
  error also has DuckDB's own name of its type (`type`: "Binder", "Parser", "Catalog",
  "Conversion", "IO", ...), the name that did not resolve (`name`), what DuckDB offers
  instead (`candidates`: the columns of "Candidate bindings", the table of "Did you mean",
  the signatures of "Candidate functions"), and `modelFeedback`: type, message, and the line
  of the statement with a caret under the place, as the command line client prints it.
  `cause` tells apart what a window words itself: `.fileNotFound(path)`,
  `.noFilesMatch(pattern)`, `.permissionDenied(path)`, `.missingExtension(name)`, `.other`.
  `run`, `check` and `preview` all give the same error for the same mistake.
- **Many results at once.** Every query result is a table of its own in the store and is
  never replaced by a later run; handles can be paged, sorted and asked for statistics at any
  time, also while their session runs the next statement. `approximateByteSize` (per handle)
  and `Instance.resultStoreByteSize` are there for a budget; a sorted handle counts only its
  order and shares the rows, which go when the last handle that shares them is disposed of.
  Disposed space is reused by the next results.
- **Results that survive a restart.** With `InstanceOptions.resultStoreKey` (`.database` for
  a database file, `.named(id)` for a window on a database in memory) the results of
  statements that were RUN are kept in a store that outlives the instance: one DuckDB file per
  key under `~/Library/Caches/org.duckdb.DuckDB/results`, one table per result, plus a table
  of what is kept (statement, time, columns as shown, size, a `clientInfo` text of the
  window's own, a mark of the database's state). `Instance.persistedResults()` lists them with
  handles; `ResultHandle.persistentID` says which handle is which; disposing of a kept result
  removes it, letting go of it keeps it. Not kept: previews, results in memory, sorted views.
  A store that cannot be opened never keeps a window from opening (`resultStoreState`). This
  writes query results to disk: `resultStoreKey: nil` is the setting that turns it off.
  At launch, call `Engine.removeResultStores(unusedForDays: 30)`.
- **Extensions that install themselves.** DuckDB installs and loads known core extensions
  when a statement needs one (`InstanceOptions.autoinstallExtensions`, on by default), also
  when a statement is only prepared for a preview or a check. `Instance.extensionChanges()`
  is a stream of what was installed and loaded, with the statement that caused it (nil when
  somebody pressed Install): show a notice when the statement is not nil. httpfs is part of
  the engine and never downloaded.
- **Transactions.** Mistakes the parser or binder finds do not end a transaction the user
  opened (`InstanceOptions.keepTransactionOnSyntaxErrors`, on by default; the command line
  client is stricter), so `check` keeps underlining inside one. Errors while a statement runs
  and interrupts do end it, which is why previews are off inside a transaction. A query that
  is run inside one gives its result as always; it is not kept beyond the instance.
- **Nested values.** `page(offset:count:structured: true)` adds, for columns that are a LIST,
  ARRAY, STRUCT, MAP or UNION, each cell as a `NestedValue` tree (read from the typed values,
  not parsed from text; leaves are text as DuckDB writes them, with a `ScalarKind`), cut at
  `NestedBounds.page`. `ResultHandle.cell(row:column:)` gives one cell whole, for an inspector;
  `cellSQLText(row:column:)` gives it in SQL, which is what copying a cell yields whatever the
  grid draws. `ResultColumn.nestedKind` and `shortTypeName` are for the header. JSON is a
  scalar of kind `.json`.
- **Where the engine's files go.** Never the working directory. A database in memory gets a
  temporary directory of its own under `~/Library/Caches/org.duckdb.DuckDB/tmp`, removed
  when the instance closes (a database file keeps DuckDB's `<file>.tmp` beside it); remote
  cache blocks that leave memory spill there; `max_temp_directory_size` is capped at a tenth
  of the free space. Relative paths that a user writes in SQL (`COPY ... TO 'out.csv'`) are
  still resolved against the app's working directory: the app should set that to the user's
  home directory at launch.
- **A database file is in one instance.** As its own database or attached: an ATTACH of a file
  that another window has is refused, and such a file cannot be opened as a window's own.
- **Suggestions** (`Instance.completion`) are DuckDB's own, put in order: behind `alias.` only
  that table's columns; elsewhere the columns of the statement's tables first (written with
  their alias when two tables have the name); each with a line of detail (type and table, a
  function's signature) and DuckDB's description where it has one.
- **The catalog** is read as a `CatalogSnapshot` value; take a new one after a `RunOutcome`
  with `catalogMayHaveChanged` and compare with `==`.

## Live querying: the rules

Live querying is on by default. What may run by itself is decided by the engine, not by the
views: `Session.preview(sql, policy:)` with a `PreviewPolicy` (defaults: 1,000 rows, 0.4 s).
The controller's part is the timing: on a keystroke, interrupt the running preview, wait
150 ms without another keystroke, then call `preview` for the statement under the cursor
(`SQLSyntax.statement(at:in:)`).

1. Exactly one statement, and the parser must call it a query (`StatementKind.select`: SELECT,
   FROM, VALUES, TABLE, DESCRIBE, SHOW, SUMMARIZE). Everything else runs only on ⌘↵.
2. Nothing that is a query on somebody's server: no string literal that names one (`md:`,
   `postgres:`, ...), no table of an attached database that is not DuckDB's own.
3. No call of a function with effects, by name (`nextval`, `query`, `setseed`,
   `enable_logging`, ...) and by what the database says (per session, read again when the
   catalog changes): a scalar function that `duckdb_functions()` marks as having side
   effects, other than the few that only differ from call to call (`random`, `uuid`); a
   table function that is not known to only read; where a table stands, a function that is
   not known at all (it would be of an extension that is not loaded); and a view or macro of
   the user's, temporary ones too, whose definition reaches any of these. A name is a call
   when a parenthesis follows it, whatever comments stand between.
3a. A function that reads a file must have its location written out as a string (or a list
   of strings), in any form of literal: `'ht' || 'tps://...'` or `getvariable('f')` is not
   previewed (`.computedLocation`), since what it will be cannot be told without running it.
4. Remote FILES (`https://`, `s3://`, `hf://`, ...) are previewed (`PreviewPolicy.remotePreviews`:
   `.on` by default, `.ask`, `.off`), because what a preview reads of them is cached by the
   instance and the previews that follow transfer nothing. Not by typing: a location with a
   pattern (`s3://bucket/*.parquet`), which would list a bucket.
5. Not while the session is inside a transaction the user opened: an error while the preview
   runs (a failed cast in a half-typed expression), or the interrupt that ends it, would end
   the transaction. (`check` still binds there.)
6. The statement is prepared; an error comes back with its range and nothing runs.
7. It runs with the row limit, and the engine interrupts it itself when the time budget is
   spent (`.paused`); the budget is `remoteTimeBudget` (5 s) when it reads remote files.

The controller's part for remote files: preview only when the text has not changed for
`PreviewPolicy.remoteDebounce` (0.8 s) and the cursor is not inside one of the literals
(`PreviewPolicy.remoteSources(in:syntax:)` gives their ranges), so that a half-typed URL is
never asked for. `Session.check` never binds a statement that names anything remote.

What the cache does, measured against a local server that logs every request (DuckDB 2.0.1,
a 239 MB Parquet file of 20 row groups, a 6.6 MB CSV file, three 1.2 MB Parquet files):

| Statement | cache off: requests, bytes | cache on (default): requests, bytes |
| --- | --- | --- |
| first 1,000 rows of the Parquet file | 1 HEAD + 8 GET, 12.5 MB | 1 HEAD + 7 GET, 12.2 MB |
| the same again | 1 HEAD + 8 GET, 12.5 MB | 1 HEAD, 0 |
| with `WHERE id > 4000000` | 1 HEAD + 31 GET, 58.6 MB | 1 HEAD + 30 GET, 58.3 MB |
| with two columns instead of all | 1 HEAD + 6 GET, 9.2 MB | 1 HEAD, 0 |
| DESCRIBE; a check; `count(*)` | 1 HEAD + 1 GET, 0.26 MB each | 1 HEAD, 0 each |
| `sum` of one column (all row groups) | 1 HEAD + 21 GET, 40.3 MB | 1 HEAD + 14 GET, 28.3 MB; again: 1 HEAD, 0 |
| first 1,000 rows of the CSV file | 1 HEAD + 4 GET, 6.6 MB (the whole file) every time | once; then 1 HEAD, 0, also with a WHERE |
| first 1,000 rows of three Parquet files | 3 HEAD + 5 GET, 0.56 MB every time | 3 HEAD + 3 GET, 3.6 MB once; then 3 HEAD, 0 |
| the same statements on another session | as the first time | 1 HEAD, 0 |
| a file that changed on the server | read again | noticed by the HEAD (ETag, Last-Modified), read again |

So with the cache a preview costs data only for what no earlier statement of the window has
read, and one HEAD request per file otherwise. The cache lives in memory within DuckDB's
memory limit (108 MB after the run above) and is shared by all sessions of the instance.
Two further settings of DuckDB remove even the HEAD (`enable_http_metadata_cache`,
`parquet_metadata_cache`), but then a file that changed on the server went unnoticed (the
old rows came back): they stay off. What the first preview of a large file transfers (12 MB
of 239 MB here, 58 MB with a filter that starts late in the file) is DuckDB reading whole
column chunks of several row groups in parallel; the row limit does not bound it.

Parts of a statement can be previewed by themselves: `SQLSyntax.previewTargets(in:)` gives
the CTEs (with the range of the name and of every use), the subqueries and the branches of
set operations of one statement, from the tokens alone; `Session.preview(_:target:policy:)`
runs the statement that produces a part's rows under the same rules, with error ranges in
the original text. A part that uses columns of the query around it fails with
`SQLError.subtype == SQLError.dependsOnOuterQuery`: say so, it is not a mistake.

Outcomes and what the window does with them: `.result` show it; `.failed` keep the last result
dimmed, underline the range, message in the status line; `.paused` keep the last result, say
"preview paused, ⌘↵ runs it"; `.notPreviewable` keep the last result, no message beyond a hint
of why; `.interrupted` nothing (a newer keystroke took over). Never clear the grid for an error.

A preview runs inside a read-only transaction: whatever gets past the rules cannot change the
database (a preview that tries is answered with "this query would change something"). Text
values of a preview are cut at 1 MiB (DuckDB makes a whole chunk of values before it looks for
an interrupt). `check` and `explain` bind a statement only when nothing in it, by rules 2 to
3a and by the views and macros it names, could reach the network or run something; otherwise
they only parse. A test with a web server that counts requests holds them to it.

Why the rules (measured with DuckDB 2.0.1): preparing a statement that reads an https URL
makes a request; a read-only transaction does not stop `COPY ... TO` (which is why only
queries are previewed), but it does stop a sequence from moving. What the rules do not
stop, by decision: a preview or check whose statement needs a known extension for
another reason (a cast to INET, a spatial function) lets DuckDB download and install it, as
the command line client would; `Instance.extensionChanges()` reports it. With automatic
installs off, or offline, such a statement fails with `SQLError.missingExtension`.

Every result carries how it was made (`ResultHandle.profile`): profiling is always on, for
previews too (a decision; measured once, about 1 ms on a 5 ms preview in a debug
build). A preview's trace is marked (`isPreview`, `rowLimit`): it is that of the statement
with a row limit, which may stop early or plan differently. For what is not previewed,
`Session.explain` gives the plan without running anything, within the limits of `check`.

The Execution side of the results area shows it as a picture whose design is that of the
pages DuckDB itself makes of a profile (`python -m duckdb.query_graph`, and the page of
`EXPLAIN (ANALYZE, FORMAT HTML)`), drawn by the app with AppKit: there is no web view and
nothing of those pages in the app. In front the figures of the statement (total and
processor time, rows returned and scanned, peak memory, data read and written, as far as
DuckDB reports them); then the operators as boxes in a tree, the one that produces the result
on top and its inputs below, joined by lines as wide as the rows that flow through them. A
box has a stripe in the colour of the operator's kind (scan, join, aggregate, ...), its
rows, time, rows scanned and the planner's estimate, a bar for its share of the time, and its
most telling details on a line each; it is tinted and outlined gold from 1% of the time,
orange from 10%, red from 25% (the steps of DuckDB's page), and an operator under 1% is a
small box of name and numbers. Two or more such operators in a row, each with one input,
are one dashed node ("4 operators · 0.3 ms", a dot per kind) that a click opens into its
boxes and closes again, as on DuckDB's page; the operator the result comes out of always
has its own box, and choosing a member in the list opens the run. A click on a box opens everything DuckDB says about the operator
(the tooltip has it uncut). Beside the tree, the operators by time with the slowest first,
under one bar of the kinds' shares; a click on a row shows and marks its box, a click on a
box marks its row. The tree scrolls both ways, a pinch or "Fit" makes it smaller. A plan
opens at 100% when it is no wider than the view and else at Fit (the width, not under 40%),
scrolled to the top with the root in the middle. A preview
and a plan that was not run are marked as before, and a plan that was not run has no times,
colours or list. `Workbench/ProfileGraph.swift` is the arithmetic in plain values (what
stands in a box, its size and place, the lines, the colours' steps, the ranking, the
figures; `ProfileGraphTests`), `Window/ExecutionViewController.swift` draws it;
`--render-shots <dir> --only p` (real engine) and `--mock-engine --only d` make the pictures.
Left out of DuckDB's pages: the search, folding a subtree away, the times of the planner's and the optimizer's phases (the C API hands the groups of
figures out without their names), build and probe marks on a join, the statement's text
(it is in the editor above).

⌘↵ runs the selection if there is one, else the statement under the cursor (`Session.run`,
one statement per call); ⇧⌘↵ runs every statement of the text in order, stopping at the first
failure.

## The editor

`QueryEditorViewController` (`Sources/DuckDB/Editor`) is the SQL editor of a query tab; the
window talks to it through `QueryEditing` and hears from it through `QueryEditorDelegate`
(`Sources/Workbench/Editor/EditorInterface.swift`, whose comments are the specification:
ranges are always in the whole editor text, who owns a `ResultHandle`, what ⌘↵ runs). Its
logic is in `Workbench` and tested without a screen:

- `Editor/`: one tokenization per edit (`SyntaxSnapshot`), colours as roles of DuckDB's scheme
  and the stretch to colour again after an edit (`SyntaxColoring`), the keys as text changes
  (`EditorCommands`), suggestions (`CompletionController`: the engine's, ranked again by how
  the typed word matches, what was accepted lately and the tables of the statement, plus the
  columns of the last live preview).
- `LiveQuery/`: `LiveQueryController` is the timing of the rules above (150 ms, interrupt,
  stale answers, nothing while a run is in flight). An error that only says the statement is
  not finished waits for a pause of 0.8 s (`ErrorDisplayPolicy`). What is previewed is the
  statement under the cursor, or a part of it that was chosen (a CTE, a subquery, a branch of
  a UNION: `PreviewTargeting`; the editor reports it as `PreviewTargetInfo`). The parts are
  the engine's (`SQLSyntax.previewTargets(in:)`, `Session.preview(_:target:policy:)`); a
  part that turns out to depend on the query around it falls back to the whole statement.

- Formatting: the layout is DuckDB's own (`duckdb_format_sql`), for the Format SQL command
  and while typing. `EngineFormatter` adds only what a person typing needs: the white space
  in front of the cursor and the word under it stay as typed, names keep their spelling
  (only what DuckDB's grammar takes for a keyword changes case), a result with other tokens
  is not taken, and statements with constructs DuckDB 2.0.1 lays out badly are left alone
  while typing (`EngineFormatter.Guard`: one case per misbehaviour, to be removed when it is
  fixed). The editor formats when a word is finished, never inside one, through
  `SQLSyntax.format(_:options:allowUnparsed:)`; which words are keywords it takes from
  `semanticTokens`. There is no other formatter in the app. Comments, struct literals and
  the WINDOW clause are not shown to DuckDB (it lays them out badly): the statement is
  formatted without them and they are put back (`EngineFormatter.reconciled`); a statement
  that ends in ORDER, GROUP or PARTITION is shown with a BY behind it, so that the word
  takes its line when it is typed.
- What the query says (`HoverDocumentation.swift`, `QueryNavigation.swift`): the function,
  table, view or column under the pointer (a card: `Catalog.functions(named:)`, the catalog's
  comments, a view's definition); the signature of the call the cursor is in, above its line
  (the call and its argument are read off the tokens, so a keystroke asks the engine
  nothing); go to definition, rename of a CTE or alias, a selection that grows by structure,
  the fix an error message proposes (`ErrorFix`). Keywords that are names where they stand
  are coloured as names (`SemanticColoring`, asked for in the typing pause).
- Typing: pairs, word selection (`EditorCommands.pair`, `deletePair`, `wordRange`); the list
  of suggestions takes Return only from somebody who moved in it or typed on
  (`CompletionController.acceptsReturn`).

The editor programme, where it stands: Group 1 is
done except drag-and-drop of text, dead keys and the emoji picker, which nobody has driven.
Of Group 2 these are open: completion of named arguments and options (`read_csv`, COPY,
ATTACH, CREATE SECRET: the names are in `FunctionSignature.namedParameters`, and
`FunctionLookup.enclosingCall` says which call the cursor is in); alias and scope awareness
(columns for a SELECT list written before its FROM, the qualified form where a column is
ambiguous, JOIN ... ON suggestions, the columns of `* EXCLUDE (`/`REPLACE (`, expanding `*`);
a click on the error pill to apply `ErrorFix` (⌥↩ and `applyErrorFix()` exist); a review of
file path completion; the two certain diagnostics (`= NULL`, an unused CTE). Groups 3
(multiple cursors, line operations, folding, snippets, find and replace) and 4 (what a
`.sql` document needs of the editor) are not begun. Every item is a pure function in
`Workbench/Editor` with tests in `Tests/WorkbenchTests/Editor*`, a hook in
`QueryEditorViewController`, and a check through synthetic keys in `EditorDemoTools.swift`
(`--measure`, with `--real` for what needs DuckDB); `--measure --huge` and `--long` print
what a keystroke costs.

What the window adds to the editor: its settings (`WorkbenchSettings`: `autoFormat`,
`formatOnPaste`, `keywordCase`, `showHoverDocumentation`, `showSignatureHelp`,
`autoClosePairs`, applied to every editor by `QueryAreaViewController.applyPolicy`), the
Query menu's items for its commands (Format SQL, Select Statement, Rename… with the prompt
for the name, Go to Definition, Apply Fix), and the sidebar's answer to
`requestsRevealOfTable`. On the quit path the coordinator calls `Engine.shutdown()` after
the session's state is on disk.

`DuckDB --editor-demo` (`Sources/DuckDB/Editor/EditorDemo.swift`) shows the editor alone,
against the mock or (`--real`) DuckDB in memory; `--snapshots <dir>` draws it into PNG files
without a window, `--measure` prints timings and checks the keys and the colouring. Run the
headless modes from a copy of the executable under another name (`DuckDBEditorDemo`): they
end with status 70 and a stack on stderr when a check goes wrong, never with a crash report.

## The summary of a table

One click on a table or view in the sidebar shows its summary in the main area, in the
window's one **transient tab** (`DatabaseWindowModel.summaryTab`, behind the query tabs, its
name in italics): the next object clicked takes the tab over; it is never written with the
tabs, never has a query tab's session and adds nothing to any stack of results; "Keep", a
double click on it or Return in the sidebar makes a query tab with `FROM schema.table` of it.
The arrow keys in the sidebar are followed once they rest (150 ms).

`TableSummaryModel` (`Sources/Workbench/TableSummaryModel.swift`) reads the parts on a session
of its own, one after the other, each shown when it is there, all dropped (the session
interrupted, the handles disposed of) when another object is chosen:

1. the definition (`Catalog.definition`; the catalog's columns when DuckDB has no text);
2. the first 100 rows (`Session.preview` of `FROM db.schema.table` with a row limit of 100);
3. for a table, `count(*)` (the catalog's estimate meanwhile);
4. the profile of the columns, which is the Column Explorer's `StatisticsModel` on a handle
   chosen so that it is cheap: the table whole up to 200,000 rows, a reservoir sample of
   100,000 rows above that, the first rows when the sample does not come within 3 s; the
   basis is said beside the numbers.

Everything that reads rows goes through `Session.preview`, so the preview's rules hold (read
only, capped, nothing of a server's without the person's word, the window's setting for
remote previews). What the rules refuse, or what does not come within its time, is "Not
previewed" with a Run button; Run reads by `Session.run` (100 rows, and 10,000 for the
profile) and disposes of the results when the summary goes, so they are never kept.

Comments come with the catalog (`CatalogTable.comment`, `CatalogColumn.comment`: the summary
and the sidebar's tooltips), the definition from `Catalog.definition`. When the profile is of
the whole table the distinct values are counted (`count(DISTINCT ...)` per column, by the
preview); an estimate is marked with "≈", in the Column Explorer too.

## Filtering a result

The rows of a result are filtered by the engine over all of them (`ResultHandle.filtered(by:)`),
never by the window over a page. The window's part (`Sources/Workbench/ResultFiltering.swift`,
`ResultSlot` in `QueryTabModel.swift`, `Sources/DuckDB/Window/ResultFilterBar.swift`):

- **`ResultSlot`** keeps the result as the statement returned it (`base`), the rows that pass
  the filter (`rows`: what the Column Explorer describes) and those in the order asked for
  (`current`: what the grid pages from). A change of filter or order asks the engine for a
  new view and gives up the one that was on its way; `filter` is what was asked (the chips),
  `appliedFilter` what the rows on screen passed. A condition the engine refuses
  (`ResultFilterError`) leaves the rows as they were and is marked on its chip with DuckDB's
  words; the order can still change.
- **The line of filters** is above the rows only while the result has a filter or the person
  asked for it (Query > Filter Results, ⌥⌘F, the funnel in the pane's header): a search in
  all columns, a chip per condition (a click opens it again, × removes it), "+" for a
  condition on any column, "Apply to Query" and "Clear". Conditions also come from a
  column header's menu ("Filter “name”…": the popover with the tests the column's type
  offers, `FilterOperator.available(for:)`), from a cell's menu ("Filter by This Value",
  "Exclude This Value") and from a click on a frequent value or a histogram bar of the
  Column Explorer (the engine's own conditions for them; such a click replaces the column's
  filter, the same click again removes it). A filtered column has a funnel in its header,
  and the status line says "12 of 4,096 rows".
- **"Apply to Query"** opens a new query tab with `FROM (<the statement>) WHERE ... ORDER BY
  ...` (`FilterSQL.query`): each condition as `ResultFilter.sqlPredicate` writes it, which
  is the text the engine filters with. Not offered for rows that no query can read from (a
  previewed part of a statement, PRAGMA, RETURNING) or when a clause would name one of two
  columns with the same name.
- **Across a relaunch** (`PersistedResultView`: the filter, the order, and the names and
  types of the columns it was made for). A kept result's view is part of the window's own
  text with the result in the result store (`ResultClientInfo.view`), written when it
  changes and applied again when `ResultHistory.restore` brings the result back. The live
  preview's view is kept with the tab (`PersistedTab.previewView`) and put on the next
  preview that has the same columns: the first one after a relaunch, and, while a statement
  is being typed, each following one; a preview with other columns drops it. Whether the
  line is up without a filter is `PersistedTab.showsFilterBar`.

Not built: conditions on places inside a nested value (`ResultFilter.PathStep`; the model
and the chips carry them, no form makes them), and `isIn` lists.

## Asking DuckDB

The app's name in what it says about itself is `AppName.display`, the one place that says it. Its
centre: questions about data in natural language, the model working out the SQL, and DuckDB
executing it. A model that runs on the Mac writes the statement; DuckDB
runs it; the SQL editor and the terminal are the other two modes of the same window. No
cloud inference, no telemetry, no account. What exists is everything on the app's side of
one contract, with a scripted stand-in for tests and pictures, and a real runtime (below).

| Target / folder | What |
| --- | --- |
| `Assistant` (`Sources/Assistant/Contract`) | The contract. `SQL.swift`: `Assistant.draft`, `SQLRequest`, `DraftEvent`, `StatementBinder`, `SQLEvent` and the pipeline `Assistant.sql(for:binder:)`. `Models.swift`: `ModelLibrary`, `ModelEntry`, `ModelState`, `ModelChoice`. `Knowledge.swift`: `KnowledgeSource`, `DocPassage`, `SystemBrief`. `Session.swift`: the optional tool session (`ask`, `ToolExecutor`, `AssistantEvent`) and `AnswerMarkup`. Foundation only: it knows neither DuckDB nor any runtime |
| `Assistant` (`Sources/Assistant/Mock`) | `MockModelLibrary` (downloads that pause, break off, resume, fail to verify), `MockAssistant` (drafts from an `SQLScript`, tool sessions from a `MockScript`; `DemoSQL` and `DemoScripts` have the canned ones), `SamplePack` and `InMemoryKnowledgeSource` |
| `Sources/Workbench/Ask` | Headless: `AskPipeline.swift` (schema digest, binding, "is it a read", the run), `AskConversationModel` (turns, results, proposals, persistence), `AskTurn.swift` (the Codable values), `AskTools` (the gate's policy, and the tools of the optional session), `AnswerText`, `ModelSetupModel` and `AskSettings`, `KnowledgePack` |
| `Sources/DuckDB/Ask` | Views: `AskAreaViewController` (the conversations as tabs), `AskViewController` (one conversation), `AskTurnView`, `ModelsViews`, `SurfaceContainerViewController` and the window's hooks (`AskWindowSupport.swift`), `AskServices`, `AskShots` |

### The runtime, and asking as an agent

A real model runs: `AssistantLlama` (`Sources/AssistantLlama`) implements the contract on
llama.cpp's `llama-server`, bundled at `Contents/Helpers/llama-server`
(`scripts/build-llama.sh`: pinned tag, static, Metal, universal; signed without
entitlements). `LlamaHelper` starts it lazily with the chosen GGUF file on 127.0.0.1, on a
port the system hands out, with a key made for each launch, offline; restarts it when it
died; stops it when idle for five minutes, at quit, and (a watcher) when the app dies.
`LlamaModelLibrary` is the catalogue (Qwen3.5 9B from 16 GB, 27B from 32 GB, 35B-A3B from
48 GB; the 4B below the minimum; what each was measured to need is in the comment there) and
the files in `~/Library/Application Support/DuckDB/Models` (Import… copies a GGUF file
there; Download fetches a catalogue model, below). `AskServices.forApp` plugs it in
(`Sources/DuckDB/AssistantLlama/LlamaServices.swift`).

**The download of a model** (`LlamaModelDownload.swift`; Foundation's `URLSession`, nothing
added) is the only use of the network for asking, and happens only when the person presses
Download or Resume: one GET for the catalogue's address (`LlamaCatalogueModel.url`: https,
huggingface.co, a pinned commit) and the redirect to the storage it answers with. The
session is ephemeral, without cookies, cache or credentials; the request says
"DuckDB.app/<version>" (the app's own version, 0.1.0) and nothing else. No telemetry, no account, no token.

- The bytes are appended to `<file>.partial` in the models folder. **The partial file is
  the whole state of a download**: its length is where the next request begins (`Range`),
  after a pause, a broken connection, a quit or a crash; nothing else is written down.
  `state(of:)` reads it: a partial that is there is a paused download.
- The SHA-256 is kept while the bytes arrive; on a resume what is on disk goes through the
  hash first. When the file is whole, its length and hash must be the catalogue's
  (`.verifying`); then it is renamed to its name in one step, so a file named like a model
  is a whole, checked model. Otherwise it is removed and the state is
  `.failed(.verification)`. A server's file of another length is refused when the server
  says its length.
- A server without ranges (200 to a `Range` request): the partial is emptied and the
  download starts over. 416: the same, once. A redirect from https to anything else is not
  followed. A connection that broke is taken up again by itself three times (2, 4, 8 s
  apart; a try that brought bytes starts the count again), then it is `.failed(.network)`
  with what is kept, and Resume goes on.
- Before it starts: the free room of the disk must be the bytes still to come and 1 GB
  (`.failed(.noRoom)` says both numbers). A second copy of the app cannot write the same
  partial (`flock`).
- The partial and the downloaded file are excluded from Time Machine (they can be had
  again); an imported file is not (it may be the only copy).
- Quit: `applicationWillTerminate` calls `LlamaDownloads.cancelAllForExit()`, which cancels
  and waits for nothing. Nothing can be half-done: bytes are only appended.
- `LlamaDownloadSettings` is what a test changes: the address (a server of its own on
  127.0.0.1, `Tests/AssistantLlamaTests/DownloadServer.swift`), the free room, the waits.
- The app is not sandboxed and its one entitlement is about library validation
  (`release/DuckDB.entitlements`); the hardened runtime does not restrict outgoing
  connections, and the address is https, so App Transport Security needs no exception.

In the list of models (`ModelSetupModel`, `ModelsViews.swift`) a download shows its bytes
and the time left at the pace of the last twenty seconds (`DownloadPace`), Pause/Resume,
Cancel Download (removes what arrived), a failure in words with Resume or Try Again, and
where the file comes from (`ModelEntry.source`). A model that became ready is chosen when
none was, and the window asks without a new launch.

What answers is **the agent loop** (`Assistant.ask`, `LlamaAgent.swift`; an assistant says
so with `prefersToolSession`). The model has one instrument, `run_query`: one read-only
DuckDB statement through the preview's gate (`AskTools`), for tables and for the file
system alike (`glob` to list, `read_blob` without its content for sizes, `DESCRIBE`,
`sniff_csv`, a reader with a pattern for a group of files; `AskPeek` lets file contents be
read whole only for small files named exactly). It runs a statement, reads the compact
result, runs another, and answers; a statement that fails is a result like any other and is
repaired from DuckDB's error, which comes with its class and the line it points at
(`AskSQL.words(for:in:)`) and, for the mistakes a small model makes again and again, with the
one thing to change in the person's own names (`AskAdvice`: a column name that needs quotes,
a field of a list of structs, UNNEST, a decimal comma, a date in another notation). A
question that names a file or a folder comes with what the app sees of it (`AskFileFacts`)
and the columns of the files (`AskTools.columnFacts`: of a folder, every kind of file in it). The conversation accumulates: every request carries the turns
before it as they happened (`ConversationTurn.steps`: the statements with what the model
read), behind an unchanging head (the working method, the cheat-sheet, what there is), so
the helper evaluates only what is new; when it no longer fits, the oldest turns are replaced
by the summaries the app wrote (`ConversationTurn.summary`), never dropped. The runtime
holds the loop: at most `AskConversationModel.maxToolCalls` (8) statements and
`LlamaAssistant.agentSeconds` (180) a question; a statement that ran already is not run
again: the repetition is dropped and the generation sampled anew (twice at most) before the
model is told, the second repetition it is told about ends the loop, and so does the fourth
time in a turn that it asks for a result it already has; at an end the model answers without
tools and the answer says it was stopped. A change that was asked for and answered with a
claim or with "I cannot" is written as the statement itself (one generation under a grammar,
without the tools) and proposed by the app. The turn shows the steps as its trace, then the
answer, then the rows of the last statement that worked. `defaults write <bundle id>
AskAgent -bool NO` goes back to the fixed pipeline below (`DuckDB --ask … --pipeline`
likewise); `DuckDB --ask "<question>" --then "<follow-up>"` runs a conversation without a
window (`Sources/AskCommandLine`; `duckdb-ask` is the same as a program of its own). Documentation search is off (it needs fts, which the engine does not link).

### The pipeline: fixed, and the app's

A turn is the question, the statement the model wrote, and the result DuckDB returned. The
model does not steer a loop of tools; the steps are always the same:

1. **Context** (`AskTools.schemaDigest`, `AskConversationModel.runPipeline`): every table, view
   and added file with its columns, types, comments and a few sample values (three rows a
   table, read through the preview's gate), cut to the model's context (tables that do not
   fit are named); the brief; passages of the documentation when the question asks how
   something works (`AskPipeline.wantsDocumentation`); for a follow-up ("only for 2024", "by
   month instead") the previous question, its SQL and its result's columns (`PreviousStatement`).
2. **One statement** from the model: `Assistant.draft(SQLRequest) -> AsyncStream<DraftEvent>`.
3. **Binding** (`StatementBinder`, implemented by `AskTools.bindingError(of:)` on
   `Session.check`: parsed, and bound where binding cannot reach outside; nothing runs). An
   error goes back to the model with DuckDB's message (`SQLRequest.attempts`), at most three
   times after the first draft. Steps 2 and 3 are `Assistant.sql(for:binder:repairRounds:)`,
   an extension written once for every runtime, which reports `candidate`, `bindError`,
   `repaired`, and ends in `final`, `unbound` (the last draft with DuckDB's error: shown as
   such with "Open in SQL Editor", never a made-up answer), `answered`, `cancelled` or `failed`.
4. **DuckDB runs it** (`AskConversationModel.execute`). A statement runs by itself only when
   it is known to read: one query that passes the preview policy's text rules (`AskPolicy`:
   no function with effects, no server, no remote listing, `duckdb_secrets` denied) AND that
   `Session.check` bound under them (what it only parses could reach outside or run
   something). Then it is a real `Session.run` with progress and Cancel, and its result is a
   kept result of the database like any run's. Everything else (a write, ATTACH, INSTALL,
   COPY, a sequence, an unknown function) is shown with "Run This" and runs when the person
   clicks. A statement with credentials is neither run nor proposed. A test puts six kinds
   of change through the pipeline on DuckDB and finds everything as it was.

Why fixed (measured on the candidate models): the repair loop
lifts a 9B model from 60% to 71% correct, while a free tool loop adds nothing and does not
stop in 16 to 31% of runs. A question that is not about data gets a short answer in words
(`DraftEvent.text`) from the passages the app looked up, with `{{doc:id}}` references.

### Exactly what a runtime has to implement

1. **`Assistant.draft(_:)`**: build the prompt from `SQLRequest` (`brief`, already cut to its
   token budget; `schema`; `documentation`; `previous`; `attempts` with DuckDB's errors;
   `question`), generate, and yield `.statement(sql)` once (fences and trailing semicolons
   are stripped by the pipeline), or `.text` pieces for an answer in words; `.status` and
   `.thinking` on the way if it has them; `.failed(.noModel | .outOfMemory | .contextFull |
   .runtime)`. Stop within a token or two when the consumer stops iterating. It touches no
   database, no file of the person's and no network: it only generates.
2. **`ModelLibrary`**: the list (`ModelEntry`: name, publisher, licence, download size, memory
   needed, recommended tier, context length), each model's `ModelState` (`notDownloaded`,
   `downloading(received:total:isPaused:)`, `verifying`, `ready`, `failed(_, received:)`),
   `download` (starts or RESUMES: what arrived is kept across a pause, a failure and a quit),
   `pause`, `delete` (the file and a partial download), `importModel(at:)` for a file the person has, and `changes()`.
3. Optional: `supportsToolSession` and `ask(_:tools:)`, a session in which the model calls
   the app's tools as it sees fit (`AskTools`: list, describe, sample, profile, a read-only
   query through `Session.preview`, propose, search and read the documentation). The app
   does not use it unless `AskConversationModel.usesToolSession` is set; it is built and
   tested, and stays for a runtime that proves it useful. (In that path only, the rows an
   answer shows are kept by running the statement once more: `AskTools.runForKeeping`.)

The one place the runtime is plugged in: `AskServices.forApp` (`Sources/DuckDB/Ask/AskPieces.swift`),
which today is `.none` (no Ask surface at all: the window is as it was) or, with
`--mock-assistant`, the stand-in.

Which model is offered and chosen is the app's (`ModelChoice`, `ModelSetupModel`,
`AskSettings.chosenModel` in the preferences): the most capable model whose tier the Mac
reaches and that needs at most three quarters of its memory, and never one below the 16 GB
tier (`ModelChoice.minimumTier`: the 8 GB tier's model was measured too weak). A smaller
Mac is told so plainly and offered nothing; the SQL editor and the terminal work as always.
The tiers are 8, 16, 32, 48 and 64 GB (`MemoryTier`; a Mac is of the tier at or below its
memory). The models for a larger Mac than the 16 GB tier's are listed only where they fit
(`ModelChoice.listed`), or where their file is: a Mac with 16 or 24 GB is shown the 9B and
the 4B and nothing it cannot run, a Mac from 32 GB up all four, the 9B among them.

### A turn, and what is kept

`AskTurn` (Codable): the question; `steps`, one per draft (its SQL, DuckDB's error, `isRepair`),
shown as one line only when there was more than one ("Tried 2 times: Referenced column
"amount" not found in FROM clause, fixed"); `blocks`: the `AskDataBlock` (the statement and
its rows), an `AskProposal`, or prose for an answer in words; `citations`; `state`
(`running`, `finished`, `cancelled`, `failed`, and `interrupted` for a turn that was running
when the app ended). Editing a question removes its turn and the later ones (their kept
rows too) and asks again. "Open in SQL Editor" is `DatabaseWindowModel.openInEditor`.
What looks like a credential is masked in everything that is kept or copied (`AskSQL.scrubbed`).

A statement the model wrote that begins with a bare `SELECT * FROM` runs, is shown and is kept in
DuckDB's FROM-first form (`AskSQL.idiomatic`, AskIdiom.swift: `SELECT * FROM t WHERE x LIMIT 5`
is `FROM t WHERE x LIMIT 5`), so that what is on screen is what ran. It is applied where the
model's statements come in and nowhere else: `AskTools.call` (run_query, propose_statement), the
step of a tool call, a draft of the pipeline and its run. One case only, found by DuckDB's
tokens (the first SELECT outside all parentheses, then `*`, then FROM; before it nothing,
DESCRIBE, SUMMARIZE, a WITH clause or CREATE TABLE/VIEW ... AS) and confirmed by its parser
(the same parse tree with and without `SELECT *`, one SELECT, the same kind of statement).
Left as written: any other select list (`* EXCLUDE`, `DISTINCT *`, `t.*`, `*, x`, `* LIKE`),
set operations, anything in parentheses, EXPLAIN, INSERT ... SELECT, COPY, a comment between
the words, what does not parse. The step keeps the model's text in `AskStep.written` (`nil`
when nothing was changed; `duckdb-ask --json` writes it beside `sql`). What a person types
in the SQL editor is never rewritten.

The conversation is part of the window's workspace (`PersistedTabs.ask`, a
`PersistedConversation`: turns, the files that were added, the draft, what waits in the queue), written and restored
with the tabs by the session store; a change of a turn's state is written at once. Rows are
not in it: `AskDataBlock.keptID` names a result in the engine's result store, kept under the
conversation's id (`ResultClientInfo.tabID`), and `restoreResults` takes them back when the
database opens (rows that are gone offer "Run Again"). The window's surface is
`WindowState.surface`; the chosen model is in the preferences. `--session-check` builds a
conversation with a repaired statement, quits or kills the process while a question is
being worked on, and verifies all of it.

### Several conversations: tabs

A window has one conversation or several, each a tab of the Ask surface
(`DatabaseWindowModel.conversations`, `selectedConversation`; `ask` is the one in front;
`Sources/Workbench/Ask/AskWindow.swift`). Each is an `AskConversationModel` of its own: its
turns and so its context, what it is about, its draft, its queue, its kept rows (under its
own id in the result store), its session. They behave as the query tabs do: ⌘T (File > New
Conversation, "+" in the strip, "New Conversation" under the input) makes one after the
selected one, ⌘W closes the one in front (the window, when it is the only one), ⌃⇥ and ⌃⇧⇥
go through them, ⌥⌘T brings back the one closed last (`closedConversations`, ten at most,
without rows: its results offer "Run Again"), a drag reorders, a double click renames. A
tab is called by its first question (`AskConversationModel.title`, cut at a word), "New
Conversation" before that. Closing a tab stops its turn (`retire`) and removes its kept rows.

On screen (`Sources/DuckDB/Ask/AskAreaViewController.swift`) it is the strip of the query
tabs (`QueryTabStripView`, told what its tabs are: `Kind.conversations`), with a spinner
while the tab's turn works or waits and a dot in the accent colour when an answer came
while another tab was in front (`hasUnseenAnswer`, until the tab is looked at). **With one
conversation there is no strip**: the surface is as it was before there were tabs. Every
conversation has its own `AskViewController`, made when its tab is first shown and kept, so
what is typed, the scroll place and the input's undo stay with their tab.

**One model, one line.** The helper runs with one slot (`-np 1`) and all windows share it.
Two turns sent at once would both be accepted, and the second would spend its time limit
(`agentSeconds`) waiting inside the helper while the first one's generations pushed its
prompt out of the helper's cache. So the turns of all conversations of the app stand in one
line (`AskTurnLine`, one per `AskServices`; `AskConversationModel.line`): a turn exists and
shows as working at once, waits for the database, then for the line ("Waiting for another
conversation to finish…" in its progress line, `isWaitingInLine`), and has the model until
it has ended. Cancel while it waits ends it at once and takes it out of the line; the line
is left when the turn ends and, whatever became of the conversation, when its task ends.
What is sent to a tab that waits is queued there like while any turn runs. `--ask` without
a window has no line.

Kept (`PersistedTabs`): one conversation is written as it always was (`ask`). With several,
`askTabs` has all of them in the order of their tabs, `askSelected` the one in front,
and `ask` is that one too (a build from before the tabs shows it; what such a build writes
back is one tab again). `askClosed` are the closed ones. A state without `askTabs` is one
tab. Which conversations there are, their order, the selection and every turn's state are
structure for the session store: written at once.

### Sent while it works: the queue

The input stays usable while a turn runs: Return queues the text, and a drop queues too. It
is ONE queue (`AskConversationModel.queue`, of `AskQueued`: a text, what was dropped, or
both), in the order things came; the logic is `Sources/Workbench/Ask/AskQueue.swift`. When
the running turn ends by itself (finished, failed, capped), everything that waits becomes
ONE next turn (`sendQueued`): the texts in order, one to a line, are its question and one
message to the model; what was dropped is what that turn is about (its `dropped`; the turn
is called by what was dropped, with the texts under it, and the texts are the question
asked about the files, wherever in the queue they stood). Each item can be removed until
then (`removeQueued`). Stop ends the running turn and sends nothing: the queue stays, held,
until the person sends it (Return in the empty input, or "Send" by the list) or removes it;
a question asked meanwhile is asked alone and leaves a held queue alone. The queue is kept
with the conversation (`PersistedConversation.queued`) and comes back held: nothing is sent
at launch. On screen it is `AskQueueView` (`Sources/DuckDB/Ask/AskQueueView.swift`), a row
of the stack over the input, ABOVE the progress line (`AskViewController.progressRow`:
the step, shown as going on, and Cancel), which stays directly over the input. The step is a
`WorkingLineView` (`Sources/AppViews`): three bars in the accent colour that rise and fall in
turn, and a soft band of a stronger colour that crosses the text; the text under it is never
weaker than at rest. It is CAAnimation on layers, there only while a turn runs, the row is
shown and the window can be seen; with Reduce Motion the bars stand still and nothing sweeps. `--ask` without a window never
queues: it waits for each turn before the next.

### Knowledge

- **The brief** (`SystemBrief.standard`): what the model is here for (never cut), a DuckDB
  dialect cheat-sheet, file formats, what changed in 2.0. It has a token budget (a sixth of
  the model's context, 300 to 1,500 tokens); sections that do not fit are left out from the
  end. (Its first section still describes the tool session's markers; the wording for the
  one-statement prompt is the runtime integrator's to settle with the model's template.)
- **The documentation pack**: one DuckDB file (`pack_info`, `passages(ord, id, title, section,
  topic, url, body)`, and DuckDB's full-text index over them), opened read-only on a private
  instance (`KnowledgePack`), searched with BM25 when the fts extension can be loaded without
  the network and by shared words in plain SQL otherwise. `scripts/build-knowledge-pack.sh
  <passages-dir> <out.duckdb>` builds it from `*.jsonl` files. **Not done**: the step that
  writes those files from the documentation's sources, the check of their licence (its
  notice goes into `pack_info.licence` and is shown with every passage), and bundling the
  pack and the fts extension (the engine links neither; without it the plain ranking
  answers). Until then the app has the sample pack only (`SamplePack`).

### The window

The window's modes stay Editor and Terminal (`ModeMachine`: who has the database file). The
editor's side has two surfaces, `WorkSurface.ask` and `.sql`, on the same instance
(`SurfaceContainerViewController`); the switch shows Ask | SQL | Terminal. A new window asks
when a model is ready and is the SQL editor when none is, with one quiet line that offers
the model for this Mac. The Ask surface: the turns, and one input ("Ask about your data";
Return or ⌘↩ sends, ⇧↩ a new line, Esc cancels). A turn shows the question, the SQL in the
editor's colours (in sight, foldable, with Copy and Open in SQL Editor), and the result in
the window's own grid with "Columns" (the Column Explorer in a popover); while it works, a
line with the step and Cancel. A dropped CSV, Parquet or JSON file or folder becomes
something to ask about (`AskSubject`). `QuestionTextSource` is the hook for a text source
other than the keyboard (voice, through a `VoiceInput` contract).

"Columns" under a result opens the Column Explorer of that result in a popover (`AskDataView.showStatistics`).
Its `StatisticsModel` computes only while it is told that it is on screen (`isActive`), so the result's view says
so for as long as the popover is open and takes it back when the popover closes, however it closes: a click
beside it, the answer going away (asked again, another conversation in front, the window closing), the surface
being hidden, or the result's rows being let go of (rows that are kept anew while it is open are what it shows next). What was being computed for a closed popover is
cancelled. A click on a card selects that column in the result's rows, and the column that is selected there is
the card that is marked. `--render-shots <dir> --ask --only columns` holds, on DuckDB itself, that the cards of
the result of an earlier step, of an answer's last result and of an earlier turn's results get their numbers,
and draws the open explorer.

`DuckDB --render-shots <dir> --ask --home <dir>` draws the scenes on DuckDB itself.

### One Open for files, folders and databases

There is one way in: File > Open… (⌘O), "Open…" on the start page of a conversation, Open
Recent, and whatever the Finder hands over (a double click, Open With, a drop on the Dock
icon, `open -a`) all end in `WorkbenchCoordinator.open(_:readOnly:)`. The panel is the
standard one, takes files and folders, several at once, and greys nothing out. What happens
is decided per item by what it IS (`Sources/Workbench/OpenDecision.swift`, Foundation only):

- `OpenedItem.kind(of:)` reads the first sixteen bytes. DuckDB's `DUCK` after the eight bytes
  of its checksum (`MainHeader::MAGIC_BYTES` at `MAGIC_BYTE_OFFSET`), or SQLite's header
  (which DuckDB is handed as before), is a database whatever the file is called; a text
  file called `.duckdb` is not one; an empty file with a database's name is one (DuckDB
  makes its database in it); `.sql` is a file of SQL; a folder is a folder.
- `OpenPlan` sorts a choice: databases open as databases (a window each, the one that is
  open comes forward, read-only and locked files as before), files of SQL are query tabs,
  and everything else goes TOGETHER to the conversation in front (the selected tab) of the
  window in front through `AskViewController.dropped`, the same call as a drop on it (so: the same first look, the
  same queue while a turn runs, the same archive route).
- `OpenPlan.askRoute` says where that goes when the window in front is not asking: a window
  that shows its SQL editor (or has no model) gets a query tab per item, `FROM '<path>'`
  for a file and `FROM glob('<folder>/*')` for a folder (the path as a string literal with
  its quotes doubled, a folder's pattern characters escaped: `OpenPlan.query`); a window in
  Terminal mode, or no database window at all, makes a new window take them.

Open Recent (`WorkbenchSettings.recentDatabases`, the key it always had) lists both kinds.
Nothing new is kept for a restart: a file handed to a conversation is a turn of it, a
database a window, and both come back as they always did (`--session-check open-build`,
then `open-verify`, goes through all of it off screen). "New Database File…" does not go
through the decision: the file does not exist yet.

**The files as views, for the SQL editor** (`Sources/Workbench/Ask/AskFileViews.swift`: a schema of views on the
files that are dropped, so that they can be seen in the query editor). Whatever way files
come to a conversation (a drop, Open…, the sample, the queue, a conversation that comes back with its window or from the
terminal, a path that a question names), the app makes a view of each in a database in memory that it attaches to the window's instance,
`ATTACH ':memory:' AS files (READ_WRITE)`: the sidebar lists `files` with its views by itself
(`onCatalogMayHaveChanged`), and `FROM files.penguins` works in every query tab. Not DuckDB's temporary catalog: 2.0.1
takes no schema there ("Cannot create non-temporary entry"), a temporary view is seen only by the connection that made
it (every query tab is another one), and the window's catalog leaves temporary objects out
(`Tests/DuckDBEngineTests/FileViewTests.swift` holds all three, and that the attached database works beside a database
that is open read-only). Nothing is written into the person's file; the database is gone with the instance, and kept
nowhere (`SessionState` lists it under `notCarried`). The name is `files_2` (and so on) while a database or a schema of
the person's is called `files`. A view is `FROM '<path>'` (quotes doubled, `[`, `*`, `?` of the path in brackets), its
name the file's as an identifier that needs no quotes (`ais-2025-06-30.csv.zst`: `ais_2025_06_30`; `_2` when taken), its
comment the path: by it a file that is given again finds its view. A folder is grouped as the Files block groups it: a
file alone is a view, a series is one view over its pattern (named after the folder when it holds nothing else). They
are made on a session of their own, five seconds a file and twenty a drop at most; one that cannot be made is left
out and nothing is said. A view stays when its file is taken off the conversation or the conversation is closed (a query
tab may be reading it).

The model is told the views' names and writes them itself; no statement is rewritten for showing. A file that has its
view is a table to it. The views stand in its list of tables
like any other (`files.penguins (view) -- <path>` with the columns; the digest's and the tools' own entry for the file is
left out then), and the Files block gives the statements that read the file with the view's name where it gave them
with the path, and says once which view the file is: "File <path>: Parquet, 4 KB (...). It is the view files.penguins."
then "Look at it with: FROM files.penguins LIMIT 5 ..." (`AskFileFacts.lines(views:)`; a folder's lines name the view
of each file and series). A file or folder that a question names gets its views the same way before the model is
asked, and is told in the same words (what "names" means is `AskFileFacts.paths`, unchanged: a word that begins with `/`
or `~`, quoted or not, and is there on disk; so a pattern with `*`, an `https://` or `s3://` address and a path with
nothing at it get no view; the paths in the app's own words about a drop are not looked at). A file without a view is
said by its path, word for word as before. A file the model finds on the disk itself becomes a view once a statement
of the model's has read it. Which files a statement read is taken from the scan operators of its profile, which every
result has (`ResultHandle.profile`), never from the statement's text (`AskFileViews.reads(in:)`): under "Filename(s)" a
scan of `read_csv`, `read_parquet`, `read_json` (and `FROM 'file'`) has what it was given, a path (with `~` as written),
a pattern as written (followed by ", ..." when it matched more than five files) or the paths of a list (cut short with
"..." after the fifth), and under "Total Files Read" how many files that were. The plan of a statement that has not
run (`EXPLAIN (FORMAT JSON)`) names no file; `EXPLAIN (ANALYZE, FORMAT JSON)` says the same as the profile and runs
the statement again. A pattern is one view over the pattern, a list a view for each file. There is no view where the
profile does not say every file (a list that was cut short; "Scanning Files 1/2": folders a filter passed over; a
pattern with more than `*` in it), for what is not a local file that is there (an address on the network is never
touched), for a file in a folder the conversation already has, beyond forty views, and where the plain read is not
known to be the read that was made: the view's columns must hold every column the statement took from the file
("Projections"), and a `read_csv` or `read_json` call from which nothing was taken by name gets none (a view that
fails this is dropped again). The model is told under that statement's result, once: "Note: <path> is now the view
files.ducks." (nothing it was told before changes; the working method is as it was), and from the next question on the
view is among its tables. The files are kept with the turn (`AskTurn.read`), so the views come back with the
conversation. Of the
views in the window's database a conversation is told its own files' only: what was dropped into it or named in one of
its questions (`AskConversationModel.ownFiles`, `AskTools.viewFiles`, `AskFileViews.only`); the views of another
conversation's files stay where they are, for the query tabs. The working method (`LlamaAgentPrompt.method`)
is unchanged. A turn waits for the views that are being made before it reads what there is, so the model is never told
of a view that is not there, and what it is told does not change within a turn. Under an error of a statement that
reads a view, the advice that gives the reader with options has the file's path (`AskFileViews.sources(namedIn:)`).
The model's statements are read-only in `files` as everywhere. `--ask` makes the views for `drop:<path>` and for a path in a question the same way.
`--render-shots <dir> --ask --only views` draws it.

The sidebar is the window's, whichever surface is up: while a window asks it is hidden as long as the catalog has
nothing (`SidebarVisibility`) and comes by itself with the first thing to show, which the attached database of the
views is. A database that is attached after the sidebar's first look stands there folded shut, so the first time
that database holds a view its row is opened, with its schema (`FileViewsReveal`, asked by the window with every
catalog; `SidebarViewController.show(_:current:opening:)`): the views are listed as they are made. Once for a
window: from then on the row is the person's, folded shut it stays shut whatever views come later, and the session
keeps both what is open and that this was done (`PersistedTabs.sidebarFilesOpened`), so a window comes back with
the rows as they were left. Opening the row selects nothing and takes no keyboard focus, and the list stands where
it stood unless nothing is selected and the row is out of sight. Tests: `FileViewsRevealTests`, and
`AskFileViewsTests` on DuckDB itself; the `views` scene holds it in the window, and that a row folded shut stays shut.

The start page of a conversation (`Sources/DuckDB/Ask/AskStartPage.swift`; a model is ready
and nothing has been asked: a new, empty conversation tab shows it too) is, from the top: the
heading; a rounded, dashed area that says where files go, with the page's one button in it,
Open… (large: the page's main action), and which lights up while something is dragged over
the window (the whole window takes the drop); the suggestions, which are the control of the
questions under an answer (`AskTheme.suggestionButton`, the one place both come from); and
what was opened recently as cards, four at most, a click opens one again through the same
route. What each recent path is, is found out off the main thread (`AskViewController.lookAtRecents`).
In a short window the page gives up its second row of cards, then the words under the
heading (`AskStartPageView.fit`), and scrolls when even that does not fit: nothing is cut
off. `--render-shots <dir> --ask --only start` draws it and holds that.

The first suggestion is the sample that comes with the app, when it does:
"Try it with the Palmer penguins" (`Workbench/Ask/AskSample.swift`). The two Parquet files
(`scripts/build-demo-data.sh`: pinned sources, CC0; `ThirdParty/palmerpenguins/NOTICE.md`,
bundled with the licences) are put into `Contents/Resources/Demo/penguins` by
`scripts/build-app.sh` and read where they are: `AskConversationModel.trySample` has them
looked into as dropped files are, and the turn's questions to go on with are the sample's
own. A build without the files (a development build) has no such line.

The list of models (`ModelsViewController`) is in two places: a sheet on a database window
(DuckDB > Models…, with a Done button) and the Ask tab of the Settings window (without one,
and scrolling when it is taller than the tab allows). Both show the one `ModelSetupModel`
of the process, so a download started in one is seen in the other.

Not built: menu commands and ⌘1/⌘2/⌘3 for the three segments, voice. Charts: the next section.

## Charts

A chart is described in Vega-Lite's JSON grammar and drawn by the app itself: no JavaScript,
no web view, no Swift Charts. Two targets.

`VegaLite` (portable, Foundation only): `VegaLiteSpec(json:)` reads the part of the grammar
that is drawn (one view or `layer`; the marks bar, line, area, point, circle, square, rect,
rule, tick, text; the channels x, y, x2, y2, color, size, shape, opacity, order, tooltip,
detail, text; aggregate, bin, timeUnit, sort, stack, scale, axis, legend, title, width and
height) and reports everything else by name with what to write instead (`SpecError`: all
problems of a spec at once, each with its path). A spec cannot name a file or an address:
its rows are inline or a result's. `Chart.compile(spec:data:options:)` checks the fields
against the columns and makes a `Scene`: marks and items as in Vega's scenegraph, plain
values, every position worked out, each mark item with the row it shows. The steps follow
Vega-Lite's compiler and Vega's runtime without their machinery; the algorithms that decide
what a chart looks like (ticks, nice domains, number and date formats, band steps, bins,
stacking, label overlap, axis and legend layout, curve interpolation, colour schemes) are
ported from Vega 6.4.0, Vega-Lite 6.5.0 and d3 (`Sources/VegaLite/Ported` and the headers of
the other files; `ThirdParty/vega/VERSIONS.txt`). Text is measured through `TextMeasurer`.
What is computed over the rows is a `TransformPlan` carried out by a `ChartTransformer`: in
memory today (`InMemoryTransformer`, at most `ChartOptions.maxRows` rows, 5000); the plan is
the seam for a transformer that asks DuckDB instead. `ChartChooser` picks a chart for a
result from its columns, with no model. `SceneHitTester` finds the item under a point (and
the items in a rectangle, for a later brush); `SceneSVG` writes a scene as SVG.

`ChartViews` (AppKit): `SceneRenderer` draws a scene with Core Graphics, `ChartView` compiles
for its size and appearance (the system's colours for axes and text), reads out the mark
under the pointer and describes itself to VoiceOver (`AXChartDescriptor`); `ChartExport`
makes PNG and PDF.

In Ask, a result table has a "Chart" switch (`AskChartBox`, `AskCharts`): the chooser's chart
of the kept rows above the table. The spec and whether it is shown are kept with the
result's block (`AskDataBlock.chart`, text, optional) and come back with the conversation.
Of several numbers beside a category or a date the chooser draws the one the question names,
else the one the statement orders by, else the last column when it is a number and no key by
its name (`AskCharts.preferred`, `ChartChooser.choose(…preferring:)`).

The model draws a chart when the person asks for one, with the tool `plot` (`AskTools.plot`):
a statement and a chart as a Vega-Lite spec WITHOUT data; the app supplies the statement's
rows. The statement is `run_query`'s in every respect: it goes through `AskTools.query` (the
gate, the read-only run, the row cap, the time limit, the look and split-read guards), and one
that would change something is shown with "Run This" and not run. The spec is made ready to
keep (`AskCharts.prepared`: a `data` member and `$schema` go, the width is the container's, a
height is given where the y axis has no categories) and compiled against the result's rows
with the estimated text widths (`AskCharts.scene`). What is wrong with it goes back as the
tool's error in the reader's words (`SpecError.description`) with the result's columns, and
the model repairs it as it repairs a statement after DuckDB's error; such a call is a failed
step. Without a spec, or with "auto", the chooser decides. A result that was cut at the row
limit of the settings, or has more rows than `AskCharts.maxRows`, is not drawn: the model is
told to aggregate, bin or limit in SQL, with one example, and the turn goes on. On success the
model reads the rows as after `run_query` and the chart in one line (`AskCharts.line`).

In the conversation a call of `plot` is a query step with `AskStep.chart` (the chart as it was
asked for; a later turn replays the call with it). Its result is shown as the chart wherever
the answer names it (`AskConversationModel.place`: style `chart`), and at the end of an answer
that names none; the rows are behind the "Chart" switch, which shows them in the chart's
place. `{{result:r3|chart}}` (`AnswerMarkup.ResultStyle.chart`) draws a result of `run_query`
with the chooser's chart, picked once the turn has ended; where there is none the result is
its table. All of it is in `AskDataBlock` and comes back with the conversation, in any tab; a
state written before loads as it was (the new members are optional, the new style only
appears in new blocks).

For a runtime that holds tool calls to a grammar, `ToolParameter.schema` carries the JSON
Schema of an argument that is not plain text; `LlamaChat` passes it to the helper in the
tool's parameters, and an argument that comes back as an object reaches the app as that
object's JSON text (`LlamaAgentPrompt.arguments`). The chart's schema says "an object" and no
more (`AskCharts.schema`). Holding `mark` and a channel's `type` to the ones that are drawn
was built and taken out: the helper's grammar wants the named members of an object in one
order (the schema's, sent sorted by name, so `encoding` before `mark`), and Qwen3.5 9B, which
writes `mark` first, could then not write `encoding` at all and wrote `"encoding.x"` instead,
in three requests of three. The spec is checked when it is read. The third chart of a turn
that cannot be drawn is replaced by the chooser's, when it has one, and the model is told so:
a person who asked for a chart gets one. The working method has one paragraph on when to plot
(only when a chart, plot or graph is asked for, or one is named) with one example.

Where the chart meets the other things that happen to a model's statement and answer. The
statement of `plot` is the model's like `run_query`'s: a bare `SELECT * FROM` runs, is shown
and is kept FROM-first, and the step keeps what was `written` (`AskSQL.idiomatic`). A table
the model types out of the rows it plotted gives way like any typed table of a result
(`AskResults.withTablesForTypedRows`), and what stands at its place is placed like every
result: the chart, once, where the answer cites the result, else where the table was typed;
the line `plot` puts under the rows for the model ("Drawn as chart r3: ...") is none of the
rows (`AskTools.isChartLine`). A typed table with no result behind it stays the model's own
table beside the chart. The bar in `{{result:r3|chart}}` divides nothing: such a marker is
no row of a table above it (`TypedTables.parts`), counts as the result being cited once it
is whole, and is not held back as a table's next line while it arrives. A result that took
a typed table's place is a table with the "Chart" switch like any other. Tests:
`AskChartsAndTablesTests`; pictures: `--render-shots <dir> --ask --only merged`.

`duckdb-ask` prints a chart as its line ("chart r3: bar, x = region, y = revenue, 12 marks")
and writes the spec, the mark, what is on the channels, the rows and whether it compiles into
`--json`.

Tests: the ports against values of the JavaScript originals (`Tests/VegaLiteTests/Fixtures`,
`scripts/chart-fixtures.sh`); `VegaLiteReferenceTests` runs the real Vega-Lite and Vega in the
system's JavaScriptCore over a corpus of specs and compares the scenes mark by mark (the
bundles are fetched into `build/vega-ref` and are in no product: `ShippedTargetsTests`).
`chart-tool` writes a spec as PNG, SVG or PDF from the command line.

Not built: facets, box plots, arcs, transforms beyond the encoding's, selections; charts in
the SQL editor; click on a mark; charts of more rows than the cap (a statement the model
plots is cut at the row limit of the settings like any other, 1,000 by default, so that is
the most a plotted chart is drawn from).

## Runs that change nothing

A language model that explores before it answers (which files are there, what is in them,
which tables, what a query gives) runs its statements with
`Session.run(sql, options: .readOnly, onProgress:)` (`runReadOnly` for short). It is a run
like any other: to the end, with progress, interruptible, its result in the result store
and kept like any result; on the session's own connection, so that attached databases,
temporary tables, variables and settings are there. Two things keep it from changing
anything, and neither would do alone:

1. **DuckDB**: the statement runs inside `BEGIN TRANSACTION READ ONLY`, rolled back
   afterwards whatever happened. Measured with 2.0.1, DuckDB refuses there ("Cannot write to
   database ... transaction is launched in read-only mode"): INSERT, UPDATE, DELETE, CREATE,
   DROP and ALTER in the database and in attached ones, and a sequence that would move
   (`nextval`), also inside a CTE (`WITH x AS (INSERT ... RETURNING ...)`), a subquery, a
   view or a macro. Writes to temporary tables get through, and are undone by the rollback.
2. **The engine, before DuckDB sees the statement**, for what such a transaction lets
   through and no rollback undoes: `COPY ... TO` and `EXPORT` (files), `ATTACH`, `DETACH`,
   `USE`, `SET`, `RESET`, `SET VARIABLE`, `INSTALL`, `LOAD`, `PREPARE`, `CHECKPOINT`, `CALL`,
   PRAGMAs that switch something, `CREATE SECRET`, `EXPLAIN ANALYZE` of any of these, table
   functions with effects (`enable_logging()`), `setseed`. Only what the parser calls a query
   is run (SELECT, FROM, WITH, VALUES, TABLE, DESCRIBE, SHOW, SUMMARIZE, PIVOT with its
   values listed: without `IN (...)` DuckDB makes several statements of it, one of which
   creates a type), `EXPLAIN [ANALYZE]` of one, and the PRAGMAs known to read (`LocalSession.readingPragmas`); within
   it no CTE that writes, and, by what the database says about its functions (the rules of
   live querying, `PreviewRules`), no function with side effects, no table function that is
   not known to only read, no view or macro of the user's that reaches one. Unlike a
   preview, remote files and locations that are computed are fine: reading is allowed.

A refusal is an `SQLError` with `isReadOnlyRefusal` (type "Read-only" for the engine's,
"TransactionContext" for DuckDB's) and a message that says what to do instead. A session
inside a transaction of the user's is refused as well (no transaction within a
transaction). Afterwards the session is as it was: no open transaction (the rollback is
asked for again when an interrupt got in its way), no changed setting, `stateRevision`
unmoved. `read_text` and `read_blob` make one value of a whole file: a local file larger than
`RunOptions.maxTextFileBytes` (8 MiB) fails the statement before it is read, with
`SQLError.cause == .fileTooLargeToRead(path:size:limit:)`, which is not a refusal of a
write (`isReadOnlyRefusal` is false). Whether a statement reads content at all is DuckDB's
own answer: the engine asks for the plan (`EXPLAIN (FORMAT JSON)`, nothing runs) and looks
at the columns each `READ_TEXT` / `READ_BLOB` scan reads after the optimizer dropped the
unused ones, so `count(*)`, `SELECT filename, size` and `* EXCLUDE (content)` pass and
`SELECT *` or `WHERE content LIKE ...` do not (for those the engine asks `read_blob` for
the sizes first, which reads nothing: 600 MB in under a millisecond). The locations
are looked for in the statement and in the views and macros of the user's that it names
(`PreviewRules.definitions`), and a location that is computed (`getvariable('f')`, `'a' ||
'b'`) is asked about like one written out. It fails closed: content read from a location
whose files cannot be asked about beforehand (the parameter of a table macro: `FROM
slurp('x')` over `read_text(p)`) is refused with `.fileSizeUnknown(location:)` and a
message that asks for a string or a pattern, and a plan with no scan the engine knows
counts as reading content. (A column of the query as the location, `FROM t,
read_text(t.path)`, is refused by DuckDB 2.0.1 itself.) A statement that is wrong gets its
own error, not one about files. With `maxTextFileBytes: nil` none of this applies.

What is NOT closed, and cannot be with the public API: a scalar function of an extension
that writes somewhere and is not marked as having side effects in `duckdb_functions()`
(none is known in core); DuckDB installing or loading a known extension that a query needs
(a decision, as for previews; `extensionChanges()` reports it); requests to
remote servers that a read makes; and the result store, where the rows go. A name in the
statement that is also the name of a view or macro of the user's that moves a sequence is
refused although it may be a column (the rules look at names, not at what they resolve to).

Tests (`RunsThatChangeNothing`): `duckDBItselfRefusesWritesToTheDatabase` (with the engine's
look switched off; it also fails when DuckDB starts refusing `COPY ... TO`, so that the list
above can shrink), `theEngineRefusesWhatDuckDBWouldLetThrough`, `queriesRunAsAlways`,
`aResultOfAReadOnlyRunIsKeptLikeAnyOther`, `theSessionIsAsItWasAfterSuccessFailureAndInterrupt`,
`aWholeFileIsOnlyReadUpToACap`.

**Looking at the file system.** In SQL: `glob('~/data/**')` gives names; `SELECT filename,
size, last_modified FROM read_blob('~/data/*')` gives files with sizes and times without
reading them. Neither shows directories, so `Instance.listDirectory(path, limit:, timeBudget:)`
lists one directory with `opendir` and `stat` (name, size, modified, isDirectory, hidden; not
recursive; at most 1,000 entries and one second unless said otherwise, `isComplete` tells),
and `Instance.peek(path, maxBytes:)` gives the first 64 KiB of a file as text (UTF-8 cut at
a whole character, else Latin-1; `isText` false for a file with NUL bytes). A leading `~` is
the home directory DuckDB has in that instance (`Instance.expandingHome`): `home_directory`
when the instance was opened with it, else the home of the user the app runs as, the same
place SQL's `~` goes. Both work off the caller's thread and open no database. The first
look into Desktop, Documents or Downloads makes macOS ask the user. Tests:
`LookingAtFilesWithoutReadingThem`.

## Full-text search

DuckDB's fts extension (`PRAGMA create_fts_index`, `match_bm25`, `stem`) is part of the
engine, linked statically like httpfs and never downloaded: the app searches a
documentation pack (a DuckDB file with its index) with it. DuckDB's static archive
(`duckdb-static-libs-osx-*.tar.gz`) has `core_functions`, `autocomplete`, `icu`, `json`,
`parquet`, `tpch` and `tpcds`, and no fts; nor is fts in the DuckDB source tree. So
`scripts/build-fts.sh` (called by `scripts/fetch-duckdb.sh`, once per DuckDB version, about
two minutes) builds it with DuckDB's own build system from `github.com/duckdb/duckdb-fts`
at the commit the DuckDB sources name for it (`.github/config/extensions/fts.cmake`), with
the patches they carry for it (`.github/patches/extensions/fts`), for arm64 and x86_64;
inputs and checksums are in `build/engine/fts-source.json`. The Snowball stemmers come with
duckdb-fts; json, which fts needs, is linked already. Measured on the release executable
(arm64, dead-stripped): 1.3 MB more (76.8 MB against 75.5 MB); the static library is 3.7 MB
for both architectures. `DuckDB --engine-check` lists fts among the built-ins and runs a
search; `scripts/build-app.sh` fails without either.

How a pack is searched: `SELECT ... FROM (SELECT *, fts_main_<table>.match_bm25(<id>,
'words') AS score FROM <table>) WHERE score IS NOT NULL ORDER BY score DESC`. It runs in a
read-only run and on a file opened read-only. The index's macros name their tables by
schema only (`fts_main_docs.terms`): from a session whose current database is another one,
`pack.fts_main_docs.match_bm25(...)` fails ("schema fts_main_docs does not exist"). So open
the pack as an instance of its own, or give the searching session `USE pack`. Tests:
`FullTextSearch`.

## Public interfaces only

The engine uses DuckDB through what DuckDB publishes: the stable C API (`duckdb.h`), SQL, and
documented settings. Nothing is compiled against DuckDB's internal C++ headers, and no struct
of DuckDB's is looked into. (httpfs and fts are DuckDB's own extensions, built from their own
sources by DuckDB's build system: that is building DuckDB's code as intended, not reaching into it.)
Where behaviour depends on something that is published but not promised, it sits behind one
function with a test that fails when DuckDB changes it:

| What | Where | Test that notices |
| --- | --- | --- |
| The v2 C API (`duckdb_v2.h`, marked unstable in 2.0): `environment_create`, `instance_create_with_options`, `connection_create`, `tokenize_sql`, `token_iterator_next`, `parse_sql`, `statement_iterator_next`, `sql_statement_get_type`, `error_info_get_text` and their destroy functions. Used for tokens and for a statement's kind without binding, nothing else | `Local/LocalSyntax.swift` | the build (a changed signature does not compile); `Syntax`, `SyntaxErrorsHaveAPlace` |
| The fields of an error under `errors_as_json` (`exception_type`, `exception_message`, `position`, `location`, `error_subtype`, `name`, `candidates`, `errno`) and the names of error types, from which `SQLError.kind` follows | `SQLErrorParser` in `Local/LocalSyntax.swift` | `errorsSayWhereInTheCallersText`, `SyntaxErrorsHaveAPlace`, `WhatAnErrorSays` |
| Wording of messages about files (`No files found that match the pattern "x"`, for a pattern and for one name alike; `Cannot open file "x": No such file or directory` / `Permission denied`; `Cannot open database "x" in read-only mode: database does not exist`) and of what DuckDB offers (`Candidate bindings: "a", "b"`, `Candidate tables:`, `Did you mean "x"?`, `Candidate functions:` with one signature to a line) | `SQLErrorParser.cause`, `SQLErrorParser.candidates` | `filesThatAreNotThereAndFilesThatMayNotBeRead`, `aNameThatDoesNotResolveComesWithCandidatesAndItsLine` |
| Wording of messages: an interrupt ("INTERRUPT Error" / type "Interrupt"), a missing extension ("INSTALL <name>"), a lock held by another process ("Could not set lock", "read-only mode"), an aborted transaction ("aborted") | `SQLErrorParser`, `LocalInstance.attachStore`, `LocalEngine.open` | `progressIsReportedAndAnInterruptEndsTheStatement`, `aMissingExtensionIsNamedAndNotDownloaded`, the kill test of the result store, `anErrorWhileRunningAndAnInterruptDoEndIt` |
| The text of an operator's description in a profile ("{Key=Value, ...}") and the names of profiling metrics | `ProfileText` and `NativeConnection.profile` in `Local/Native.swift` | `TheOperatorsOfAStatement`, `TheTextOfAnOperatorsDescription` |
| The names of the operators DuckDB puts around a statement in a profile (`QUERY`, `EXECUTE`, `CREATE_TABLE_AS`, `RESULT_COLLECTOR`, a `LIMIT` on top of a preview) and the shape of `EXPLAIN (FORMAT JSON)` (`name`, `children`, `extra_info`, "Estimated Cardinality") | `LocalSession.userPlan`, `LocalSession.explain` | `everyResultHasItsOwnAlsoPreviewsAndParts`, `thePlanWithoutRunning` |
| Columns of system functions: `duckdb_extensions()`, `duckdb_databases()`, `duckdb_schemas()`, `duckdb_tables()`, `duckdb_views()`, `duckdb_columns()`, `duckdb_functions()`, `duckdb_external_file_cache()`, `pragma_storage_info()`, `sql_auto_complete()`, the result of `UPDATE EXTENSIONS` | the SQL in `Local/` | `TheCatalog`, `TheExtensions`, `Suggestions`, `HTTPS`, `ManyResultsAtOnce` |
| Results that are read as they are produced: one chunk at a time in the statement's order, except with `preserve_insertion_order` off, when even ORDER BY results arrive out of order (the engine switches it on for the time of a query); appended chunks keep their order and are numbered from 0 (`rowid`); the appender casts between equal types of two instances (ENUMs) | `Local/NativeStream.swift`, `LocalSession.toStore` | `anOrderedResultStaysOrderedWhateverTheSessionHasSet`, `everyTypePagesAndSorts`, `aQueryEndsInAResultThatIsPaged` |
| `json_serialize_sql`: the shape of its tree (`type`, `class`, `select_list`, `from_table`, `cte_map`, `children`, `modifiers`, ...), `query_location` and `query_location_length` in bytes and which nodes have them, and that it serialises queries only | `LocalSyntax.tree(of:)` in `Local/LocalSyntax.swift`, `Contract/SyntaxTree.swift` | `TheParseTree` |
| The autocomplete extension's functions: `sql_tokenize` (columns `start` in bytes, `token_type`, `word`, and the names of its token types), `sql_auto_complete` (`suggestion_type` words, `suggestion_start` in bytes), `duckdb_format_sql` and its config keys `keyword_case`, `indent_size`, `inline_threshold` | `Local/LocalSyntax.swift` (`semanticTokens`, `context`, `format`, and the stand-in for the v2 tokenizer) | `TheCursorsPlace`, `FormattingSQL`, `SyntaxByEitherWay` |
| `duckdb_secrets()` and `duckdb_secret_types()` (their columns), the options of each secret type by name (`KEY_ID`, `SECRET`, `BEARER_TOKEN`, `EXTRA_HTTP_HEADERS`, `TOKEN`, `ACCOUNT_ID`, `CONNECTION_STRING`), that an option of CREATE SECRET may be an expression, and that SET VARIABLE takes a bound parameter | `Local/LocalSecrets.swift` | `Secrets` |
| What `duckdb_functions()` says: `function_type`, `has_side_effects`, `macro_definition`, `internal`; `duckdb_views().sql`; the names of the table functions that only read | `Local/PreviewRules.swift` | `whatTheDatabaseKnowsAboutFunctionsViewsAndMacros`, `checkingAsksNobody` |
| What a session's state is read from: `duckdb_databases()` (path, type, readonly, encrypted, options), `duckdb_settings()`, `duckdb_variables()`, `duckdb_prepared_statements()` (and the name DuckDB gives statements prepared through the C API, `duckdb_prepare_internal...`), `duckdb_secrets().persistent`; which settings refuse to be set while a database runs; that a file called `memory.duckdb` is a database called `memory`; that the command line client exits at the first failing statement of its init file unless `.bail off` | `Local/LocalSessionState.swift`, `Contract/SessionState.swift` | `TheStateOfASession` (`settingsCanBeReplayed`, `theCommandLineClientTakesItOver`, `aScratchDatabaseIsAFileCalledMemory`) |
| Storage behaviour: `CREATE TABLE AS` keeps the order of its query and numbers rows from 0 (`rowid`) (sorted views of a result); a checkpoint frees the blocks of dropped tables; blocks are 256 KiB | `Local/LocalResults.swift`, `LocalInstance.dropStoreTable`, `storeTableBytes` | `aQueryEndsInAResultThatIsPaged`, `SortedResults`, `sizesAreKnownAndTheStoreGivesSpaceBack` |
| What a read-only transaction refuses and what it lets through (above), and its words ("read-only mode", type "TransactionContext") | `Local/LocalExploring.swift` | `duckDBItselfRefusesWritesToTheDatabase` |
| `read_blob` gives `filename`, `size` and `last_modified` without reading content; a plan names the scans `READ_TEXT` / `READ_BLOB` ("Function") and lists the columns each reads ("Projections": a list, one name, or empty) | `LocalSession.fileOverCap`, `readsWholeFiles` | `aWholeFileIsOnlyReadUpToACap` |
| Settings that are listed by `duckdb_settings()` with a description: `default_transaction_invalidation_policy`, `profiling_coverage`, `external_file_cache_spill`, `max_temp_directory_size`, `enable_external_file_cache` | `LocalInstance.init`, `LocalSession.init` | `InsideTheUsersTransaction`, `TemporaryFiles` |

DuckDB has the same information as the v2 calls in SQL, and that route is wired in:
`DuckDBSyntax.makeUsingSQLFunctions()` gives tokens from `sql_tokenize()` and the parser's
verdict from preparing the statement in an empty database (the kind of a statement from
its first words). `SyntaxByEitherWay` holds the two to the same tokens, statements, errors
and kinds on a corpus. If a DuckDB release changes the v2 calls, colouring and statement
splitting move to the stand-in by changing `DuckDBSyntax.make()`.

## Wanted from DuckDB

While a statement runs, the public API gives one number (`duckdb_query_progress`). The
operator tree with times and row counts is there only afterwards (`duckdb_get_profiling_info`;
asked while a statement runs it hands out a snapshot that it then keeps for good, and the v2
`connection_get_query_metrics` refuses). A research prototype against DuckDB's internals
showed that the engine has what a live view needs; it is not used, because it is not public.
For a live picture of a running statement, a public API would need:

1. **The pipelines of the running statement**: for each a stable number, the operators from
   source to sink (name, and the short description the profiler has: table, join type,
   condition), the pipelines it depends on, and its state (waiting, running, finished).
   The executor has all of it (`Executor::pipelines`, `Pipeline::GetOperators`, the
   dependencies of each pipeline).
2. **Progress per pipeline**: rows done and rows expected of its source, which is what the
   overall number is added up from (`Pipeline::GetDetailedProgress`). In the prototype this
   moved steadily for a scan-and-join pipeline (20%, 42%, 64%, 85%) while the overall number
   stood at 0.1%.
3. **A snapshot of the operator metrics while running**, safe from another thread: rows
   produced and time per operator so far. The profiler has a lock and a hook for exactly this
   (`QueryProfiler::GetRootUnderLock`), but worker threads hand their counters over only when
   a pipeline task ends, so a long pipeline shows nothing until it is done; a periodic flush
   (per chunk batch) would make the tree move.
4. **A way to tell which operator of the finished profile a pipeline's operator is**, so that
   the live graph and the timed tree are one picture.
5. Callable **from another thread than the one that runs the statement**, at any time, with a
   defined answer when no statement is running: the read in the prototype was only safe from
   the thread driving `duckdb_pending_execute_task`, between two calls.

In C terms: `duckdb_query_pipelines(connection) -> list of {id, state, depends_on[],
operators[] of {name, info, profile_node}, rows_done, rows_total}`, and
`duckdb_get_profiling_info` that may be called while a statement runs and returns a fresh,
owned snapshot each time. `PipelineProgress` in the contract is shaped after that.

Smaller things the app works around or goes without:

- **An interrupt inside a chunk.** DuckDB looks for an interrupt between chunks of 2,048
  rows. One chunk of expensive values runs to its end whatever the budget of a preview says.
- **Ordered results when read as they are produced.** With `preserve_insertion_order` off, a
  result fetched through `duckdb_pending_prepared_streaming` is out of order even with ORDER
  BY (2,995,904 of 3,000,000 rows out of place; the materialised result is in order).
- **Side effects of table functions.** `duckdb_functions()` says `has_side_effects` for scalar
  functions only; for table functions (`enable_logging`, `truncate_duckdb_logs`, `checkpoint`)
  the app keeps a list of the ones that only read.
- **A way to prepare a statement without touching the network**, or to ask what it would
  read. Binding `read_csv('https://...')` makes a request; the app decides from the text.
- **The place of the cursor in unfinished SQL.** The autocomplete extension (statically
  linked) registers four functions in 2.0.1: `sql_auto_complete(sql, ...)`,
  `sql_tokenize(sql)`, `duckdb_format_sql(sql [, config])` and `check_peg_parser(sql)` (which in
  this build returned no rows and no error for any text tried, wrong or right; its source
  says it raises an error naming the token the grammar stopped at). `sql_tokenize` gives, for finished and unfinished
  text, each token with the role the grammar gives it (KEYWORD, COLUMN_NAME, TABLE_NAME,
  SCHEMA_NAME, CATALOG_NAME, SCALAR_FUNCTION, TABLE_FUNCTION, PRAGMA_FUNCTION, TYPE_NAME,
  SETTING_NAME, IDENTIFIER, the literals, OPERATOR, COMMENT, TERMINATOR); where the text does
  not fit the grammar, names fall back to IDENTIFIER (a function's name in an unfinished
  call, most of the time). `sql_auto_complete` shows the grammar's expectation at the end
  of the text only through the KINDS of its suggestions (column, table, scalar_function,
  table_function, type, setting, pragma_function, schema, catalog, file_name, directory,
  keyword) and where the word begins. From that the app can tell "an expression", "a
  table", "a type", "a setting", "a file", "only keywords"; it cannot tell a select list
  from WHERE or from a function's argument, nor which argument, nor what a name before a
  dot refers to (`select c.| from customers c` gave keywords). `SQLSyntax.context` takes
  what DuckDB says and works out clause, call and argument from the grammar's tokens. What
  would make that DuckDB's own answer: **one table function, say
  `sql_parse_context(sql, position)`, returning the path of grammar rules open at the
  position** (statement kind, clause, the enclosing call with its name and argument index,
  the qualifier before a dot with what it resolves to, the expected rule names), and
  **`sql_tokenize` keeping roles in unfinished text** (the matcher has them when it
  suggests).
- **Places for every node of the parse tree.** `json_serialize_sql` gives start and length
  for expressions and for the tables of FROM; a start without a length for operators written
  between operands; nothing for a SELECT as a whole, a set operation, the entries of WITH,
  ORDER BY and LIMIT, and aliases (the app works those out from children and tokens:
  `SyntaxNode.isRangeExact`). It serialises queries only: INSERT, UPDATE, CREATE and the
  rest have no tree. A tree for every statement, with start and length on every node and on
  aliases, would let the editor read all structure from DuckDB.
- **The formatter while typing.** `duckdb_format_sql` is used as it is (`SQLSyntax.format`).
  Typing six statements token by token (172 prefixes) never changed a line above the one
  being typed, which is what an editor needs most. What it does that an editor has to live
  with or that could be better upstream, as input → output (→ what one would expect):

  | Input | Output | Expected |
  | --- | --- | --- |
  | `select a,b /* two */, c from t` | `SELECT a, b /* two */` / `,` / `    c` | the comma stays behind the comment's item |
  | `select a` / `-- own line` / `from t` | `SELECT a -- own line` / `FROM t` | a comment on a line of its own stays on one |
  | `select a, -- first` / ` b, -- second` / ` c from t` | `SELECT a, -- first` / `b,` / `    -- second` / `c` / `FROM t` | one item to a line, each with its comment |
  | `select replace(name, 'x', 'y')` | `SELECT REPLACE (name, 'x', 'y')` | a function that is also a keyword keeps its case and has no space |
  | `select file from glob('*.csv')` | `SELECT file` / `FROM GLOB ('*.csv')` | the same for a table function: `glob(` (GLOB is also an operator's keyword). Still valid SQL, and the engine's own look at calls sees through the space; a reader does not expect it |
  | `... from t window w as (order by c)` | `FROM` / `    t window w AS (` | `WINDOW` as a clause of its own |
  | `copy t to 'x.csv' (header)` | `COPY t to 'x.csv'(header)` | `TO` in upper case, a space before the options |
  | `select #1, @v, -a` | `SELECT # 1, @ v, - a` | no space after a prefix operator (still valid, but not how it is written) |
  | `select {'a': 1}` | `SELECT { 'a': 1 }` | as written |
  | `select {'a': 1` (unfinished) | `SELECT` / `    {` / `            'a': 1` | on one line until it is long |
  | `select count(*) from t group` | `SELECT count(*)` / `FROM t GROUP` | a half-typed clause stays where it was typed (it jumps to its own line when `by` arrives) |
  | `SELECT a` / `FROM t` / `WHERE x = 1` / `  AND` | `WHERE x = 1 AND` | an `AND` on its own line stays there (it comes back down when the chain gets long) |
  | `select a from (select b from u)` | `FROM (` / `        SELECT b` | one level of indentation for a subquery, not two |
  | `with c as (select 1 as x) select ...` | `WITH c AS (` / `        SELECT 1 AS x` / `    )` | the closing parenthesis under `WITH` |
  | `select case when a = 1 then 'one' ... end` | `SELECT CASE` / `           WHEN ...` (11 spaces) | indentation in steps of the indent size |
  | `select 1;;` | `SELECT 1;` / `;` | the empty statement left alone |
  | `select 0x1F` | `SELECT 0 x1F` | a hexadecimal number is one token: this changes the statement (`SQLSyntax.format` notices that the tokens differ and leaves such a statement as it was) |
  | `select 10%3` | `SELECT 10 % 3` here, but `10%` at the end of unfinished text becomes `10 %` | as written until the operand is there |
  | `select count(*) filter (where a)` | `filter` stays in lower case | `FILTER` is a keyword there |
  | `select a, , b` | a line of four spaces for the empty item | nothing for an empty item |
  | `select 'open   ` (unfinished, spaces at the end) | the spaces at the end are dropped, inside the string or comment | text inside an unterminated string or comment is not touched |

  The options are `keyword_case` (upper, lower, preserve), `indent_size` and
  `inline_threshold` (how long a clause may be and stay on one line).
- **Which parameters of a table function are given by name.** `duckdb_functions()` lists
  them behind the positional ones in one list (`read_csv`: `path, filename, ..., header, ...`)
  without saying where they begin; the app tells them apart by comparing the ways of calling
  one function (`Catalog.functions(named:)`).
- **`sql_tokenize` on PARTITION BY.** In `over (partition by k order by t)` the word
  `partition` comes as an identifier, while `order` and `by` are keywords.
- **A connection, or a statement, that cannot change anything.** `BEGIN TRANSACTION READ
  ONLY` stops writes to databases, but `COPY ... TO`, `EXPORT`, `ATTACH`, `SET`, `LOAD`,
  `INSTALL`, `CALL` and table functions with effects run inside it; the app refuses those by
  the statement's kind and a list of functions ("Runs that change nothing"). A flag on a
  prepared statement ("this statement changes nothing outside its result") or a setting of a
  connection that refuses everything else would make it DuckDB's own answer.
- **A listing of a directory.** `glob` gives names of files; `read_blob` adds size and time;
  neither shows directories.
- **fts from another database.** The macros of an fts index name their tables without the
  database (`fts_main_docs.terms`), so an index in an attached database is only usable
  after `USE`.
- **A check for newer extensions that installs nothing.** `UPDATE EXTENSIONS` is the only
  way to find out, and it updates.
- **The state of a session, readable and writable.** The app reads attached databases,
  settings and variables from system functions and replays them as SQL (into its engine
  after a restart, into the command line client when a window switches to the terminal).
  What cannot be read back: temporary secrets (rightly), the key of an encrypted database.
  The other direction does not exist at all: the command line client has no command that
  writes its attachments and settings out, and no hook that runs when it quits (`.help` of
  2.0.1 was searched: `.dump` and `.schema` write table contents and definitions, nothing
  writes the session), so what was attached or set in the terminal is not known to the
  window when it switches back. A `.save_session FILE` (or an `-on-exit` command) would do.

## Leaving the process

exit() takes DuckDB's global state apart under whatever threads are still inside it, so
the engine brings itself to a halt first (`ExitGuard` in `Local/LocalEngine.swift`): a
handler at exit interrupts what runs and holds every queue of every instance; nothing is
closed or freed. Three things make that hold from the first millisecond of a process:

- **Work that is on no queue is known to the handler.** Opening an instance (the database,
  the result store, nine connections: about 100 ms on a global queue), making a session,
  the first syntax object, a throw-away database, and every close run inside
  `ExitGuard.during` (or between `begin` and `end`). The handler waits for such work (three
  seconds at most) and none begins once the process is leaving: a thread that asks then
  sleeps, or goes without. An instance is known to the handler from inside its opening.
  Measured before this, with exits spread over the first 500 ms of a process that opens a
  database file, on a busy machine: 6 of 62 processes crashed, all between 10 and 80 ms.
  After: 0 of 217.
- **The handler is registered before and during such work**, every 2 ms: exit() runs
  handlers in the reverse of their registration, and DuckDB registers the destructors of
  its globals as they are first used, which is mostly during start-up. (The very first work
  of a process, the first syntax object, used to have no handler at all.)
- **`LocalEngine.haltForExit()`** does the same before exit() is called, while all of DuckDB
  is whole: the app calls it on its way out (`applicationWillTerminate`, before a relaunch
  for an update), which leaves the order of handlers out of the question. `Engine.shutdown()`
  is the orderly way when there is time to await it; it now also waits for, and closes, an
  instance that is being opened at that moment (it used to return while the opening went on).

What is left: an opening that takes longer than the three seconds (a large write-ahead
log) is not waited for to its end; an exit() without `haltForExit()` within 2 ms of a
global's first use. That second one is not rare while the first engine of a process starts
up: DuckDB and the libraries in it (OpenSSL, which httpfs starts) register destructors and
handlers one after the other then, each later than the engine's last handler. Measured on 7
December 2026 on a busy machine (`--engine-check --exit-while-busy <dir> <ms>`, 30 processes
each): exit() alone 10 ms after the start crashed in 20, at 20 ms in 3, at 0, 5, 30, 50 and
100 ms in none; with `haltForExit()` first, which is the app's way out, none of 210. So
`anExitWhileTheEngineStartsUpIsSafe...` fails on such a machine in about every second run,
always with "10 ms: 70", its exit without the halt. (The check now writes the frames of the
thread that crashed to its standard error.)

On disk after an exit during start-up (tested: `anExitWhileTheEngineStartsUpIsSafe...`): the
database file, once begun, is a whole DuckDB file (the handler waits for the opening), with
a write-ahead log at most, and opens at the next launch; the ephemeral result store
(`results-<pid>-...duckdb`, `.wal`) and the temporary directory (`tmp-<pid>-...`) of the
process that is gone are removed by `Engine.removeResultStores(unusedForDays:)`, which the
app calls at launch; a persistent result store is opened again like after a crash.

### How long the way out takes

A quit is over in about a tenth of a second: the windows leave the screen first, then the
texts and the session are written and every database is closed in order (checkpointed: the
one step whose time grows with what the person did), the engine is halted, the model's
helper is ended, and the process exits. Every quit writes its times into the quit log, step
by step (`QuitClock`: "quit took 85 ms (asked 16 ms before it began): windows gone 7, ...,
databases closed 62, session written 5, engine closed 1, engine at rest 0", then "left 86 ms
after the quit began" from the last handler of exit()).

Measured on 7 December 2026 (debug build, a busy machine; `scripts/perf/quit-timing.sh`, and
the app itself with `DUCKDB_APP_TEST_QUIT_AFTER`): every quit of the app used to take a
little over three seconds, 3.06 to 3.07 s for a new window with nothing in it, 3.21 to 3.25 s
with the model loaded or answering. Two things:

- **The halt waited for a lock the process itself held.** The syntax objects share one lock
  (the helper connection is one for the process). At exit each syntax object takes its locks
  and keeps them; the second one asked for the shared lock the first had just kept, until
  the deadline of three seconds. The app always has two engines, hence two syntax objects:
  its own, and the one the documentation is searched on. The shared lock is now taken once
  (`LocalSyntax.holdForExit`; `theHaltBeforeAnExitDoesNotWaitWhenNothingIsAtWork`).
- **The model's helper was asked to end and waited for**, 60 to 90 ms with a model of 5.7 GB
  at rest, a second at most. It holds nothing an orderly end would save, so at exit it is
  killed outright and not waited for (`ProcessBox.killForExit`), its watcher first, and no
  helper is started once the process is leaving (`LlamaHelpers.start`): a question whose
  helper went away under it starts no new one that nobody would end.
  (`leavingTheProcessEndsTheHelperWithoutWaitingForIt`, with a stand-in that ignores SIGTERM.)

After: 55 to 112 ms in all four situations (nothing at work, a statement running, the model
loaded, the model answering), of which closing the databases is 40 to 80 ms.

The waits during the clean-up run the run loop, because closing needs the main actor. That
only works when the quit comes from the run loop (a key, a menu item, an Apple event: every
quit a person or an update makes). `NSApp.terminate` called from inside a block of the main
queue or a task of the main actor cannot be served by that queue again, and the closing is
then given up after its five seconds (the engine's own shutdown still closes every
database). The session checks that call `shutDown()` from a task take those five seconds.
The app's own quit when its last window has closed (`quitIfIdle`) is noticed in such blocks (a
window closed after its question, a terminal that ended), so it is begun by a timer of the
run loop (`IdleQuit`), in the next turn, if the app is still without a window then.

## Terminal and UI on one file

DuckDB lets one process write a file and nobody else open it, or several open it read-only.
So the two modes of a window hand the file over: switching to the terminal closes the
instance (`Instance.close()` releases the file) and starts the command line client on it;
switching back ends the client and opens an instance again. Editor text and tabs survive;
results do not. A database in memory is a separate one in each mode, unless the window is on
a scratch database (below).

## The state of a session, and scratch databases

`Session.captureState()` gives what a session has set up beside the window's own database as
a value (`SessionState`, Codable, versioned): attached databases (path or URL, name, type,
read-only), the instance's and the session's settings that differ from DuckDB's defaults
(without the ones the engine sets for itself and the ones that cannot be set while a database
runs), the current database and schema or search path, variables (as text that casts back to
exactly the value, checked when captured), prepared statements, loaded extensions. What
cannot be carried is listed with a sentence each (`notCarried`): temporary tables, views and
macros, an open transaction, secrets that are not persistent, attached databases in memory or
encrypted, what a database in memory holds. `Session.stateRevision` moves when a run may
have changed any of it; capturing takes its turn on the session and never disturbs a statement.

- **After a restart**: `Instance.restore(state, remote:)` loads extensions, sets the instance's
  settings and attaches the databases, each by itself (a file that is gone is reported, and
  not created anew; `.localOnly` and `.ask` leave remote ones alone), cancellable, with
  events (`restoreEvents()`). While it runs, previews answer `.restoringAttachments` and
  `check` only parses. Then `Session.restore(state)` for each session.
- **Into the terminal**: `state.script` is the same as SQL for the command line client;
  `script.initFileText` for `duckdb -init` begins with `.bail off`, without which the client
  exits at the first statement that fails.

**The parts of a statement.** `SQLSyntax.previewTargets` finds what can be shown by itself:
the statement, CTEs, subqueries, the branches of set operations, and the items of select
lists. From the tokens, so that it works on text that does not parse; where the statement
parses, DuckDB's own parse (`SQLSyntax.tree(of:)`, 0.5 ms, remembered per statement) decides
what tokens cannot: whether `(FROM ...` is a query, whether a name is a table or a column,
and that ORDER BY behind the last branch of a UNION is the union's. An item of a select list
is shown as `SELECT <keys>, <item> FROM ... WHERE ... [GROUP BY ALL] [HAVING ...]`: its
query's rows with that one column, per group when the query groups.

**Secrets.** `Instance.secrets()` lists what DuckDB has (name, type, provider, scope,
persistent or not), never content. `createSecret(_:)` takes a typed `SecretSpec` (S3, R2, GCS,
Azure, HTTP, Hugging Face, or any type by name) and hands every value to DuckDB as a bound
parameter: each goes into a variable of the engine's own connection (`SET VARIABLE x = $1`),
the `CREATE SECRET` statement names the variables, and the variables are reset. So no
statement has a value in its text: DuckDB's query log, which records statements in full,
has none, nor has the line DuckDB quotes in an error. A persistent secret is in DuckDB's own
storage on disk (`secret_directory`), which DuckDB writes unencrypted; nothing of a secret is
in a session's state, in kept results or in anything else the engine writes. Without extra
extensions the types are http, s3, r2, gcs, aws and huggingface (httpfs is built in); azure
appears in `secretTypes()` once its extension is loaded. DuckDB has no way to try a secret
out short of reading with it.

**Save As.** `Instance.saveDatabase(to:replacing:onProgress:)` copies the window's own database,
in memory or in a file, into a new DuckDB file (`COPY FROM DATABASE`: schemas, tables with
rows, constraints, indexes and comments, views, macros, types, sequences with where they
stand; checked after the copy). It is written beside the destination and moved into place, so
a save that fails or is cancelled leaves nothing; it is refused while a statement runs or a
transaction is open. The window then captures its sessions' state, closes the instance, opens
the file and restores. Kept results follow a `.named` key by themselves;
`Engine.moveResultStore(fromDatabase:toDatabase:)` moves those kept under a file's path.

A window without a file of the user's can be on a **scratch database**
(`Engine.newScratchDatabase()`, or `newScratchDatabase(named:)` for `scratch_1` and the like:
the file's name is the database's name, in the catalog and in the terminal alike): a file in
the app's caches; without a name of the caller's it is named so that the database
is called `memory`. It is opened like any file, so its tables survive a crash and a restart,
the terminal can open it, and it need not fit in memory. Measured on 22 million rows of five
columns: creating the table takes 6.6 s in the file against 1.5 s in memory (the file is
compressed: 0.9 GB against 1.8 GB of memory); small statements cost the same. The
alternative, copying a database in memory to a file when the window switches
(`COPY FROM DATABASE memory TO file`, which works from memory in 2.0.1), took 0.7 s for the
same data, but leaves the terminal's changes in a file the window then has to adopt anyway,
and helps neither a crash nor a restart.

## Session restoration

After quitting, after an update that relaunches the app, after a crash or a forced quit and
after a restart of the Mac, everything is where it was. One store holds it: `SessionStore`
(`Sources/Workbench/SessionStore.swift`), one JSON file `Session/session.json` under the app's
Application Support folder (beside it `session.backup.json`, the generation before).

- **What is in it** (`SessionSnapshot`, versioned): the open database windows in order
  (`WindowState`: which database, frame and screen, full screen, the native tab group and the
  place in it, sidebar, dividers, Column Explorer, Editor or Terminal), the windows that were
  closed with "Keep for Later", the stand-alone terminal windows (frames and tab groups), and
  the **workspaces** by key (`PersistedTabs`: the query tabs with text, caret, scroll place,
  preview target, the result that was shown, the closed tabs, and each tab's `SessionState`
  from the engine). A window refers to its workspace by key: a database file's key is made
  from its path (so a file that is opened again finds its tabs whether or not its window was
  open at the last quit), a scratch window's key is its own id (`scratch-<uuid>`), never its
  number. Rows of kept results are not in it: they are in the engine's result store, under
  `.database` for a file and `.named(<workspace key>)` for a scratch window.
- **When it is written.** Every change goes into the snapshot in memory at once
  (`SessionStore.update`). Text and caret are written within a second of the last change
  (coalesced); structural changes (a window or tab opened, closed, moved) at once; the engine's
  session state when `Session.stateRevision` has moved. Writing is off the main thread:
  encode, write a temporary file, `fsync`, rename the current file to the backup, rename the
  temporary file into place, `fsync` the directory. `flush()` writes synchronously: in
  `applicationWillTerminate` (quit, logout, restart), and when Sparkle is about to relaunch
  (`updaterWillRelaunchApplication`, `updater(_:willInstallUpdate:)`).
- **Before the store.** Build 8 kept one file of tabs per database under `Tabs/`. They are
  still read when the store has nothing for a key (`TabStore.legacy`), and the first launch
  with the store gives build 8's scratch tabs to the first scratch window.
- **Reading.** A file that does not decode (cut off, damaged) falls back to the backup, and is
  moved aside (`session.damaged-<time>.json`) so that this run's first write does not replace
  what of it is still text. A file
  whose `version` is higher than this app's is left untouched and ignored, with a notice; this
  run then keeps its own state in `session.older-app.json`. Unknown keys are ignored and
  missing ones have defaults, so a newer app can add fields without a new version; the version
  goes up only when an older app would misread the file.
- **A state that crashes the app.** `restoring.marker` is written before windows are restored
  and removed once the app has been idle after it. A launch that finds the marker left by two
  launches in a row starts clean, with the state file set aside (`session.set-aside-<time>.json`)
  and a notice. Holding ⇧ at launch skips restoring once.
- **How it restores.** Windows first, at once, with tabs and texts, from the snapshot alone.
  Then, behind them, each window opens its database, `Instance.restore(state, remote: .ask)`
  attaches what was attached (events drive "Restoring attached databases…", notices with
  Locate… and Remove, an Allow bar for remote ones), `Session.restore` per tab, kept results
  come back from the result store with their dates. A database file that is gone or locked
  leaves the window with its tabs and an inline placeholder (Locate…, Open Read-Only, Close).
- **Closing is not quitting.** Quitting keeps everything. A closed tab goes to the workspace's
  closed tabs (File > Reopen Closed Query Tab). A closed window of a database file leaves its
  workspace in the store for when the file is opened again. A closed scratch window with
  tables or text asks once: Keep for Later (the window goes to `closedWindows`; File > Reopen
  Closed Window), Discard (workspace, kept results and scratch file are removed), Cancel.
- **Scratch databases.** A window without a file of the user's is "Scratch N" (a number is
  not used again while its scratch exists, open or kept). By default it is a database in
  memory: after a restart everything but its tables is back, and the window says so in one
  line. With "Keep scratch databases on disk between launches" it is a scratch file of the
  engine named `scratch_N` (`Engine.newScratchDatabase(named:)`), which survives and is handed
  to the terminal like any file. The app keeps scratch files under Application Support
  (`Scratch/`), not under Caches, which the system may clear. Scratch files that no window state refers to are removed at
  launch (`SessionSnapshot.orphanedScratchFiles`), never one that a window or a kept window
  names. File > Save Database As… makes a scratch a file of the user's
  (`Instance.saveDatabase`), and the window goes on on that file with its workspace re-keyed.

## Look

The window chrome is the standard modern macOS one, as Mail has it, all from stock AppKit and
nothing custom-drawn: an `NSSplitViewController` window with a full-height source-list sidebar
(`NSSplitViewItem(sidebarWithViewController:)`, vibrancy, collapsible, a sidebar toggle in the
toolbar), a unified `NSToolbar` with `fullSizeContentView` and tracking separators aligned to
the split dividers, system accent and selection colours, SF Symbols for toolbar and sidebar
icons, inset-style outline and table views, standard spacing, automatic light and dark. The
editor and the result grid keep DuckDB's own syntax colours and a monospaced font
(`Sources/LauncherCore/DuckDBColors.swift`); the chrome around them is plain system.

## Versions: the app's, the build, DuckDB's, and the formats

Four things have a version, and none follows from another.

- **The app's version** (`CFBundleShortVersionString`, `APP_VERSION` in
  `release/release.env`, `0.1.0`): for people. The About panel, Settings, the names of the disk
  image and the archive, the release tag, "DuckDB.app/0.1.0" in the model download's request,
  `TERM_PROGRAM_VERSION` in the terminal windows. Raised by hand for every release. The app
  only ever asks whether it is the same as another one ("Not Now" for the PATH holds until
  the version is another one, `ShellPath.shouldLook`); nothing in the app orders two of them.
- **The build** (`CFBundleVersion`, `APP_BUILD`, `18`): one running number, up by one with every
  release, never set back. It is the only thing an update is recognised by: Sparkle compares
  it with `sparkle:version` in the feed. The app itself does not read it except to show it
  (`AppIdentity.versionAndBuild`: "0.1.0 (18)", also in the session file's `writtenBy` and in
  the quit log).
- **The DuckDB inside**: whatever `scripts/fetch-duckdb.sh` fetched, the same for the linked
  engine and the bundled command line client (the build checks that). It is in the bundle as
  `Contents/Resources/duckdb-source.json` and is said beside the app's version wherever that
  is said in full (`AppIdentity.versionLine`: "DuckDB.app 0.1.0 (18), with DuckDB 2.0.1
  inside"; the first line of the DuckDB menu asks the engine itself). It is not in
  `Info.plist`, and no code may take the bundle's version for it.
- **The formats** of what is kept (`SessionSnapshot.currentVersion`, `SessionState.currentVersion`,
  the knowledge pack's format): plain integers of their own. What a newer or an older app can
  read back is decided by these alone, never by the app's version or build, so the step from
  2.0.1 to 0.1.0 changed nothing for anything that is restored.

Up to build 17 the app's version was the DuckDB version and the build was that version and a
counter (`2.0.1`, `2.0.1.17`). The running number carries on from that counter, and every
plain number orders after every build of the old scheme, because Sparkle compares number by
number from the left (18 > 2). `release/sparkle-compare.swift` asks Sparkle's own comparator;
`docs/DEVELOPING.md`, "Version", has the rules of a release.

## Naming and style

- Types of the contract have plain names (`Session`, `ResultHandle`); implementations carry
  their kind (`LocalSession`, `MockSession`). Controllers in `Workbench` end in `Controller`
  or `Model`; AppKit classes in the app end in what they are (`...ViewController`, `...View`).
- Comments say why, in full sentences, as elsewhere in this repository. Measurements are
  given with their numbers.
- Tests use Swift Testing, named as sentences, and never touch the user's home: databases of
  engine tests are opened through `Scratch` (`Tests/DuckDBEngineTests/EngineTests.swift`),
  which puts DuckDB's extension directory, home and result store into a temporary directory.
  Tests that need the network are skipped with `DUCKDB_APP_TESTS_OFFLINE=1`.
- Time in engine tests (`TestTiming` in `Tests/DuckDBEngineTests/EngineTests.swift`): the Mac
  is shared, and a statement that needs 5 ms alone can need seconds beside other builds. A
  test whose subject is not time gives its statements room: previews run with
  `PreviewPolicy.patient` (the default policy with a budget of a minute; the app's default
  stays 0.4 s), waits and bounds are `TestTiming.patience`, and what must be seen stopped is
  a statement without an end (`TestTiming.endless`), so that "it came back" means "it was
  stopped". A test whose subject is time keeps its bound through `TestTiming.bound(...)`,
  measures the best of several rounds where it can, and always asserts the part that does
  not depend on the machine (paused and not finished, not a minute late). A release run on
  a busy machine sets `DUCKDB_APP_TESTS_LOADED=1`, which widens those bounds twentyfold.
  The timing tests are: `overBudgetIsPausedAndTheSessionGoesOn`,
  `aPreviewOverItsBudgetIsPausedCloseToTheBudget`,
  `previewsOfRunawayQueriesArePausedWithinTheirBudget`,
  `aPreviewOfHugeValuesIsPausedWithinItsBudgetToo`, the two interrupt-within-2-s checks
  (`progressIsReportedAndAnInterruptEndsTheStatement`,
  `theSessionIsAsItWasAfterSuccessFailureAndInterrupt`), `whatCouldActOrReachOutIsOnlyParsed`,
  and the costs per call (`findingThemIsCheap`, `theyAreQuickEnoughForEveryKeystroke`,
  `itIsQuick`, `itIsQuickAndRemembered`, the cursor context, nested pages, pages of large
  results, `statisticsOfAVeryWideResultDoNotTakeMinutes`, a preview with profiling).
- One `swift build` or `swift test` at a time on a shared machine.
