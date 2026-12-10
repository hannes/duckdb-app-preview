# DuckDB.app

**Everything runs on this Mac. Your data, your questions and the answers never leave it.**
**No telemetry, no analytics, no usage statistics, no account, no sign-in.**

DuckDB.app is a Mac app for looking at and analysing your own data files with
[DuckDB](https://duckdb.org). You can ask questions in plain language, and a model that
runs on this Mac answers them with DuckDB queries; you can write SQL in an editor that shows
results, column statistics and how a query was executed; or you can use the DuckDB command
line client in a terminal window. The three are modes of the same window.

![A DuckDB window in Ask mode: the question "Plot body mass against flipper length, by species", the query that was run for it, and the answer with a scatter chart of the Palmer penguins](docs/images/overview.png)

[![Download DuckDB](docs/images/download.svg)][download]

The button downloads the disk image of the latest release (`DuckDB.dmg`). It needs macOS 13
or later and runs on Apple silicon and Intel Macs. All releases and their notes are on the
[releases page](https://github.com/hannes/duckdb-app-preview/releases).

This is a preview: things may change from one release to the next. Official DuckDB
downloads are at https://duckdb.org.

## Contents

- [Install and first start](#install-and-first-start)
- [First steps](#first-steps)
- [Privacy and security](#privacy-and-security)
- [When something is wrong](#when-something-is-wrong)
- [For developers](#for-developers)

## Install and first start

1. Open the disk image and drag DuckDB to the Applications folder.
2. Open DuckDB from Applications. If you open it from the disk image instead, it offers to
   move itself to Applications.

The app and the disk image are signed with the Developer ID of the Stichting DuckDB
Foundation and notarized by Apple.

**The model for Ask.** Asking questions in plain language needs a model file, which is not
part of the download. The app offers to get one ("Get a Model…"; later under Models… in the
menu with the DuckDB mark, or in Settings > Ask). The recommended model, Qwen3.5 9B, is a
download of about 5.7 GB and is meant for Macs with 16 GB of memory or more. A Mac with
32 GB or more is offered a larger one instead (Qwen3.5 27B, 16.7 GB; from 48 GB Qwen3.5
35B-A3B, 22 GB), and can still choose the 9B in the list. On a Mac with less than 16 GB
no model is offered; the SQL editor and the terminal work as always. Model files
are kept in `~/Library/Application Support/DuckDB/Models`. A model file you already have
(GGUF) can be imported instead of downloaded.

![The list of models: Qwen3.5 35B-A3B, 27B, 9B and 4B, each with the size of its download and the memory it needs, one of them in use](docs/images/models.png)

**Updates.** The app looks for a new version by itself, about once a day, and tells you when
there is one. It never downloads or installs an update without your word. DuckDB > Check
for Updates… looks now; the automatic check can be switched off in Settings > General.

**The command line.** Settings > General has "Add to PATH": with it, typing `duckdb` in any
terminal runs the DuckDB inside the app. For this the app adds a few marked lines to your
shell's startup file, after asking; deleting them undoes it.

## First steps

A window has a switch in its toolbar: **Ask**, **SQL** and **Terminal**.

### Ask

![Ask: the question "Which species is the heaviest?", the steps taken with their SQL, and the answer with its result table](docs/images/ask.png)

- Drop files or a folder on the start page, or press Open… (⌘O). CSV, Parquet, JSON and
  Excel files, archives and DuckDB databases are understood. The app looks at what you gave
  it and says what is in it.
- No data at hand? Choose "Try it with the Palmer penguins" on the start page; the sample
  comes with the app.
- Type a question. The model writes DuckDB queries, the app runs them, and the answer shows
  the result tables it is based on. The steps it took are listed with the answer, each with
  its SQL.
- Ask for a chart ("plot body mass against flipper length") and the answer contains one.
  Every result also has a Chart button, and SQL and Columns beside it.
- Follow-up questions refer to what came before. A question typed while an answer is still
  being worked on is queued.
- The model can only read. When you ask for something that changes data (a new table, a
  file written to disk), it proposes the statement: "DuckDB proposes a change. Nothing has
  been run." It runs only when you press Run This.
- The files of a conversation appear in the SQL editor as views in a database named `files`
  in the sidebar, so `FROM files.<name>` works in any query tab. Nothing is written into
  your files for this.
- Questions about DuckDB itself ("How do I read a CSV file that uses semicolons?") are
  answered from a copy of the DuckDB documentation that is inside the app.

### SQL

![The SQL editor: the sidebar with the tables of a database, a query in a tab, its result in a grid and the Column Explorer with statistics beside it](docs/images/sql.png)

- An editor with query tabs (New Query Tab, ⌘T), completion, and Format SQL (⌥⌘L).
- Run (⌘↩) runs the statement under the cursor or the selection, Run All (⇧⌘↩) every
  statement of the tab, Cancel (⌘.) stops a run.
- Live Preview (⇧⌘L) shows the result of the query you are typing while you type it. A
  preview only ever reads; it never changes anything.
- Results appear in a grid under the editor. Earlier results of a tab can be looked at
  again (Show Older Result, Show Newer Result), and Keep Result (⌘D) pins one. Cells and
  rows can be copied as text, CSV, Markdown or SQL.
- View > Show Column Explorer (⌘I) shows statistics for every column of a result.
- The switch Results | Execution shows how the statement was executed: its operators with
  their times and row counts.
- The sidebar lists the databases, schemas, tables and views of the window. File > Open…
  opens a DuckDB database file in a window of its own; Attach Database… adds one to the
  current window.
- Extensions… in the menu with the DuckDB mark lists DuckDB's extensions and installs them.

### Terminal

The official DuckDB command line client, in a terminal that is part of the app: View >
Terminal (⌘2) switches the window to it, View > Editor (⌘1) switches back, and File > New
Terminal Window (⌥⌘N) opens one directly. When the window is on a database file, the
terminal opens that file, and switching back hands it to the editor again; the editor's text
and tabs stay, its results do not.

![Terminal mode: the DuckDB command line client in the window, with three queries on the database and their results](docs/images/terminal.png)

### In the Finder

Select a Parquet file or a SQL file in the Finder and press Space: Quick Look shows the first
1,000 rows of the Parquet file as a table, with the columns' names and types and the number
of rows in the file, and the SQL file laid out as Format SQL lays it out, in the editor's
colours. The preview only reads the file. A SQL file's statements are shown and never run.

A DuckDB database (`.duckdb`, `.ddb`, `.db`) and a SQLite database (`.sqlite`, `.sqlite3`,
`.db3`, `.db`) show their structure and some rows: a line about the file (which kind, its
storage version or page size, its size, how many tables and views), the schemas, tables and
views in a list with their row counts, and for the one chosen its columns with their types,
its indexes and its first 100 rows. A view is shown as its SQL and is not run. What a `.db`
file is, the preview tells by the file's first bytes. A database that is open in another
program, encrypted, or written by a DuckDB the app cannot read says so in a sentence.

Where a preview has little room, in the Finder's preview pane (View > Show Preview) and in
the last column of the column view, it is a short overview: what a database is and its
tables with their row counts, the largest first; a Parquet file's rows and columns and the
columns with their types; the first lines of a SQL file.

![The Quick Look preview of a DuckDB database: a line about the file, its tables and views in a list, and the columns and first rows of the table that is chosen](docs/images/quicklook.png)

### Settings

DuckDB > Settings… (⌘,) has four panes: General (appearance, font, what opens at launch,
updates, the command line), Ask (models, the query log), SQL Editor (live preview, format,
editor) and Data (databases, results, extensions).

![The Settings window with the SQL Editor pane in front: live preview, Format SQL and the editor](docs/images/settings.png)

## Privacy and security

Everything the app does with your data happens on this Mac.

- **No cloud inference.** The model is a file on your disk and runs in a helper process
  that belongs to the app. The helper listens only on the loopback address (127.0.0.1), on
  a port the system picks at each start; every request needs a key that is made anew at
  each start; and it is built without the ability to download anything.
- **No telemetry.** The app has no analytics, no usage statistics, no crash reporter and no
  log upload. There is no account and nothing to sign in to. What the app notes for its own
  use (the saved session, kept results, a log of why it quit) stays in your Library folder.
- **The model only reads.** Its queries run in a read-only transaction, with a limit on rows
  and time. Statements that change something are shown as proposals and run only when you
  press Run This.

What does go over the network, and when:

| What | When | Where to |
| --- | --- | --- |
| The model file | When you press Download in the models list (and when a paused download continues) | `huggingface.co` and the storage host it redirects to. The request carries the app's name and version and nothing about you or your Mac; the file is checked against a known SHA-256 |
| Update checks | About once a day while the app is open, and when you choose Check for Updates…. If you added `duckdb` to your PATH, using it at a terminal asks the app to look as well, at most once in 24 hours | A request for the update feed on `github.com` (`hannes/duckdb-app-preview`), which redirects to GitHub's file host. It carries the app's name and version. Sending a system profile is switched off |
| An update | When you agree to install one | The same place. An update is installed only if it is signed with the key inside the app |
| DuckDB extensions | When you install one, or when a query needs a core extension that is not installed yet (reading an Excel file, for instance). Settings > Data switches the automatic install off | DuckDB's extension repository, by DuckDB itself |
| Remote data | When a query names a remote file or database (`https://`, `s3://`, …): your own SQL, a live preview of it, or a query the model writes because the question is about such a file | Wherever the query says. Settings > SQL Editor > "Preview remote files while typing" can be set to "Ask first" or "Off"; this holds for the model's queries too |
| The documentation | When you choose DuckDB Documentation or The Command Line Client in the Help menu | Your browser opens `duckdb.org` |

The documentation the model looks things up in is inside the app and is not fetched.

The previews in the Finder run in a part of the app that the system keeps in a sandbox: it
can read the file it is shown and nothing else on the Mac, and it has no access to the
network.

The DuckDB in the terminal is the official command line client, unchanged. What you type
there is DuckDB's own business: it reads and writes what your statements say.

## When something is wrong

- **"The model does not fit into this Mac's memory right now."** Close other apps and ask
  again, or choose a smaller model under Models…. Qwen3.5 9B needs about 7.5 GB of
  memory, the larger models 20.5 and 24 GB.
- **No Ask, or no model offered.** On a Mac with less than 16 GB of memory the app offers no
  model. The SQL editor and the terminal are not affected.
- **A model download stopped.** Press Resume in the models list: it continues where it
  stopped.
- **An answer is wrong.** The model is small and runs locally; it makes mistakes. Every
  answer lists the queries it ran, so you can check them, and SQL on a result shows its
  statement.
- **The app went away.** It writes why it quit to
  `~/Library/Application Support/DuckDB/Logs/quit.log`. If macOS showed a crash report,
  that is useful as well.
- **Reporting a problem.** Open an issue at
  https://github.com/hannes/duckdb-app-preview/issues. Say which version you have (DuckDB >
  About DuckDB), which macOS and which Mac, and what you did. Attach the last lines of the
  quit log if the app went away. Look through what you attach first: file names and SQL may
  be in it.

## For developers

The app is a Swift package (AppKit; no Xcode project). It builds with the Command Line
Tools alone.

Requirements: macOS 13 or later, the Command Line Tools (`xcode-select --install`), and
`cmake` and `ninja` (`brew install cmake ninja`) for the parts of DuckDB and the model
helper that are built from source. The first build downloads DuckDB, its httpfs and fts
extensions' sources, Sparkle and SwiftTerm.

```sh
scripts/fetch-duckdb.sh        # the DuckDB client and engine into build/ (several minutes the first time)
swift build                    # the app's executable and the command-line tools
swift test                     # the tests

scripts/build-llama.sh         # optional: the helper that runs the model; without it the app has no Ask
scripts/build-demo-data.sh     # optional: the penguins sample of the start page
scripts/build-app.sh           # build/DuckDB.app, universal, signed for this Mac only
open build/DuckDB.app
```

`swift build` and `swift test` need only what `scripts/fetch-duckdb.sh` leaves in `build/`.
The documentation pack for Ask is built from a checkout of the DuckDB website
(`scripts/build-docs-pack.sh <duckdb-web checkout>`); without it the model cannot look
things up. Releasing (signing, notarization, the disk image, the update feed) is described
in the developer document.

| Path | What is there |
| --- | --- |
| `Sources/` | The app (`DuckDB`), the engine behind its windows (`DuckDBEngine`), the windows' models (`Workbench`), asking (`Assistant`, `AssistantLlama`), charts (`VegaLite`, `ChartViews`), the terminal's logic (`LauncherCore`), and `duckdb-ask`, Ask as a command-line program |
| `Tests/` | The tests of those targets (`swift test`) |
| `Resources/` | `Info.plist`, the icon, what the model is told about DuckDB |
| `scripts/` | Fetching and building the parts, building the app, tools for testing on screen |
| `release/` | Signing, notarization, the disk image, the update feed, release notes |
| `ThirdParty/` | Licences and notices of what the app contains or is derived from, the DuckDB logo |
| `docs/` | `DEVELOPING.md`, and the images of this file |

- [`docs/DEVELOPING.md`](docs/DEVELOPING.md): how the app works, how it is built, tested
  and released.
- [`ARCHITECTURE.md`](ARCHITECTURE.md): the modules of the database window and the
  contracts between them.

**Licence.** MIT, copyright Stichting DuckDB Foundation; see [`LICENSE`](LICENSE). The
licences and notices of third-party parts are under [`ThirdParty/`](ThirdParty/). The DuckDB
name and logo are trademarks of the Stichting DuckDB Foundation
(https://duckdb.org/trademark_guidelines).

[download]: https://github.com/hannes/duckdb-app-preview/releases/latest/download/DuckDB.dmg
