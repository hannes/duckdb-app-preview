# Getting started

With {{app}} for the Mac you can ask questions about your data in plain language, write SQL in an editor that shows results as you type, and use the DuckDB command line client in a window. Everything runs on this Mac. This help is part of the app and describes {{version}}; it works offline, and nothing in it is fetched from anywhere.

## Three ways to work {#modes}

A database window shows one of three things. The switch at the right end of the toolbar changes between them.

- **Ask**: you type a question, and a model that runs on this Mac answers it with DuckDB. See [Asking questions](help:asking).
- **SQL**: the editor, with the results under it. See [The SQL editor](help:editor).
- **Terminal**: the DuckDB command line client. See [The terminal](help:terminal).

{{menu:View > Editor}} and {{menu:View > Terminal}} change between the editor and the terminal from the keyboard. Coming back from the terminal, the window shows whichever of Ask and SQL it showed before. Between Ask and SQL you change with the switch.

Ask needs a model, which is a download you start yourself ([The local model](help:model)). Until a model is ready, a new window shows the SQL editor, with a line that offers {{ui:Get a Model…}}. Once a model is ready, a new window shows Ask.

{{setting:General > New windows:}} in Settings decides whether new windows open with the editor or with the terminal.

## Opening files, folders and databases {#opening}

{{menu:File > Open…}} takes files, folders and DuckDB databases, several at once. So does a double click in the Finder and a drop on the app's icon in the Dock.

- A **DuckDB database** opens in a window of its own. A database that is already open comes to the front. Tick {{ui:Open databases read-only}} in the panel to open it without being able to change it.
- A **file with SQL** (its name ends in .sql) opens as a query tab.
- **Data files and folders** (CSV, Parquet, JSON, Excel and others) go to the conversation in front when the window shows Ask: {{app}} looks into them and tells you what is there. When the window shows the SQL editor, each becomes a query tab with a statement that reads it.

You can also drop files and folders on a conversation, or into the text of the SQL editor, where a drop writes the statement that reads them.

{{menu:File > New Database Window}} opens a window on a new, empty database that is not a file yet: a scratch database. {{menu:File > Save Database As…}} makes a file of it. {{menu:File > New Database File…}} starts with the file.

The **Open Recent** submenu of the File menu lists the last {{recent.count}} things you opened.

## Try it with the sample {#sample}

When a window shows Ask and has no data yet, the start page offers {{ui:Try it with the Palmer penguins}}. It is a small table of penguins measured in Antarctica that comes with the app: nothing is downloaded. Click it, and {{app}} looks into the data and suggests questions to go on with.

## The two DuckDB menus {#menus}

The menu bar has the app's own menu, called {{app}}, and right beside it a menu whose title is the DuckDB mark. This help writes both as "{{app}}": {{menu:DuckDB > Settings…}} is in the first, {{menu:DuckDB > Extensions…}} and {{menu:DuckDB > Models…}} are in the second, with the version of DuckDB inside the app at its top.

## Where to go next {#next}

- [Asking questions](help:asking) and [Your files](help:files)
- [Privacy and security](help:privacy): what stays on this Mac, and what uses the network
- [Keyboard shortcuts](help:shortcuts)
- [When something is wrong](help:troubleshooting)
