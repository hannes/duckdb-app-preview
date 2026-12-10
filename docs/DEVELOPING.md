# Developing DuckDB.app

**The name.** The app is called DuckDB. The bundle is `DuckDB.app` with the executable
`Contents/MacOS/DuckDB`; menus, alerts, settings, the disk image and the download files say
DuckDB; the lines the app puts into a shell's startup file are marked `# >>> DuckDB.app >>>`,
and `TERM_PROGRAM` is `DuckDB`. What state hangs on has the same word: the bundle identifier
`org.duckdb.DuckDB` (preferences, the saved session, kept results, the Keychain item of the
update key), the folders `~/Library/Application Support/DuckDB` and
`~/Library/Caches/org.duckdb.DuckDB`, the update feed. The switches for tests and development
are environment variables that begin with `DUCKDB_APP_`. Where the app and the DuckDB inside
it are named in one breath, the app goes by its bundle's name ("DuckDB.app 0.1.3 (21), with
DuckDB 2.0.1 inside"). (`AppIdentity` in `Sources/LauncherCore`, `AppName` in
`Sources/Assistant`.)

A macOS application that is the DuckDB command line client in a window: drag `DuckDB.app`
from its disk image to Applications, open it, and a window appears with `duckdb` running in
it. The window is the app's own terminal; the app does not open Terminal or any other
terminal application. It carries the official DuckDB CLI inside it and keeps itself up to
date with [Sparkle](https://sparkle-project.org).

- Bundle id `org.duckdb.DuckDB`, universal (arm64 and x86_64), macOS 13 or later.
- Signed with the Developer ID of the Stichting DuckDB Foundation (team `7NCTQWA3HA`),
  notarized and stapled: the app, and the disk image around it.
- The app has a version of its own (0.1.0 and up), independent of the DuckDB inside it; both
  are shown ("DuckDB.app 0.1.0 (18), with DuckDB 2.0.1 inside").

## What is in the bundle

```
DuckDB.app/Contents/
  Info.plist                      version, SUFeedURL, SUPublicEDKey, the update settings
  MacOS/DuckDB                    the app (Swift/AppKit, universal); SwiftTerm 1.11.2, the
                                  terminal emulation of its windows, is compiled into it
  Helpers/duckdb                  the official DuckDB CLI (universal), as downloaded, signed again
                                  as part of this bundle with its entitlements kept; what runs
                                  in each window
  Helpers/bin/duckdb              what is on the shell PATH (this directory holds nothing else): a
                                  small program that becomes the CLI and, for someone at a terminal,
                                  lets the app look for an update once a day
  Frameworks/Sparkle.framework    Sparkle 2.10.1
  Frameworks/libduckdb-app.dylib  DuckDB itself, once (universal): the engine of the app's own
                                  windows, with httpfs and full-text search linked in; the app's
                                  executable and the Quick Look extension load it
  PlugIns/QuickLook.appex         the Quick Look previews of Parquet, SQL and database files:
                                  an app extension, sandboxed, with entitlements of its own
  Resources/AppIcon.icns          the DuckDB mark on a charcoal macOS icon tile (drawing: AppIcon.svg)
  Resources/duckdb-source.json    which DuckDB this is: version, download URL, SHA-256
  Resources/Licenses/             DuckDB's, Sparkle's and SwiftTerm's licences (all MIT)
```

Two dependencies, both pinned to an exact version in `Package.swift`: Sparkle and SwiftTerm.
(The Quick Look extension also uses SQLite, the one that is part of macOS,
`/usr/lib/libsqlite3.dylib`: a library of the system like libc++, not a package, and not in
the bundle.)

The CLI is in `Contents/Helpers`, not in `Contents/MacOS`: Mac volumes are usually
case-insensitive, and `duckdb` next to the app's executable `DuckDB` would be the same file
name.

## How it works

Source: `Sources/DuckDB` (the app: `App.swift`, `TerminalWindow.swift`, `Startup.swift`),
`Sources/LauncherCore` (its decisions and the pseudo-terminal, without user interface,
unit-tested) and `Sources/CPty` (twenty lines of C between `fork` and `exec`).

**The window.** Each window is a terminal: SwiftTerm's `TerminalView` (the emulation: escape
sequences, colours, selection, scrollback, find) and, behind it, a pseudo-terminal on which
the app has started `Contents/Helpers/duckdb`. The app starts the CLI itself, as the process
of that terminal: there is no shell in between, nothing is typed, no other application is
involved, and no file is opened through LaunchServices (so Gatekeeper has nothing to judge
beyond the app itself, also when the app runs from its downloaded disk image).

- `duckdb` sees a real terminal: it leads a session of its own with the pseudo-terminal as
  its controlling terminal, standard input, output and error on it, no other file of the app
  open. Its line editor, highlighting, completion, progress bar and pager work as in any
  terminal. Ctrl-C reaches it as SIGINT (a running query is interrupted), resizing the
  window as SIGWINCH (tables use the new width).
- It starts in the home directory, with `TERM=xterm-256color`.
- One window, one `duckdb`: Cmd-N opens another window with another process.
- **Tabs.** Cmd-T (File > New Tab, the "+" of the tab bar) opens another `duckdb` as a tab
  of the window in front. The tabs are AppKit's own window tabs: each tab is a window with
  its session, and the Window menu has the usual commands (Show Previous / Next Tab, Move
  Tab to New Window, Merge All Windows), View has Show Tab Bar; Cmd-N follows the system
  setting "Prefer tabs when opening documents". A new tab does not move or resize its
  window. Cmd-W closes the tab in front, the red button the window with all its tabs; when
  several running sessions are closed in one go, the question before closing is asked
  once, for all of them.
- **What a window is called.** A window and its tab carry the name of the database DuckDB's
  prompt shows (`memory`, the name after `USE`, `sales.staging` with a schema), and a
  number when another is called the same: `memory`, `memory 2`, `memory 3`; "DuckDB" until
  a prompt has been read. DuckDB 2.0.1's shell does not tell a terminal what it is
  working on, so the name is read off the line the cursor is on, and only when that line
  is DuckDB's default prompt: text in a colour of its own from the first column, then a
  plain " D ". A prompt changed with `.prompt`, or colours switched off, are not read; the
  window then keeps the name it had, or "DuckDB" with its number
  (`Sources/LauncherCore/TabTitle.swift`).
- The window is 120 x 36 characters the first time, and comes back where and as large as it
  was left. The font is the system's monospaced one (SF Mono), 14 pt, Cmd-plus and
  Cmd-minus change it (kept for later windows), Cmd-0 goes back. 10,000 lines are kept
  above the screen (not more: the terminal emulation creates all of them, printed or not,
  the first time a window gets wider; with 100,000, as it was until build 2.0.1.4, that was
  half a gigabyte and a standstill of 60 ms or more at every column while the window's
  edge was dragged). Cmd-F finds, Cmd-K clears.
- A program in the window cannot write the clipboard (the escape sequence OSC 52 is not
  acted on): what a program prints is also what a query result or a file contains. For the
  same reason it cannot change the window's colours (OSC 4, 10, 11, 12, 104, 110 and so on
  are taken out of the output, `ProgramOutput` in `Sources/LauncherCore`; asking for a
  colour is answered, DuckDB's shell asks for the background at its start).
- **Text and the lines of a table are on one grid.** The font is used at the size nearest
  to the one in the settings at which a character is a whole number of pixels wide (13.75
  points for 14 on a Retina screen; fitted again when the window moves to another screen):
  SwiftTerm draws a table's lines itself, stepping by the character's width rounded to
  whole pixels, and places text by the font's width as it is, so that with a width of 17.31
  pixels text and lines were two characters apart at column 120 (builds 2.0.1.3 to 5;
  `CellGrid` in `Sources/LauncherCore`, measured by `Tests/LauncherCoreTests/DrawingTests.swift`,
  which with `DUCKDB_APP_DRAW=<folder holding table.raw, what DuckDB printed>` also writes
  pictures of the table as it is drawn and as it was).
- A pasted text gets plain line ends on its way to DuckDB (CR LF from a Windows file gave
  an empty line after every line).
- **Light and dark.** The window follows the system appearance and changes with it while
  it is open, scrollback included; View > Appearance (System, Light, Dark; also in Settings)
  fixes it for all windows, title bars and the app's other windows included.
- **The colours are DuckDB's**, those of the code blocks on duckdb.org, in both appearances:
  background, text, keywords, strings, numbers, comments, the prompt, errors. They are
  defined in one place, `Sources/LauncherCore/DuckDBColors.swift`, and
  `ThirdParty/duckdb-colors/README.md` has the sources (duckdb-web's stylesheet and the
  shell's source, with commits) and a table of token, what the shell emits, and what the
  window shows. In short: DuckDB's shell asks the terminal for its background colour when
  it starts (`ESC ] 11 ; ?`) and then uses one of two sets of 256-colour indexes, one for a
  light and one for a dark background, and ANSI "gray" for comments, table borders, types,
  NULL and the footer. The window answers the question with its real background and shows
  each index the shell uses for a kind of token in the website's colour for that kind (some
  are the same anyway, some differ a little); the ANSI colours carry the same values, so
  the shell's third set ("mixed", basic ANSI colours) fits too. Because both of the shell's
  sets are mapped, a session that was started before the appearance changed looks like one
  started afterwards. Nothing is passed to the CLI for this, and `~/.duckdbrc` is not
  touched; a user's own `.highlight_colors` there still apply. A test runs the real CLI
  against a light and a dark answer and fails if it uses an index the table does not know,
  which is how a new DuckDB with other colours would be noticed.

How the process is started (`PtyProcess` in `Sources/LauncherCore`, `Sources/CPty/CPty.c`):
`forkpty`, then, in the child, nothing but system calls: signals back to their defaults, every
inherited descriptor closed, `chdir`, `execve`. A program that cannot be executed is reported
to the app as an error through a pipe that closes on `exec`, not as a child that exits. (A
first version used `posix_spawn` with a new session and the terminal opened as standard
input. macOS does not make that the controlling terminal: Ctrl-C was echoed as `^C` and
interrupted nothing. The tests have a case for it.) Output is read on a queue of its own and
handed to the window piece by piece, the next piece only when the last is drawn, so a query
that prints faster than the window draws is slowed down rather than filling memory.

When the window draws: SwiftTerm marks what has changed a sixtieth of a second after data
has arrived, which is right for a large result and was nearly all of the wait at a key
press (18 of 20 ms). Output that follows a pause, DuckDB's answer to a key, is therefore
shown 2 ms after it arrives (`DisplayPacing` in `Sources/LauncherCore`,
`DuckTerminalView.outputWasFed`); output that keeps coming is left to SwiftTerm's sixty
updates a second.

**The environment.** The app is started by the Finder or the Dock, with the bare environment
of the login session: a `PATH` without Homebrew, no `LANG`. DuckDB starts other programs
(`.shell`, an editor, a pager) and loads extensions, so it gets what a shell in a terminal has.
Once per run of the app, off the main thread, the user's login shell is asked for it:

```
<login shell> -l -c 'exec "$@"' <shell> DuckDB.app/Contents/MacOS/DuckDB --print-environment
```

(For zsh the command also says what the shell's `ZDOTDIR` is, for the PATH lines below.)

A login shell that is not interactive: zsh reads `.zshenv`, `.zprofile` and `.zlogin`, bash
its profile, fish its configuration; none reads `.zshrc` or `.bashrc`, where prompts, themes
and "would you like to update?" questions live. It cannot ask anybody anything and leaves
nothing behind: it reads from `/dev/null`; it is the leader of a session of its own, so it
has no terminal (opening `/dev/tty` fails) and none of the app's open files; it is told to
stay quiet (`DISABLE_AUTO_UPDATE=true`, `DISABLE_UPDATE_PROMPT=true`,
`ZSH_DISABLE_COMPFIX=true`, `TERM=dumb`: for the shell only, they are taken out of what it
returns); and when its answer is there, or after four seconds, the shell and everything in
its process group are killed, also what a startup file left running in the background
(only what detached itself into a session of its own, an agent or a daemon, stays). What it runs is the app's
own executable, which with that argument prints its environment between two markers and
exits (whatever a startup file prints itself is outside the markers). To that the app adds
what a terminal sets: `TERM`, `COLORTERM`, `TERM_PROGRAM=DuckDB`, and `LANG` (the system
locale as UTF-8) if nothing has set a locale.

**No window waits for the shell.** It is not known how broken a login shell's
configuration is, and DuckDB must start rather than be blocked on, say, the update check
of a shell framework. The shell is asked first of all, when the process
has only just started and there is no application object yet (`Main.main`); on a healthy
set-up it answers after 20 to 30 ms, the app needs 110 ms more until it makes its first
window, and so the answer is there. When a window is made, its DuckDB is started at once,
before the window is shown: with the shell's environment if it has arrived, else with a
plain one: the app's own, with
`/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin` as the
`PATH`. The same when the shell does not start, answers nonsense (no `PATH`, no `HOME`),
is not one of zsh, bash, sh, dash, ksh or fish, or has not answered after four seconds:
then the plain environment is used for the whole run of the app. The first window that was
started without the shell's environment says so beside its title for half a minute
("Started without your shell environment (the login shell had not answered yet). New tabs
will have it."); a session keeps the environment it was started with, and windows and
tabs opened once the shell has answered get the shell's. The log says which
(`log show --predicate 'process == "DuckDB"'`). `SessionStart` and `LoginEnvironment` in
`Sources/LauncherCore` have the rules; the tests run shells that never return, read from
standard input, open the terminal, print megabytes before their answer and leave children
behind.

The environment is not kept between runs of the app: it would be a copy on disk of
everything a login exports, tokens and keys included, and it would be one launch behind
after a change. "Measuring how fast the window is", below, shows how to see what a launch
spends where.

What this means: a `PATH` addition that is only in `.zshrc` is not seen by programs DuckDB
starts. Put it in `.zprofile`.

**When DuckDB ends.** `SessionEnd` in `Sources/LauncherCore`:

| how it ended | the window |
| --- | --- |
| exit status 0 (`.quit`, Ctrl-D) | closes |
| another exit status, after something was typed | closes |
| another exit status, nothing typed yet | stays, with "duckdb ended with exit status N." |
| ended by a signal (a crash, out of memory, `kill`) | stays, with "duckdb was ended by signal N (SIGNAME)." |
| could not be started | stays, with the reason and the path |

The second row is there because DuckDB's shell exits with status 1 from `.quit` or Ctrl-D
whenever a statement of the session failed, even one typing mistake long ago (observed with
2.0.1; `.exit 0` does not change it). A window that stayed behind for that would be a
nuisance; an error before anybody typed anything is a start that went wrong, and is shown.

Closing a window ends its DuckDB: SIGHUP to its process group, as a terminal does, and
SIGKILL if it is still there two seconds later.

**The question before closing.** While DuckDB is running in a window, closing it (Cmd-W, the
red button) first asks, in a sheet on the window: "Close this DuckDB session? The running
DuckDB will be ended." (Close / Cancel). Quitting the app (Cmd-Q, the Dock) asks once for all
of them: "Quit DuckDB? N sessions are still running." Both have a "Do not ask again" box.
Ticked and confirmed (Close, Quit), it switches off the setting "Confirm before closing a
running session" (on by default), which Settings can switch on again; ticked and cancelled,
it changes nothing.
`CloseQuestion` in `Sources/LauncherCore` has the rules:

- no question when DuckDB has already ended, and none when the window closes by itself
  because DuckDB was quit (if the sheet is up at that moment, it goes away with the window);
- no question when Sparkle quits the app for "Install and Relaunch": the person has just
  been asked by Sparkle;
- no question at logout, restart or shutdown (the quit event says why the app is asked to
  quit): the app lets it through. A sheet that may be behind other windows must not hold up
  a logout, and a session in a terminal is not an unsaved document.

**Settings** (DuckDB > Settings…, Cmd-,). A standard settings window with tabs in its toolbar:
General (appearance, font and text size, what the app opens with, what a new window is, the
question before closing, updates, the command line), Ask (the models: which one answers,
downloading, importing and deleting them, as in DuckDB > Models…; the query log; unpacked
archives), SQL Editor (live preview, formatting, the editor's help while typing) and Data
(reattaching databases, scratch databases on disk, results, extensions). The window is called
what the tab in front is called and is as tall as that tab's pane (it changes its height with
the system's animation, at once when "Reduce motion" is on); the tab in front is in front
again next time (`SettingsPane` in the preferences). Cmd-1 to Cmd-4 choose a tab, Cmd-Shift-]
and Cmd-Shift-[ the next and the previous one. Which tab shows which setting is one list,
`SettingsPane` in `Sources/Workbench/SettingsPanes.swift`, unit-tested (every setting in
exactly one tab, under its old key); the window marks each control with the key it changes,
and scene g of `--render-shots` holds the views against that list. Every change applies
at once, to all windows, and is kept in the app's preferences (`AppSettings` in
`Sources/LauncherCore` is the model, unit-tested; `Sources/DuckDB/Settings.swift` is the window;
the settings of the database windows are `WorkbenchSettings` in `Sources/Workbench`, their
controls `Sources/DuckDB/Window/WorkbenchSettingsRows.swift`). The terminal's settings:

| setting | preference key | default |
| --- | --- | --- |
| Appearance: System, Light, Dark (also View > Appearance) | `Appearance` | System (nothing stored) |
| Font: the system's monospaced font, or an installed fixed-pitch family | `TerminalFontName` | system (nothing stored) |
| Text size, 9 to 32 pt (also Cmd-plus, Cmd-minus, Cmd-0) | `TerminalFontSize` | 14 |
| Confirm before closing a running session | `ConfirmBeforeClosing` | on |
| Check for updates automatically (Sparkle's own setting), and Check Now | `SUEnableAutomaticChecks` | on |

General also shows the app's own version and build and, beside them, the DuckDB inside it
("DuckDB.app 0.1.0 (18), with DuckDB 2.0.1 inside"; the About panel says the same), and, under "Command
line", whether `duckdb` in the user's shell is this app's (the login shell is asked when the
window opens), with a button "Add to PATH". The button does what the app does by itself at
launch (the marked block, see below); since the person asks for it here, nothing more is
asked, except when another `duckdb` comes first on the PATH: then the usual explanation is
shown, with Add / Cancel. A line under it says which file is changed and how to undo it. From
a copy that is not in an Applications folder the button is off and the line says why.

**Lifetime.** A regular Mac app: a Dock icon, a menu bar (DuckDB, File, Edit, View, Window,
Help), one window at launch. It quits when the last window is closed (the Settings window
alone does not keep it). Clicking the Dock icon
of the running app brings its windows forward. While Sparkle shows an update, the app stays
even without a window, and leaves when that is over.

**Moving to Applications.** Started from its disk image, or from wherever it was downloaded
to, the app first asks "Move DuckDB to the Applications folder?" ("Move to Applications" /
"Not Now"). It asks when it runs translocated (a downloaded app opened before it was moved:
from the mounted image, from Downloads) or from a read-only volume (the image, when nothing
is translocated). It does not ask when it is in `/Applications` or `~/Applications`, and not
for a copy that someone put somewhere else on a writable disk on purpose (a build folder, a
tools folder): the updater works there, and it is their choice.

On "Move to Applications" the bundle is copied to `/Applications` (to `~/Applications` only
if `/Applications` cannot be written to), replacing a DuckDB.app that is already there in one
step once the copy is complete; the quarantine attribute is removed from the copy (the person
has just approved the app and asked for it to be installed); the copy is started, which opens
its window as usual; this instance quits; and the disk image it came from is ejected if it
can be (a detached `hdiutil detach`, tried for a few seconds). A DuckDB.app that is open from
the destination is asked to quit first, which ends what runs in its windows; the question
says so when that is the case. On "Not Now", or if the copy fails, the app carries on from
where it is, in a window like anywhere else: nothing about the window depends on where the
app is. (Earlier builds, which went through Terminal, needed a script outside the bundle
for this case, because Gatekeeper refuses a LaunchServices open of the bare CLI from a
quarantined disk image. The app now starts the CLI itself, with `exec`, which Gatekeeper
allows for a binary of the notarized app.)

**duckdb on the shell PATH.** Once the app runs from `/Applications` or `~/Applications`
(never from the image, a translocated copy or any other place: an entry pointing there would
soon point at nothing), it sees to `duckdb` in the person's own shell. Not before the first
window: the window opens first, and when it has been up for a second and the login shell's
environment is there (above), a background thread looks. No shell is run for this (until
build 2.0.1.5 an interactive login shell was, startup files and all, for up to five
seconds, with the first window waiting). `PathCheck` in `Sources/LauncherCore` reads the
shell's startup files as text and looks for an executable `duckdb` in the directories of
the login shell's `PATH` and in the usual places (`~/.local/bin`, `~/bin`,
`/opt/homebrew/bin`, `/usr/local/bin`, `~/.duckdb/cli/latest`):

1. The app's three marked lines (below) are in the startup file and are for this app:
   nothing happens. They are there for another place (the app was moved, another copy wrote
   them): they are rewritten where they are, without asking.
2. A startup file (`.zshenv`, `.zprofile`, `.zshrc`, `.zlogin`; bash: `.bash_profile`,
   `.bash_login`, `.profile`, `.bashrc`; fish: `config.fish`, `functions/duckdb.fish`)
   defines an alias or a function `duckdb`: the app stays out. A PATH entry would not change
   what `duckdb` runs, and a question would promise what does not happen. (Settings says
   what was found, and its button still adds the lines for whoever wants them.)
3. `duckdb` on the login shell's `PATH` already is the one in this app (a line of the
   person's own, a link to it): nothing happens.
4. Another `duckdb` is there (from DuckDB's `install.sh`, from Homebrew, ...): the app asks,
   "Add duckdb to your shell PATH?", naming the other one and saying that afterwards the
   app's is the one that runs. "Add to PATH", "Not Now", and a "Do not ask again" box.
5. None anywhere: the app puts its `Contents/Helpers/bin` directory at the front of the
   PATH, **without asking** (one line in the log). Nothing is taken from anybody, and it is
   what installing the app is for.

What looking without a shell cannot see, and is accepted: a `duckdb` in a directory
that only `.zshrc` (or `.bashrc`) logic puts on the PATH and that is none of the usual
places. The app then takes it that there is none and adds its lines without asking; they
are at the end of the file, so the app's `duckdb` is then the one that runs. Likewise an
alias made by something a startup file sources is not seen.

The question is a sheet on the DuckDB window in front, and the person may be typing a
statement there when it appears. So: the app does not come to the front for it; no key
means "Add to PATH" (Return and Space do nothing, Escape is "Not Now"); for the first
second and a half its buttons take neither a key nor a click; what was typed before it
appeared has gone to DuckDB. If the window closes under it or the app quits, it is as if it
had not been asked, and the next launch asks. If the window in front has another sheet (the
question before closing), it waits for that. `PathCheckSequence` and `PathQuestion` in
`Sources/LauncherCore` have this, with tests.

What is added is a marked block of three lines at the end of the shell's startup file:

```sh
# >>> DuckDB.app >>> added by DuckDB.app so that `duckdb` runs the DuckDB inside it; delete these three lines to undo
export PATH='/Applications/DuckDB.app/Contents/Helpers/bin':"$PATH"
# <<< DuckDB.app <<<
```

- zsh: `~/.zshrc` (in `ZDOTDIR` if the login shell has one set, also when it is set in
  `.zshenv` without being exported: the shell that is asked for the environment says).
  Not `.zprofile`: `.zshrc` is read by every terminal window and is read after `.zprofile`,
  where Homebrew and others set up their PATH, so a line at its end has the last word.
- bash: the file a login shell reads, which is what Terminal starts: the first that exists of
  `~/.bash_profile`, `~/.bash_login`, `~/.profile` (bash reads only the first; a new
  `.bash_profile` next to an existing `.profile` would switch that one off); `.bash_profile`
  if there is none.
- fish: a file of its own, `~/.config/fish/conf.d/duckdb.fish` (in `XDG_CONFIG_HOME` if set),
  with `fish_add_path --global --prepend '<dir>'` in the same markers.
- Other shells: nothing is done and nothing is asked.

The directory goes to the **front** of the PATH, so that saying yes really makes the app's
`duckdb` the one that runs. The directory holds `duckdb` and nothing else
(`release/preflight.sh` checks), so nothing else is exposed. Writing is idempotent: the block
is never added twice, and a block for another location (the app moved between the two
Applications folders) is replaced where it is. A startup file that is a symbolic link stays
one; the file keeps its permissions and extended attributes; one with a second name (a hard
link) is written in place, so that both names see the change; one without write permission
is left alone (the app logs that it could not add the block). No administrator rights, nothing in `/etc/paths.d`, no
symbolic links in `/usr/local/bin`. This is about `duckdb` typed in the user's own terminal;
the app's windows do not depend on it.

**To undo it:** delete those three lines from the file (for fish: delete `duckdb.fish`).
The app does not put them back: once it has added the block, or has found `duckdb` to be its
own, it stops looking. It does not nag either: after "Not Now" it asks again only when the
app's version has changed, after "Do not ask again" never, and if the
file could not be written it logs that and tries again only with the next version. These
three facts are in the app's preferences (`defaults read org.duckdb.DuckDB`:
`PathKnownDirectory`, `PathOfferDeclinedVersion`, `PathOfferSuppressed`); deleting them makes
the app look again.

**What `duckdb` on the PATH is.** `Contents/Helpers/bin/duckdb` is not the CLI but a small
program (`Sources/duckdb-path/duckdb-path.c`, about a hundred lines of C) that finds the app
it is in and becomes the CLI, `Contents/Helpers/duckdb`, by `execv`: same arguments, input,
output, exit status and signals, and the process is the CLI itself. Before that it does one
thing for people who use DuckDB from their shell and never open the app, who would otherwise
never get an update: it asks DuckDB.app to look for one, in the background. Only when all of
this holds, so that scripts, pipes, editors and CI jobs calling `duckdb` are never touched:

- standard input **and** standard output are terminals;
- `DUCKDB_APP_NO_UPDATE_CHECK` is not set (set it to anything to switch this off);
- the last check, by this program or by opening the app, was more than 24 hours ago: the
  time of the file `~/Library/Application Support/DuckDB/last-update-check`.

Then it writes that file and starts `open -n -g DuckDB.app --args --check-for-updates`
detached (a session of its own, nothing to read or print, not waited for). What that starts
depends on whether the app is open:

- **The app is open** (any DuckDB.app, with its windows): the new instance sees it and exits
  at once, before it becomes an application at all: no window, nothing changes for the one
  that is open, which looks for updates on its own schedule.
- **The app is not open**: the new instance runs without a window and without a Dock icon
  (it makes itself an accessory), asks no questions, runs Sparkle's background check, shows
  Sparkle's window if there is an update (then with a Dock icon, in front), and quits. It
  does nothing at all if automatic checks are off or if it runs from where it was downloaded
  to. If the app is opened in the ordinary way while such a run is still going, that run
  becomes an ordinary one and opens a window.

To turn the checks off: `export DUCKDB_APP_NO_UPDATE_CHECK=1` in the shell (this program
only), or `defaults write org.duckdb.DuckDB SUEnableAutomaticChecks -bool false` (then
neither `duckdb` in a shell nor the open app looks by itself; "Check for Updates…" still
does).

Why a compiled program and not a shell script: it runs at every `duckdb`. Measured on the
build Mac (`duckdb --version`, 300 runs each, alternating, no check due), median:

| | median | added |
| --- | --- | --- |
| the CLI itself | 27.0 ms | |
| through a `#!/bin/sh` script doing the same | 39.3 ms | +12.2 ms |
| through the compiled program (signed, as shipped) | 34.1 ms | +7.1 ms |

(The script was measured against the unsigned program in an earlier round: CLI 27.1, script
39.3, program 34.9 ms. The very first run of a fresh copy takes about 1.2 s either way: macOS
checks the signature of the 135 MB CLI once.)

Starting any program costs about 5.5 ms on that Mac (`/usr/bin/true`; it runs endpoint
security software), `/bin/sh -c :` about 11.7 ms: the added time is the price of one more
program start, and the script pays for a shell on top. In its own windows the app runs the
CLI, not this program (the app looks for updates itself).

**Updates.** The standard Sparkle set-up of an app that stays open
(`SPUStandardUpdaterController`): Sparkle looks at the feed on its own schedule, once a day,
and at launch if the last look is longer ago than that; "Check for Updates…" in the DuckDB
menu looks at once. If there is a newer version, Sparkle's standard window offers it;
versions the user skipped stay skipped. Updates are EdDSA-signed: the archive's signature in
the feed is checked against `SUPublicEDKey` in the installed app, and the new app must also
carry the same Developer ID. System profiling is off, and the app sends nothing but the feed
request.

- **An update is never installed without being asked.** Installing relaunches the app, and
  that ends what runs in its windows. So `SUAllowsAutomaticUpdates` is off in `Info.plist`:
  Sparkle neither downloads nor installs by itself, and its window has no "Automatically
  download and install updates in the future" box. The person at the window chooses "Install
  Update" and then "Install and Relaunch"; `release/preflight.sh` refuses a bundle in which
  this is otherwise. (`SUEnableAutomaticChecks` is on: looking is automatic, installing is
  not.)
- *After "Install and Relaunch"* the windows close, their DuckDBs end (without the app's
  own question about running sessions: the person has just asked for the relaunch), and the
  new version starts with one new window.
- *The last window is closed while Sparkle's window is up:* the app stays until that is
  over, then quits.
- An app that stays where it was downloaded to ("Not Now") runs translocated or from the
  read-only image. It works there; Sparkle cannot update it there (for its own checks it
  says so in the log only).
- To turn the automatic look off: `defaults write org.duckdb.DuckDB SUEnableAutomaticChecks
  -bool false`.

**Version.** The app has a version of its own; it is not the version of the DuckDB inside.
Both are in `release/release.env`, and one script stamps them: `release/set-version.sh`.

- `APP_VERSION` (`0.1.0`) becomes `CFBundleShortVersionString`: what people see, in the About
  panel, in Settings, in Sparkle's window, in the names of the disk image and the archive and
  in the release tag (`v0.1.0`). Raised by hand for every release; a version is released once.
- `APP_BUILD` (`18`) becomes `CFBundleVersion`: what Sparkle compares with `sparkle:version` in
  the feed, and nothing else. One running number, up by one with every release, never set
  back, whatever happens to `APP_VERSION` or to DuckDB.
- Which DuckDB is inside is neither: it is what was fetched at build time (next section),
  recorded in the bundle (`Resources/duckdb-source.json`) and shown beside the app's version.

Up to build 17 the version was the DuckDB version and the build was that plus a counter
(`2.0.1`, `2.0.1.17`). The running number carries on from the counter: the first release
with a version of its own is `0.1.0`, build `18`. For Sparkle `18` is newer than `2.0.1.17`
(it compares number by number from the left, and 18 is more than 2), `19` is newer than `18`,
and `2.0.1.17` is not newer than `18`; `0.1.0.18`, the version with the build behind it, would
have been *older* than `2.0.1.17`, which is why the build is a plain number. Sparkle's own
comparator says so:

```sh
F=.build/arm64/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64
swiftc -F $F -Xlinker -rpath -Xlinker $F release/sparkle-compare.swift -o /tmp/sparkle-compare
/tmp/sparkle-compare 2.0.1.17 18  18 19  18 2.0.1.17
```

Before anything is built, and again on the built app, `release/check-published.sh` fetches
the published feed and refuses a build that is not above the published one, or a version
that is not above the published one (it would be released twice under one tag). What
Sparkle's window says at the step from the old scheme is "DuckDB 0.1.0 is now available
(you have 2.0.1)": the lower number is correct, and the release notes of 0.1.0 say why.

## The DuckDB CLI: where it comes from

`scripts/fetch-duckdb.sh` gets the CLI the way DuckDB's own installer does
(`curl https://install.duckdb.org | sh`, source `duckdb/duckdb-install-scripts`):

- the version is the latest stable one, read from
  `https://duckdb.org/data/latest_stable_version.txt`, unless `DUCKDB_VERSION=X.Y.Z` is set;
- the binary is `https://install.duckdb.org/v<version>/duckdb-cli-osx-universal.tar.gz`
  (`duckdb_cli-osx-universal.gz` for 1.x). If a version has no universal build, the `osx-arm64`
  and `osx-amd64` builds are fetched and joined with `lipo`.

No DuckDB version and no checksum are pinned in this repository. A download is trusted only
after these checks, all made before the binary is run or bundled:

- its code signature is valid and is a Developer ID signature of DuckDB's team `7NCTQWA3HA`
  (checked as a code requirement against the certificate chain, for each architecture);
- it has both architectures;
- `duckdb --version` reports the version that was asked for.

Each download is unpacked in a new directory of its own, and only the member `duckdb` is taken
from an archive. What was used is recorded: `build/duckdb/<version>/source.json`, copied into
the bundle (`Resources/duckdb-source.json`) and into `dist/manifest-macos.json` and
`dist/release-macos.json`: version, how it was chosen, each URL with the SHA-256 of what it
served, the SHA-256 of the binary.

The CLI is signed again as part of the bundle (same team, hardened runtime, secure timestamp),
keeping its one entitlement, `com.apple.security.cs.disable-library-validation`, which DuckDB
needs to load extensions under the hardened runtime. `release/sign-app.sh` fails if the
entitlements differ after signing.

### The engine inside the app

The app's own (non-terminal) windows run DuckDB inside the app's process. For that the same
script fetches, for the same version as the CLI, what DuckDB's installer calls the `static`
component: `duckdb-static-libs-osx-arm64.tar.gz` and `duckdb-static-libs-osx-amd64.tar.gz` from
`https://install.duckdb.org/v<version>/` (there is no universal archive). From each it takes
the engine (`libduckdb_static.a`), the extensions the official CLI links as well
(core_functions, autocomplete, icu, json, parquet), what `INSTALL` and `LOAD` need
(`libduckdb_loadable_extensions.a`, `libduckdb_httplib.a`) and three headers (`duckdb.h`,
`duckdb_v2.h`, `duckdb_static_extension.h`), joins the libraries with `lipo`, and leaves them in
`build/duckdb/<version>/engine`, with `build/engine` pointing at the version fetched last
(`Package.swift` reads that; without it the build stops with
"'run-scripts-fetch-duckdb-first.h' file not found": a header the script writes beside
DuckDB's, named after what to do).

These archives carry no signature, so less can be checked than for the CLI: that every
expected member is there once and is a plain file, that both archives have the same headers,
that each library has its architecture, and that a three-line C program linked against the
engine reports the version that was asked for. `swift test` checks that again for the package
(`duckdb_library_version()` against `build/engine/source.json`), and `scripts/build-app.sh`
asks the finished executable (`DuckDB --engine-check`: no window; prints the engine's version
and runs one query) and refuses a bundle whose engine is not the bundled CLI's version. URL
and SHA-256 of both downloads are in `build/duckdb/<version>/engine/source.json`, copied into
the bundle as `Resources/duckdb-engine-source.json`.

**https and S3 in the engine.** The app's engine reads `https://`, `s3://` and the like out of
the box, without an extension being downloaded first: DuckDB's httpfs extension is linked
into it. DuckDB's installer has httpfs only as a loadable extension, and a loadable extension
cannot be shipped inside a notarized app (`codesign` refuses the file, "main executable failed
strict validation", because DuckDB's own signature sits behind the Mach-O part). So
`scripts/fetch-duckdb.sh` has it built from source by `scripts/build-httpfs.sh`, once per
DuckDB version (about six minutes; needs `brew install cmake ninja`), and puts three more
libraries beside the engine's:

- `libhttpfs_extension.a` from github.com/duckdb/duckdb-httpfs at the commit that the DuckDB
  sources of the resolved version name for it (`.github/config/extensions/httpfs.cmake`: the
  commit DuckDB's own httpfs of that version is built from; for 2.0.1 `f71cfdb4bf`). It is
  built with DuckDB's own build system from the source archive of that version's tag; only
  headers of DuckDB are used, nothing of the engine is compiled from them. No pin: a DuckDB
  bump brings its httpfs along. If the sources do not name one, or it does not build, the
  fetch fails and says so: the app is not built without httpfs.
- `libssl.a` and `libcrypto.a`, OpenSSL (hashing and encryption inside httpfs). Its version
  and SHA-256 are pinned in `scripts/build-httpfs.sh` (3.5.9), the one pin of the engine;
  bump it deliberately, like Sparkle and SwiftTerm.
- libcurl, with which httpfs makes its requests, is the system's (`/usr/lib/libcurl.4.dylib`):
  nothing of curl is in the app, and certificates are checked against the system's trust
  (`swift test` asks four hosts with bad certificates and is refused by each).

Every input (URL, commit, SHA-256) and the tools used are recorded in
`build/duckdb/<version>/httpfs/httpfs-source.json`, copied into the bundle as
`Resources/duckdb-httpfs-source.json`; the licences of httpfs and OpenSSL are in
`Resources/Licenses`. `duckdb_extensions()` in the app reports httpfs as built in
(`STATICALLY_LINKED`), and `scripts/build-app.sh` refuses a bundle whose engine does not. The
bundled command line client is the official binary and installs its own httpfs on first use,
as always.

Because of the engine, the app's executable is signed with one entitlement of its own,
`com.apple.security.cs.disable-library-validation` (`release/DuckDB.entitlements`), like the
CLI and for the same reason: `LOAD` of an extension is a `dlopen` of a file that DuckDB's
build signed ad-hoc, without a Team ID, and the hardened runtime refuses such a file unless
library validation is off for the process. Measured with a copy of the engine signed with the
hardened runtime: without the entitlement `LOAD tpch` fails in `dlopen` ("code signature ...
not valid for use in process"), with it the extension loads. `release/sign-app.sh` fails if
the app ends up with any other set of entitlements.

**One library.** On the Mac the engine is not linked into the executable: the archives above
(DuckDB's, httpfs with OpenSSL, fts) are linked once, whole, into one universal dynamic
library, `build/engine/lib/libduckdb-app.dylib` (`scripts/build-duckdb-dylib.sh`, which
`scripts/fetch-duckdb.sh` runs at its end; nothing is compiled, it takes a few seconds). It
exports DuckDB's public C API and nothing else (every symbol begins with `duckdb_`), and
its install name is `@rpath/libduckdb-app.dylib`. `CDuckDB` links against it, so everything in
the package does: development builds and tests load it from `build/engine/lib` (an rpath that
`Package.swift` adds), the bundle has it in `Contents/Frameworks`, where the app's executable
and the Quick Look extension both find it. `scripts/build-app.sh` takes every rpath that
points out of the bundle off what it puts in; `release/sign-app.sh` signs the library first,
with the app's identity (under the hardened runtime a process loads only code of its own
team); `release/preflight.sh` checks that it is there, universal and loaded. The library is
about 52 MB per architecture; the executable is that much smaller. On Linux the archives are
linked statically, as before.

**Query results on disk.** The engine keeps the rows of query results in DuckDB files of its
own, the result stores, under `~/Library/Caches/org.duckdb.DuckDB/results`: that is what lets
a grid scroll through a hundred million rows. By default a store lives as long as its window
and is deleted when the window closes (`results-<pid>-<uuid>.duckdb`). When the window asks
for it (`InstanceOptions.resultStoreKey`), results of statements that were run are kept in a
store that outlives the app (`store-<hash>.duckdb`, with a `.json` beside it that names the
database it belongs to and when it was last opened), so that earlier results can be shown
again after a restart. Such results stay on disk until they are disposed of, their store is
removed (stores not opened for 30 days, stores of databases that no longer exist and what a
crashed process left behind are removed at launch; "clear all" removes every one), or the
system empties the Caches directory. A store that is damaged or was written by a newer DuckDB
is deleted and started empty; one that another copy of the app holds is left alone, and the
window works with a store of its own.

`ARCHITECTURE.md` describes the modules behind those windows and the contract between them.

### Quick Look

`Contents/PlugIns/QuickLook.appex` (`org.duckdb.DuckDB.QuickLook`) is a Quick Look preview
extension with a view of its own (`QLPreviewingController`; no web view, no HTML). Pressing
Space in the Finder shows

- for a **Parquet file** its first 1,000 rows as a table, the columns' names and types, the
  row and column counts from the file's metadata and its size; a file that cannot be read
  shows a sentence;
- for a **SQL file** its text, laid out by the app's formatter with the standard options of
  Format SQL and coloured as the editor colours it (DuckDB's colours, light and dark),
  monospaced, to be selected and scrolled; above it the file's name, the number of
  statements and lines and the size. A statement that does not parse, one the formatter is
  known to lay out badly and one longer than 20,000 characters stay as they are written and
  are still coloured. Of a large file the first 256 KB and 5,000 lines are shown, and the
  header says so. Formatting and colouring get two seconds; after that the text is shown as
  written, and if DuckDB does not come back at all, without colours. A file that is not text
  (a zero byte in it, or neither UTF-8 nor UTF-16 with a byte order mark) shows a sentence;
- for a **DuckDB or SQLite database file** its structure and some rows. A first line: the
  file's name, what it is (DuckDB with the storage version and the DuckDB that wrote it;
  SQLite with page size, text encoding, journal mode, and `user_version` and
  `application_id` when set), its size and the number of schemas, tables and views; a second
  line with the number of indexes and the sequences, macros, types (DuckDB) and triggers
  (SQLite) by name, and notes. At the left the tables and views in a list, under their
  schemas when there is more than `main`, each with its row count; at the right, for the one
  chosen, its columns (name, type, primary key, not null, unique, default, generated), its
  indexes and foreign keys, and its first 100 rows in the table view of the Parquet preview.
  A view (and a SQLite virtual table) shows its statement, drawn by the SQL preview, and is
  never run. Shown first is the table with the most rows when every count is known,
  otherwise the first table. A blob is shown as its size and first 16 bytes in hex.

**The targets.** `PreviewSupport`, `ParquetPreview`, `SQLPreview`, `DatabasePreview` (the
reading; no AppKit), `CPreviewSQLite` (the system's SQLite for Swift),
`QuickLookViews` (the three views, their short overview and the controller that hosts
them, `PreviewHostViewController`, which the extension's class is), `QuickLookPreview` (the extension's executable: no `main`,
its entry point is `NSExtensionMain`, a linker flag in `Package.swift`) and `quicklook-check`
(the same reading as a command-line program). SwiftPM alone builds the executable;
`scripts/build-app.sh` makes the `.appex` around it from `Resources/QuickLook-Info.plist`,
stamps it with the app's versions and checks it (identifier under the app's, package type
`XPC!`, extension point `com.apple.quicklook.preview`, the principal class present, the
types declared by the app, no rpath out of the bundle).

**One DuckDB.** The extension links the same `libduckdb-app.dylib` as the app, through the
rpath `@executable_path/../../../../Frameworks`; there is no second copy in the bundle, and
`release/preflight.sh` refuses an extension large enough to hold one.

**The file and its name are hostile input.** Whoever made the file is not the person who
pressed Space.

- The extension is signed with `release/QuickLook.entitlements`: the App Sandbox and read
  access to the file it is shown, nothing else (no network, no other file). The hardened
  runtime is on without exceptions, library validation included. `release/sign-app.sh`
  signs the library first, then the extension with exactly these entitlements, then the
  app, and fails if the extension ends up with any other set.
- Its process registers four of DuckDB's built-in extensions (core_functions, parquet, icu,
  autocomplete) and none of the others the library holds: httpfs, json, fts and the code
  that installs and loads extensions do not exist in it.
- Parquet: a database in memory; the one file is allowed, through a symbolic link of the
  preview's own in a scratch folder, so that the file's name never reaches DuckDB; external
  access off; the configuration locked; three fixed statements with the path as a bound
  value, columns by position, values cast to text and cut by DuckDB; a time limit of five
  seconds; the scratch folder removed afterwards (and what a killed process left, by the
  next one).
- SQL: **the file's text is never run.** It reaches DuckDB through four calls and no others:
  `duckdb_v2_tokenize_sql` (the tokenizer), `duckdb_v2_parse_sql` (the parser; of a parsed
  statement only its type is read, then it is destroyed), and two fixed statements that take
  the text as a bound VARCHAR value, `SELECT duckdb_format_sql(?, MAP {...})` and
  `SELECT ... FROM sql_tokenize(?)`. No call that prepares or executes ever sees a statement
  of the file. Around that, should it ever fail: both DuckDB instances are in memory, with
  external access off, the local file system disabled, no spilling to disk, no installing or
  loading of extensions and a locked configuration. The file's name is used for the header
  line and goes nowhere else. Direction overrides in the text (which can make a line read in
  another order than it is written in) are shown as replacement characters.

- Database files: what a file is, is read from its first bytes ("SQLite format 3" at the
  start; "DUCK" at offset 8), never from its name; anything else shows "not a DuckDB or
  SQLite database".
  - **DuckDB**: the file is opened by the one DuckDB as a read-only database, through a
    symbolic link of the preview's own (so the catalog is always called `preview` and the
    file's name never reaches DuckDB), with no temporary directory, no installing or loading
    of extensions, 512 MB and two threads; the first two statements turn external access off
    and lock the configuration (DuckDB then allows itself the file and its write-ahead log
    and nothing else). The structure comes from the catalog functions; row counts are the
    catalog's estimates, nothing is counted. Rows come from one fixed statement with the
    quoted name as a bound value, values cast to text and cut by DuckDB; a name that is not
    a table in the catalog is refused, so a view's query never runs; generated columns are
    listed and not computed. Five seconds, then an interrupt.
    A write-ahead log beside the file is replayed in memory (the file and the log stay as
    they are, byte for byte). Where the log may not be read (the sandbox grants the one
    file), the file alone is shown through a clone of it in the scratch folder, with a note
    that it is the state of the last checkpoint. A file another program has open for writing
    says "open in another program" at once; an encrypted one says so; one of a storage
    version this DuckDB does not read says which version it has and which are read.
  - **SQLite**: the system's library, never DuckDB. `file:` URI with `mode=ro&immutable=1`
    (no lock taken, no journal or log read or made: a file in WAL mode shows the state of
    the main file, with a note when a log is beside it); defensive mode on; trusted schema,
    views, triggers, double-quoted strings, extension loading and the FTS tokenizer hook
    off; every virtual-table module dropped; no attaching; limits on lengths; an authorizer
    that allows SELECT, reading columns, four pragmas and six built-in functions and denies
    everything else; no memory mapping; a progress handler as the time limit. The structure
    comes from the schema table and pragmas; a malformed entry in the schema is skipped.
    Rows are counted (SQLite keeps no count) only within a quarter of a second for the whole
    file, ended by an interrupt: 20 million narrow rows took 58 ms, 1.5 million rows of 1 KB
    229 ms, so small and narrow tables have a count and a large wide one has none. Nothing
    else reads more than the first rows of the chosen table. Stored generated columns are
    read; virtual ones are listed and not computed.
  Selecting another table opens the file again: nothing stays open while a preview shows.
  Older systems: the app runs on macOS 13 and later, whose SQLite is older than this Mac's
  (by the marks in the SDK's `sqlite3.h`, macOS 13 has SQLite 3.37 to 3.39, and macOS 14
  has 3.40 or later only from 14.2). Everything the reader uses is in SQLite 3.31 or
  earlier (the head comment of `SQLiteFileReader.swift` lists each with its version), with
  one exception, `octet_length()` of 3.43, which tells a value's size without reading it.
  Which of the two is used is decided when the file is opened, by
  `sqlite3_libversion_number()`: an older library is never given a statement with
  `octet_length`, and `length()` stands in. The preview is the same but for one case: a
  table with a text value over 4 MB in its first 100 rows shows "a value in them is too
  large" in place of its rows (its columns and the rest stay), where a newer library shows
  the rows with that one cell left out. A blob of any size is no trouble on either. A
  library that did not know one of the safety settings would give a sentence and no
  preview; none of macOS 13 or later is such a library.

**The checks.** `quicklook-check --db-lockdown` (in every build) makes a DuckDB and a SQLite
file with views, a trigger, a virtual table and computed columns that would leave a mark if
they ran, previews both, and then runs two lists of statements (writing, attaching, reading
other files, loading, changing settings) on the previews' own connections: each must be
refused, no file may change or appear. `quicklook-check --db-damage <rounds> [seed]` damages
both kinds of file at random (bytes flipped, pages zeroed or swapped, cut short, header
fields changed) and previews each: a preview or a sentence, never a crash or a hang, with
the peak memory printed.
`swift test --filter QuickLookTests` has the tests of the previews, among
them a file of 46 statements that write, read, attach, install, load and change settings:
after its preview no file exists that was not there before, and the locked database (its
catalog, its settings, its secrets, its variables) is what it was. In the test process the
app's engine has registered every extension, so that only DuckDB's configuration stands
between a statement and the outside; `scripts/build-app.sh` runs the same in a process that
registers what the extension registers (`quicklook-check --lockdown <file.parquet>` and
`quicklook-check --sql-lockdown`) and fails the build if anything ran or was left behind.
`quicklook-check <file>` says what a preview of a file would show, and
`quicklook-check --render <file> <out.png> [--dark]` draws it, without Quick Look.

**Which files.** Neither format has a type of the system's: without a declaration a `.sql`
file has a dynamic type, which no extension can claim. (Database files: below.) The app's
`Info.plist` therefore imports two types, `org.apache.parquet` (`.parquet`) and `org.iso.sql` (`.sql`; it conforms
to `public.source-code`, so the file stays text for every other program), and the extension
lists them in `QLSupportedContentTypes`, together with the identifiers under which other
apps declare `.sql` (`com.barebones.bbedit.sql-source`, `com.sequel-ace.sequel-ace.sql`,
`org.vim.sql-file`, `org.n8gray.structured-query-language-source`, `com.oracle.sql`): where
such an app is installed, a SQL file may carry its type instead of ours. Two things are the
system's to decide and cannot be settled here: which type a `.sql` file gets when several
apps declare one (an app that exports a type wins over those that import one), and which
extension previews a type that several claim (System Settings > General > Login Items &
Extensions > Quick Look lists them and lets the person switch each off).

Database files: `.duckdb` is the app's own exported type, `org.duckdb.database`. The system
has no type for a SQLite file and no installed program was found to declare one (DB Browser
for SQLite lists endings only), so the app imports `org.sqlite.sqlite3` (`.sqlite`,
`.sqlite3`, `.db3`, `.sqlitedb`) and, for the two endings that several formats share,
`org.duckdb.database-file` ("Database File": `.db`, `.ddb`). Both are imports, so a program
that exports a type for one of these endings keeps it, and the files then get that
program's preview or none from us. The extension lists the three; it does not list
`public.database`, which would be every program's databases.

**A preview has the size it is given.** The Finder shows a preview not only in the Quick
Look panel but in its preview pane (View > Show Preview) and in the last column of the
column view, in a box of some 200 points each way. Two things follow, both in
`QuickLookViews`:

- No preview says how large it wants to be. A view controller's `preferredContentSize` is
  not a wish: AppKit holds the controller's view to it, also a child's inside a parent, in
  a window of any size. The previews used to set one (900 by 560 points for a database),
  and hosted in a view of 200 by 190 they stayed 900 by 560: what shows of that is a
  corner, for a database with a few tables the empty end of its list. That is what
  `quicklook-check --pane` showed for the code of 0.1.12, and it is the likely reason the
  pane was an empty box. The previews now keep that size in `idealSize`, which nobody is
  held to. The full layout itself follows its root view's size as a wish below the
  priority a window is sized with, and is clipped where it does not fit, so that no line of
  text or list makes the view larger than it is given.
- Below 480 points of width or 320 of height (`PreviewSizing`) a preview shows a short
  overview in place of its full layout, and changes between the two when its size does
  (`viewDidLayout`). A database: "DuckDB database · 4 tables · 2 views", then the tables
  with their row counts, the one with the most rows first where every count is known, then
  the views. A Parquet file: "3 rows × 3 columns", then the columns with their types. A
  SQL file: its first lines, monospaced at 10 points, in the editor's colours. A file that
  cannot be read: its sentence. What has no room is counted in a last line, "and 3 more".
  The overview is one view that draws its lines itself (`CompactOverviewView`): no table
  whose rows have yet to be made, only whole lines, a long one ending in an ellipsis, the
  system's small text size. VoiceOver is given all of it as one text, the lines without
  room included, and only of the face that shows. The reading is the same as for the full
  layout, with the same limits and the same lockdown; only what is drawn differs.

`quicklook-check --pane <file> <out.png> [--width n] [--height n] [--dark]` hosts a preview
as the extension does, in a view of that size (200 by 190 without more), says which face
shows and what the overview's lines are, and writes a picture.
`Tests/QuickLookTests/CompactPreviewTests.swift` does the same at 200 by 190, 260 by 240
and 320 by 400 points. The extension's line in the log now ends with the size of the view
and says when the short overview was shown, which is how a pane in a real Finder can be
told from here: no test can ask the Finder itself.

A content icon in the Finder's icon view would be another extension point (a thumbnail
extension, `QLThumbnailProvider`, a second `.appex` with the same sandbox); there is none.

**Trying it.** The system takes up an app's extensions when the app is first opened (a copy
in `/Applications`, started once), and an extension is only loaded from a signed bundle.
Then: select a `.parquet` and a `.sql` file in the Finder and press Space;
`pluginkit -m -p com.apple.quicklook.preview -v` lists the extension, and
`log show --last 1m --predicate 'subsystem == "org.duckdb.DuckDB.QuickLook"'` has a line per
preview (counts and milliseconds, never a name or content). None of this can be done in a
home folder of its own, which is why the tests and the build's checks work on the libraries.

## Building

Needs macOS with the Command Line Tools (Swift 6; no Xcode) and network access for the
downloads (DuckDB, Sparkle, SwiftTerm).

```sh
scripts/build-app.sh                          # build/DuckDB.app, latest stable DuckDB, ad-hoc signed
DUCKDB_VERSION=2.0.0 scripts/build-app.sh     # a particular DuckDB
open build/DuckDB.app
```

Each architecture is built with SwiftPM on its own (`swift build --arch ...`) and the two are
joined with `lipo`. macOS 13 is the minimum because that is the lowest target for which this
toolchain links an x86_64 Swift binary (the CLI itself would run on 11, Sparkle on 10.13,
SwiftTerm on 10.15).

**SwiftTerm** (https://github.com/migueldeicaza/SwiftTerm, MIT) is pinned to **1.11.2**, which
is not the newest release, for one reason: it is the newest that builds with the Command Line
Tools alone. From 1.12.0 on (up to 1.20.0, the newest when this was written) the package has
a Metal shader among its resources, SwiftPM compiles it with `metal`, and only Xcode has that
program ("unable to spawn process 'metal'"). The app does not use the Metal renderer at all.
What was tried, should a newer SwiftTerm be wanted:

- 1.20.0 does build with the Command Line Tools under `swift build --build-system native`
  (which copies the shader instead of compiling it), plus `-Xswiftc -target -Xswiftc
  x86_64-apple-macosx13.0` for the Intel slice. That build system is deprecated ("will be
  removed in a future release"), and `swift test` runs no tests under it here. Not used.
- The 1.99.x tags (previews of SwiftTerm 2) leave the shader out of the package's resources
  again; they were not tried.
- With Xcode installed, any version builds.

What 1.11.2 lacks that later versions have, as far as the app is concerned: an overlay scroll
bar (the window always shows a narrow scroll bar track at its right edge), and fixes listed in
SwiftTerm's history after February 2026. Two of its quirks are worked around in
`TerminalWindow.swift` (the column count after a change of text size; the derived 256-colour
palette, see "The window").

Tests:

```sh
swift test                                                               # the app's logic, the pseudo-terminal
cd release && ../.venv-release/bin/python -m unittest discover -s tests -t .   # feed, disk image layout
```

`swift test` covers everything in `Sources/LauncherCore`, which has no user interface: when
to offer the move, the move itself (into temporary folders), what the shell reports, the
three PATH cases, the startup file per shell, writing the block (once, replaced in place,
through a symbolic link), and the texts of the alerts. It compiles
`Sources/duckdb-path/duckdb-path.c` and runs it in a stand-in app, with and without a
pseudo-terminal: arguments, input and exit status pass through; no check without a terminal,
one at a terminal, none again within 24 hours, none with `DUCKDB_APP_NO_UPDATE_CHECK`.

And what is behind a window, without the window (`Tests/LauncherCoreTests/TerminalSessionTests.swift`):

- a program on a pseudo-terminal: its output and its end, a real and controlling terminal
  in the foreground, a session of its own, no inherited descriptors, environment, arguments
  and directory as given, typed input, a 256 kB paste, the window size and SIGWINCH, Ctrl-C,
  Ctrl-D, exit status and signal, a program that ends at once, one whose child keeps the
  terminal, hang-up and the kill after the grace period, a program that cannot be started;
- the login shell's environment, asked of the real zsh and bash with home directories of
  their own: `.zprofile` and `.zshenv` are read, `.zshrc` is not; a startup file that waits
  for the keyboard, one that takes too long (given up on after the timeout), a broken one, an
  unknown shell;
- the settings (defaults, persistence, the bounds of the text size, System/Light/Dark), the
  rules of the question before closing and its "Do not ask again", and DuckDB's colours;
- **the real DuckDB**, the CLI that `scripts/fetch-duckdb.sh` left in `build/duckdb/<version>`
  (run in place, with a home directory of its own; skipped when it is not there): a query
  and its result with box drawing and UTF-8, colours, `.quit` and Ctrl-D, Ctrl-C interrupting
  a running query with the prompt coming back, a statement over several lines, the up arrow,
  a wide table following a narrower window, pasted lines, the hang-up, and the exit status 1
  after a failed statement that `SessionEnd` allows for;
- the way from the program to the window (`OutputPathTests.swift`): 300,000 lines and half a
  megabyte of binary through a slow window, byte for byte; Ctrl-C while output floods; when
  the window shows what has arrived (`DisplayPacing`); the environment request that begins
  before the first window;
- the terminal emulation without a view (`TerminalEmulationTests.swift`; SwiftTerm is a
  dependency of the tests for this): the questions DuckDB asks at start are answered; none
  of 21 ways of making a terminal report something back (titles, DECRQSS, answerback,
  colours, the clipboard, checksums) returns text the program chose, also when the
  sequences arrive cut in two anywhere; nonsense does not bring it down; the database
  name read off DuckDB's prompt, also from the real DuckDB after `USE`; the numbering of
  windows of the same name;
- tabs (`SettingsTests.swift`): close requests that arrive together are one question, what a
  press of the close button means, a quit for an update and after one that failed.

What the tests cannot see is the window itself: keys, the mouse, drawing. For that, see the
next section.

(`release/release-local.sh` creates `.venv-release` from `release/dmg/requirements.txt`,
pinned by hash, and runs the tests. With the system `python3` the tests that write a
`.DS_Store` are skipped.)

The icon: `Resources/AppIcon.icns` is committed. It is made by `scripts/make-icon.sh` from the
official DuckDB icon in `ThirdParty/logo/` (source recorded in `ThirdParty/logo/README.md`).

## duckdb-ask on Linux

`duckdb-ask` is the Ask agent as a command-line program: the app's `DuckDB --ask` and
nothing else (one implementation, `Sources/AskCommandLine`; the same options, the same
printed lines, the same `--json`), built from the targets that do not need AppKit. It is
there so that evaluation rounds of the local model can run on a Linux host with a GPU
instead of on a laptop. It builds on a Mac too (`swift build --product duckdb-ask`).

State on 29 November 2026: built and run on both. On the Mac it prints the same as
`DuckDB --ask`, byte for byte, for the same conversation. On Linux (Ubuntu 22.04, an A10G)
it was built with `scripts/build-linux.sh`, the tests were run (below), and conversations
about CSV files, a folder and a zip were answered with the 9B model, all layers on the GPU.

**The host.** x86_64, Ubuntu 22.04, an NVIDIA GPU with the CUDA toolkit 12.x (`nvcc`; without
it the helper is built for the processor only). Wanted from apt, and already there on the
GPU images: `build-essential cmake git curl gnupg python3 perl pkg-config unzip tzdata
libcurl4`; and `libarchive-tools` for archives, `zip` for the tests. Nothing else is
installed into the system and the build needs no sudo: the Swift toolchain is unpacked into
the checkout. (The toolchain keeps caches of its own in `~/.swiftpm` and `~/.cache`.)

**The sources** come from a Mac checkout, without what does not belong on the host (anything
local to the Mac, build results), and with the documentation
pack, which is built on the Mac (`scripts/build-docs-pack.sh`) and copied as it is:

```sh
rsync -a --delete --exclude '/.local/' --exclude '/build/' --exclude '/.build/' \
      --exclude '/release/' --exclude '/dist/' --exclude '/.git' --exclude '.venv-release/' \
      --exclude '*.gguf' --exclude '*.pem' --exclude '*.p8' --exclude '*.p12' --exclude '*.key' --exclude '.env*' \
      ./ <host>:duckdb-ask/src/
rsync -a build/knowledge/docs.duckdb <host>:duckdb-ask/src/build/knowledge/
```

**The build**, on the host, in `~/duckdb-ask/src`:

```sh
scripts/build-linux.sh          # all of it: toolchain, engine, llama, build
scripts/build-linux.sh test     # the tests that run on Linux (TEST_FILTER=... for fewer)
```

Everything is pinned and checked like the Mac's inputs, and stays under `build/`:

| Step | What | Pinned by |
| --- | --- | --- |
| `toolchain` | Swift **6.4.3** for Ubuntu 22.04, swift.org's tarball, into `build/linux/toolchain` | the version; its PGP signature must be a good one of swift.org's "Swift 6.x Release Signing Key" (fingerprint in the script); the SHA-256 of what was unpacked is written to `build/linux/toolchain/source.json` |
| `engine` | DuckDB **2.0.1** (the Mac engine's version; `DUCKDB_VERSION` for another): DuckDB's official `duckdb-static-libs-linux-amd64.tar.gz`, which for Linux has httpfs and fts in it; OpenSSL static, as on the Mac; the system's libcurl | SHA-256 of the archive for the pinned version; OpenSSL's version and SHA-256 are the ones in `scripts/build-httpfs.sh`; a linked program must report the version |
| `llama` | `llama-server` of llama.cpp, with CUDA, into `build/llama/out/linux-x86_64` | tag and SHA-256 are the ones in `scripts/build-llama.sh`; the same switches off (no web UI, no HTTPS, no download of its own). Two differences from the Mac's, because it is built on the machine it runs on: CUDA instead of Metal, with the kernels for the GPU that is there only (for every GPU generation they take over two hours to compile), and the processor's own instructions (`GGML_NATIVE`) |
| `build` | `swift build -c release --product duckdb-ask`, put together in `build/linux/duckdb-ask` | – |

`JOBS` (default 4) is the number of parallel compile jobs; everything compiles under `nice`.
On Linux the package is `duckdb-ask` and the portable targets only: Sparkle and SwiftTerm
are not fetched. (SwiftPM then takes their pins out of `Package.resolved` in the host's
copy; that change is not to be brought back.)

**Running.** `build/linux/duckdb-ask/` holds the program, `llama-server` and `Assistant/`
(the cheat-sheet and the documentation pack), which is where the program looks first; it
can be copied elsewhere as a folder. A model file is named with `--model` (weights are
never part of the repository; the catalogue in `Sources/AssistantLlama/LlamaModelLibrary.swift`
has each file's Hugging Face address and SHA-256):

```sh
build/linux/duckdb-ask/duckdb-ask "Which country has the most cities in ~/cities.csv?" \
    --then "And the fewest?" \
    --model ~/duckdb-ask/models/Qwen3.5-9B-Q4_K_M.gguf \
    --cache ~/duckdb-ask/cache --json ~/duckdb-ask/run/answer.json
```

The options are the app's (`--then`, `--database`, `--model`, `--rows`, `--steps`,
`--pipeline`, `--json`, `--json-rows`; see the head of `Sources/AskCommandLine/AskCommand.swift`),
and five that say where things are. Each is an environment variable as well:

| Option | Environment | What | Without it, on Linux |
| --- | --- | --- | --- |
| `--model <file.gguf>` | `DUCKDB_APP_MODEL_PATH` | the model to answer with | the first model found in the models folder |
| `--models <folder>` | `DUCKDB_APP_MODELS_DIR` | a folder of GGUF files | `$XDG_DATA_HOME/duckdb-app/Models` (`~/.local/share/duckdb-app/Models`) |
| `--llama-server <file>` | `DUCKDB_APP_LLAMA_SERVER` | the helper | `llama-server` beside the program |
| `--knowledge <folder>` | `DUCKDB_APP_ASSISTANT_RESOURCES` | the folder with `duckdb-cheatsheet.md` and `docs.duckdb` | `Assistant/` beside the program |
| `--cache <folder>` | `DUCKDB_APP_CACHE_DIR` | where a run writes: the helper's pid file, the results' scratch files, unpacked archives | `$XDG_CACHE_HOME/duckdb-app` (`~/.cache/duckdb-app`) for the pid file, the temporary folder, `~/.cache` |
| `--gpu-layers <n>` | `DUCKDB_APP_GPU_LAYERS` | how many of the model's layers go on the GPU | all of them, as in the app |

Nothing on Linux is looked for or written under `~/Library`. `~` in a question is `$HOME`.
`CUDA_VISIBLE_DEVICES` and `LD_LIBRARY_PATH` are handed on to the helper; with
`--gpu-layers 0` the helper is started without seeing a GPU at all (a helper built with CUDA
otherwise takes some of the GPU's memory even when it computes on the processor). What the
agent does is the same as on the Mac: the same prompts, the same limits (8 statements and
180 seconds a question, counted in wall time), the same engine version.

Two things are the system's. Archives the agent is asked about are unpacked with
`/usr/bin/bsdtar`: on Ubuntu the package `libarchive-tools` (`sudo apt-get install
libarchive-tools`); without it an archive is said to be one that cannot be unpacked. And
DuckDB's http(s) and s3 requests go through the system's libcurl, which on Ubuntu 22.04 is
too old for them: DuckDB 2.0.1's httpfs sets an option that libcurl has from 7.85 on, 22.04
has 7.81, and every such request ends in "Failed to set curl option 10318". **On Ubuntu
22.04 the agent can therefore not read remote files** (local files, folders and archives are
not affected; Ubuntu 24.04 has libcurl 8.5). Not solved here: it needs either a newer host
or a libcurl built for the program, which would be a new third-party source.

The first load of a model after the host started (or whenever its file is not in the
system's file cache) is slow on a cloud disk: the helper maps the file and it arrives in
small pieces. Measured on the A10G host: 480 seconds, which is longer than the helper is
given to start (180); with the file in the cache, 2.4 seconds. Read it once before a round:
`cat ~/duckdb-ask/models/*.gguf > /dev/null` (42 seconds for the 9B).

**The tests on Linux** (`scripts/build-linux.sh test`): everything about asking passes
(`AssistantTests`, `AssistantLlamaTests`, `SHA256FallbackTests`, and in `WorkbenchTests` the
Ask suites with the archives; `zip` must be installed for those). What fails there, and why:

- seven tests of `DuckDBEngineTests` that make an http(s) request (the libcurl above), and two
  that need the DuckDB command line client beside the engine (it is not fetched on Linux);
- in `WorkbenchTests`, `theKeysStayInsideTheText` (the editor's keys on text with emoji and
  a byte order mark: Foundation on Linux counts such text differently) and
  `aCopyIsWrittenPageByPageOffTheMainThreadWithProgressALimitAndAStop` (it expects the main
  actor on the main thread, which the test runner on Linux does not give): the editor and the
  grid, which `duckdb-ask` does not use;
- tests with a time limit, when the host is busy.

What had to differ for Linux is small and is all behind `#if canImport(Darwin)`: the helper's
process and socket calls and where its files are (`LlamaHelper.swift`, `LlamaRuntime.swift`),
starting a child process with no signal blocked (else it cannot be asked to end),
reading the helper's answer line by line where Foundation has no `URLSession.bytes`
(`LlamaClient.swift`), SHA-256 where there is no CryptoKit (`Sources/SHA256Fallback`: our own
lines, held against CryptoKit by a test on the Mac; no package was added), free disk space,
a file's modification time and `F_FULLFSYNC` in the engine and the session store. And the
link (`Package.swift`): the toolchain's lld, told to keep the sections Swift reads at run time.

## Releasing

One command, on a Mac that has the signing identity and the keys (see the head of the script):

```sh
release/release-local.sh
```

It refuses a dirty working tree (`--allow-dirty` overrides), fetches and checks the CLI, runs
the tests, builds the universal app, stamps version, feed and key, checks the bundle
(`release/preflight.sh`), signs inside-out with the hardened runtime and a secure timestamp
(`release/sign-app.sh`; no `--deep`), notarizes and staples the app, signs the update archive
with the Sparkle key and verifies that signature against the key in the app, builds the disk
image (drag-to-Applications layout written straight into `.DS_Store`, without Finder, and
without the `pBBk` bookmark record that makes Finder of macOS 26.2+ drop the background),
signs, notarizes and staples the image, and writes the feed. `--dry-run` does all of it except
notarization.

Result, in `dist/` (not in git):

| file | what |
| --- | --- |
| `DuckDB-<version>.dmg` | the disk image people download: signed, notarized, stapled |
| `DuckDB.dmg` | the same disk image, byte for byte (a copy made when the image is final), under a name that is the same in every release: `.../releases/latest/download/DuckDB.dmg`, where the README's download button points |
| `DuckDB-<version>-macos.zip` | the app, notarized and stapled, as Sparkle downloads it |
| `appcast-macos.xml` | the feed, with the archive's EdDSA signature |
| `manifest-macos.json` | the archive's facts, and which DuckDB is inside and from where |
| `release-macos.json` | summary: tag, files with SHA-256, notarization submission ids |

**Nothing is uploaded.** Publishing is a separate step by hand: create the release named by
`tag` in `release-macos.json` (the app's version: `v0.1.0`) and attach four files: `DuckDB-<version>.dmg`,
`DuckDB.dmg`, the `-macos.zip` and `appcast-macos.xml`; without `DuckDB.dmg` the
download button of the README leads nowhere. (`gh release create <tag> dist/DuckDB-<version>.dmg
dist/DuckDB.dmg dist/DuckDB-<version>-macos.zip dist/appcast-macos.xml`.) The feed
names the versioned zip only; `DuckDB.dmg` is in no feed. Before publishing, `shasum -a 256 dist/DuckDB.dmg
dist/DuckDB-<version>.dmg` must print the same hash twice, the one `release-macos.json` lists for both. The file names are chosen so that a Windows installer can live in the same
release.

Keys and settings:

- `release/release.env`: feed address, download address template, tag template, `APP_VERSION`, `APP_BUILD`,
  Sparkle public key, signing identity. Nothing in it is secret.
- Sparkle private key: in the login Keychain of the release Mac, made with
  `generate_keys --account duckdb-app` (item "Private key for signing Sparkle updates", account
  `duckdb-app`). It is this app's own key and it is not in this repository. **Back it up**
  (`.build/arm64/artifacts/sparkle/Sparkle/bin/generate_keys --account duckdb-app -x <file>`,
  then store the file somewhere safe and delete it): without it no update can ever be signed
  for the apps that are already installed.
- Notarization: `NOTARY_KEY_PATH`, `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID` from the environment or
  from `.local/notary.env` (gitignored). The file may also be one line that
  sources another file with these settings (`. <path>/notary.env`); the release script reads both as
  data and never prints the values.

### Releasing a new version of the app

1. Raise `APP_VERSION` in `release/release.env` (`0.1.0` to `0.1.1`, `0.2.0`, ...: what
   changed for people decides which number moves) and raise `APP_BUILD` by one (`18` to
   `19`; never set it back, also not when the first number of the version goes up).
2. Write `release/notes/<APP_VERSION>.md` (plain text; shown in Sparkle's window). Without
   one the notes say which DuckDB is inside and link to DuckDB's release page.
3. Commit, run `release/release-local.sh`. It first asks the published feed what the last
   release was (`release/check-published.sh`) and stops if the build is not above it or the
   version has been released before; `RELEASE_WITHOUT_FEED_CHECK=1` goes on when the feed
   cannot be fetched (a first release at a new address). A `--dry-run` says what a release
   would be refused for and goes on, so it works on the main line, where `APP_BUILD` is not
   the next release's.

The result is `DuckDB-0.1.1.dmg`, `DuckDB-0.1.1-macos.zip`, build `19`, tag `v0.1.1`.

### A new DuckDB version

Nothing to edit for DuckDB itself: when DuckDB publishes a new stable version,
`release/release-local.sh` picks it up (`DUCKDB_VERSION=X.Y.Z` to choose another), the build
checks that the linked engine and the bundled command line client are that same version, and
the app says "with DuckDB X.Y.Z inside". It is a release of the app like any other: a new
`APP_VERSION`, the next `APP_BUILD`, and notes that say which DuckDB is inside now. (Up to
build 17 the app's version was DuckDB's: `DuckDB-2.0.1.dmg`, builds `2.0.1.1` to `2.0.1.17`,
tags `v2.0.1-1` to `v2.0.1-17`. Their notes are
`release/notes/2.0.1.<N>.md`.)

### Testing the app on screen without touching the real system

The alerts need a person, and the real Applications folders and startup files must not be
written to by a test. Environment variables exist for that (pass them with
`open --env NAME=value ...`); none of them can make the app write to a real Applications
folder or a real startup file without the person at the screen being asked:

| variable | effect |
| --- | --- |
| `DUCKDB_APP_SKIP_MOVE_OFFER=1` | do not offer the move |
| `DUCKDB_APP_MOVE_DESTINATION=<dir>` | move there instead of to an Applications folder |
| `DUCKDB_APP_MOVE_ANSWER=move\|notnow` | answer the move alert without showing it; only honoured together with `DUCKDB_APP_MOVE_DESTINATION` |
| `DUCKDB_APP_PATH_ANSWER=add\|notnow` | answer the PATH alert without showing it; only honoured when the home directory in effect is not the account's |
| `DUCKDB_APP_TEST_INPUT=<lines>` | typed into the first window, line by line, once DuckDB has shown its prompt. Some lines are not typed: `!snapshot <file.png>` draws the window into that file (the app draws itself: no screen recording permission is involved), `!snapshot-sheet <file.png>` the sheet on it, `!snapshot-settings <file.png>` the Settings window if it is open, `!menu <title>` chooses the menu item of that title (`New Terminal Window`, `Close Window`, `Bigger`, `Clear`, `Settings…`, `Dark`, ...; the UI mode renamed `New Window` and `Close`, see ARCHITECTURE.md) |
| `DUCKDB_APP_TEST_INPUT_DELAY=<seconds>` | the time between those lines (default 1) |
| `DUCKDB_APP_TEST_CHECK_NOW=1` | look for an update right after launch, quietly, as the schedule does when a look is due |
| `DUCKDB_APP_TEST_QUIT_AFTER=<seconds>` | quit that long after the first window is up, as ⌘Q does; only honoured when the home directory in effect is not the account's. How long the quit took, step by step, is in that home's `Library/Application Support/DuckDB/Logs/quit.log` ("quit took 85 ms: windows gone 7, ...", "left 86 ms after the quit began"), as it is after every quit |

The home directory in effect is `CFFIXED_USER_HOME`, else `HOME`, else the account's. With
both pointed at a scratch folder, the app treats `<scratch>/Applications` as the user's
Applications folder, the login shell reads (and the app writes) startup files there, and
DuckDB keeps its history and reads its `.duckdbrc` there. The app's preferences are not
redirected by this (macOS keeps them per account): the windows' places
(`NSWindow Frame TerminalWindow`, `NSWindow Frame SettingsWindow`), the settings (table
above), the three `Path...` keys and Sparkle's own keys land in
`defaults read org.duckdb.DuckDB`. A setting can be fixed for one run without storing it, as
an argument: `--args -Appearance dark -TerminalFontSize 13 -ConfirmBeforeClosing NO`.

What a Mac of another memory size is offered: `DuckDB --render-shots <dir> --ask --home <dir>
--only tiers` draws the start page of Ask and the list of models as Macs with 16, 32, 48 and
64 GB see them (`tiers-<size>gb-start-…png`, `tiers-<size>gb-models-…png`, light and dark),
with the real catalogue and no model downloaded, and fails when a size is offered another
model than `ModelChoice.recommended` says.

The pictures of the README (`docs/images/*.png`) are drawn the same way: `scripts/readme-pictures.sh`
builds the app, runs `DuckDB --render-shots <dir> --readme` (`Sources/DuckDB/Window/ReadmeShots.swift`:
Ask, the SQL editor, Terminal mode, the list of models and Settings, on the sample data of the start
page, with the scripted stand-in for the model) and `quicklook-check --render` for the Quick Look
preview, in a home of its own, and copies the files into `docs/images`. Run it again when the
interface has changed.

For example, a window that runs a query, is drawn into a file and closes:

```sh
open -n --env CFFIXED_USER_HOME=/tmp/h --env HOME=/tmp/h \
  --env DUCKDB_APP_TEST_INPUT=$'select 42;\n!snapshot /tmp/window.png\n.quit' \
  build/DuckDB.app --args -Appearance dark -ConfirmBeforeClosing NO
```

(`screencapture -l <window id>` needs the screen recording permission for whatever runs it
and waits for a dialog when that is missing; the snapshot line does not.)

More lines that are not typed, for driving windows and tabs: `!windows` notes every
terminal window (title, frame, number of tabs, size in characters, whether DuckDB runs,
the question on it) in the timeline (below), `!click-close` is a click on the red button
of the window in front, `!mouse-close` the same with a mouse press and release as events, `!close-newest` Cmd-W in the window opened last, `!close-others`
what "Close Other Tabs" does, `!sheet <button>` presses that button of the sheet or alert
that is up, `!resize <width> <height>` gives the window that content size, `!wait` does
nothing for one line's time. Give such a run a time limit from outside (a `sleep` and a
`kill` of the app): a run whose first window is closed by a line still goes on, but one
that waits for a sheet that never came would stay on the screen.

### Measuring how fast the window is

`DUCKDB_APP_TEST_TIMELINE=<file>` makes the app note when things happen, in milliseconds
since the process was started: the stages of the launch, every piece of output and when
it was taken in, when the view was told to draw and when it drew, every time the main
thread was held up for more than 10 ms, and the memory in use at each typed line. The file
is written when the app quits and at the line `!timeline`. Two more lines: `!keys <n>`
types n characters of a statement, one every 50 ms, through the view as a key press goes;
`!ctrl-c` sends Ctrl-C. `scripts/perf/timeline.py <file>` turns the notes into the launch
timeline, the key-press latency stage by stage (median, 95th percentile) and, for each
typed line with a large result, bytes per second, time on the main thread, drawings and
the longest hold-up. For example:

```sh
open -n --env CFFIXED_USER_HOME=/tmp/h --env HOME=/tmp/h --env DUCKDB_APP_SKIP_MOVE_OFFER=1 \
  --env DUCKDB_APP_TEST_TIMELINE=/tmp/timeline.txt --env DUCKDB_APP_TEST_INPUT_DELAY=0.5 \
  --env DUCKDB_APP_TEST_INPUT=$'.pager off\n!keys 80\n!wait\n!wait\n!wait\n!wait\n!wait\n!wait\n!wait\n!wait\n!wait\n.mode csv\nselect * from range(200000);\n!wait\n!timeline\n.quit' \
  build/DuckDB.app
scripts/perf/timeline.py /tmp/timeline.txt
```

Without a window, against the real client: `DUCKDB_APP_PERF=1 swift test --filter
Measurements` (what a key press costs before the window has anything to draw, how fast a
large result comes through, Ctrl-C during one) and `--filter TheLinesAboveTheScreen` (what
the lines kept above the screen cost in memory and at a change of width).

### Testing the updater against a local feed

```sh
release/test-update-local.sh prepare --automatic   # or without --automatic, to click through Sparkle's window
release/test-update-local.sh run                   # opens the old app: a window, then the update
release/test-update-local.sh run --from-shell      # instead: runs its `duckdb` as someone at a terminal would
release/test-update-local.sh clean
```

This makes an older copy of the app, stamped as the last build before the app had a version of
its own (version `2.0.1`, build `2.0.1.17`; every build number since is newer than that, so
each run is also a run of the step from the old scheme to the new one;
`UPDATE_TEST_OLD_BUILD=18 UPDATE_TEST_OLD_VERSION=0.1.0` gives it another), whose feed is
`http://127.0.0.1:8123/appcast-macos.xml`, serves the real archive from `dist/` with its real
signature, opens the old copy and reports what happened. The plain-http exception and the local
feed exist only in that copy; `release/preflight.sh` refuses a release bundle that has either.

A released app only installs an update when someone clicks, so without `--automatic` the run
ends with Sparkle's window waiting for a person. With `--automatic` the old copy (and only
it) allows and switches on Sparkle's automatic updates: the update is downloaded and verified
without a window while DuckDB runs in the app's window, the script has `.quit` typed into
that window after 25 seconds, the window closes, the app quits, and Sparkle puts the new
version in place. `--from-shell` goes through `Contents/Helpers/bin/duckdb` and the run
without a window.

## Where updates are hosted: what is decided and what is not

Two settings in `release/release.env`, independent of each other:

- `PUBLIC_FEED_URL`: stamped into every app as `SUFeedURL`.
- `PUBLIC_DOWNLOAD_URL_TEMPLATE`: the address of each archive written into the feed.

**Now (prototype):** GitHub Releases of `https://github.com/hannes/duckdb-app-preview`. Feed:
`.../releases/latest/download/appcast-macos.xml` (GitHub serves the newest release's asset of
that fixed name); archives: `.../releases/download/v<app version>/<file>` (up to build 17:
`v<duckdb version>-<build>`). Both addresses
redirect to another host; Sparkle follows redirects and nothing in the app pins a host.

**Final:** duckdb.org. The host is decided; the paths in `release.env`
(`https://duckdb.org/data/app/macos/appcast.xml` for the feed,
`https://install.duckdb.org/app/macos/<file>` for downloads) are proposals that are
not confirmed. In a flat download folder the file names carry the app's version, which is
released once, so no two releases share an address.

### Moving the feed

An installed app only knows the feed address it was built with. To move:

1. Switch `PUBLIC_FEED_URL` and `PUBLIC_DOWNLOAD_URL_TEMPLATE` in `release/release.env` to the
   new addresses and make a release. Its app carries the new `SUFeedURL`.
2. Publish that release's feed at **both** addresses: at the new one, and at the old one
   (there the archive addresses may already point at the new host; the archive is the same
   file with the same signature). Apps in the field ask the old address, get the new version,
   and from then on ask the new address.
3. Keep the old feed address serving the newest feed for as long as old installations should
   be able to update; an app that never ran in between still needs it.

The EdDSA key does not change in a move, so no trust is involved: wherever the feed and the
archive come from, an update is only installed if it is signed with the key in the app.

## Layout of the repository

```
Package.swift                              Sparkle and SwiftTerm, pinned; on Linux only the portable targets
Sources/AskCommandLine/                    `--ask`: a conversation without a window (the app's and duckdb-ask's)
Sources/DuckDBAsk/                         `duckdb-ask`, the Ask agent as a program of its own (Linux too)
Sources/SHA256Fallback/                    SHA-256 where there is no CryptoKit (Linux)
Sources/DuckDB/App.swift                   the app: launch, windows, menu, updater
Sources/DuckDB/TerminalWindow.swift        one window: SwiftTerm's view, colours, the DuckDB in it
Sources/DuckDB/Settings.swift              the Settings window: its tabs, the General and the Ask pane
Sources/DuckDB/Startup.swift               before the first window: the move, the PATH; the test switches, the timeline
Sources/LauncherCore/                      logic without user interface: PtyProcess, LoginEnvironment,
                                           SessionEnd, AppSettings (and the question before closing),
                                           TabTitle, DisplayPacing, TerminalPolicy, InstallLocation, ShellPath
Sources/CPty/                              forkpty and the steps up to exec, in C
Sources/PreviewSupport/, ParquetPreview/, SQLPreview/, DatabasePreview/, QuickLookViews/
                                           the Quick Look previews of Parquet, SQL and database files, as libraries
Sources/CPreviewSQLite/                    the system's SQLite for the preview of SQLite files
Sources/QuickLookPreview/                  the Quick Look extension's executable (Contents/PlugIns/QuickLook.appex)
Sources/QuickLookCheck/                    `quicklook-check`: the previews' reading as a program, for the build's checks
Tests/QuickLookTests/                      tests of the previews, without Quick Look
Sources/duckdb-path/duckdb-path.c          `duckdb` on the shell PATH (Contents/Helpers/bin/duckdb)
Tests/LauncherCoreTests/                   unit tests of that logic and of the real CLI on a pseudo-terminal (swift test)
Resources/                                 Info.plist, QuickLook-Info.plist (the extension's), AppIcon.icns, AppIcon.svg
scripts/fetch-duckdb.sh                    get and check the DuckDB CLI and the engine
scripts/build-duckdb-dylib.sh              the engine's archives as one dynamic library (the Mac)
scripts/build-app.sh                       build/DuckDB.app
scripts/build-linux.sh                     duckdb-ask on Linux: toolchain, engine, llama-server with CUDA, the program
scripts/make-icon.sh, make-icon.swift      regenerate the icon
scripts/perf/timeline.py                   reads what the app noted with DUCKDB_APP_TEST_TIMELINE
scripts/export-public.sh                   copies the public part of the repository into a folder and checks it
release/release-local.sh                   the release, start to finish
release/sign-app.sh                        inside-out signing and its checks
release/DuckDB.entitlements, QuickLook.entitlements
                                           what the app and its Quick Look extension are entitled to
release/sign-and-notarize.sh, sign-and-notarize-dmg.sh
release/make-dmg.sh, dmg/                  the disk image and its window layout
release/make-manifest.sh, make-appcast.py, appcast.py, verify-ed-signature.swift
release/set-version.sh, preflight.sh, load-env.sh, release.env
release/check-published.sh                 what the published feed holds: the build must be above it
release/sparkle-compare.swift              asks Sparkle's own comparator how two builds order
release/notes/                             release notes per version, shown in Sparkle's window
release/test-update-local.sh               the updater against a local feed
release/tests/                             unit tests (feed, disk image layout)
ThirdParty/                                licences (DuckDB, Sparkle, SwiftTerm), the DuckDB icon and where it is
                                           from, the sources of the window's colours
```
