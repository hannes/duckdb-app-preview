# The SQL editor

The SQL editor is where you write DuckDB SQL yourself. Results appear under the text, as you type or when you run a statement. The sidebar at the left lists your databases with their tables, views and columns.

## Query tabs {#tabs}

Each query tab has its own text, its own results and its own undo. The + beside the tabs, or {{key:File > New Tab}}, opens a new one. Double-click a tab to rename it, drag it to move it.

{{menu:File > Close Tab}} closes the tab in front, and {{menu:File > Reopen Closed Query Tab}} brings it back. The text of your tabs is kept as you type and is there again the next time ([Settings](help:settings#general)).

## Running statements {#running}

- {{menu:Query > Run}} runs the statement the cursor is in. With a selection it runs every statement the selection touches.
- {{menu:Query > Run All}} runs every statement of the tab, from the top.
- {{menu:Query > Cancel}} stops what is running.

Statements end with a semicolon. Marks beside the text show which statements have been run in this tab.

## Live preview {#live-preview}

While you type, {{app}} runs the query you are writing and shows its first rows, marked as a preview. {{menu:Query > Run}} runs it in full.

A preview never changes anything. Only a single query is previewed: a statement that changes data, the database or a setting is checked but not run until you run it, and a line says why. A preview shows up to {{preview.rows}} rows and is given {{preview.time}}; both can be changed in Settings.

A query that reads a file from the web is previewed too, unless you say otherwise with {{setting:SQL Editor > Preview remote files while typing:}}. Databases on a server are never queried by a preview.

{{menu:Query > Live Preview}} switches previews off and on for the window; {{setting:SQL Editor > Preview queries while typing}} is the setting for new windows.

## Help while you type {#typing}

- **Completion** offers names as you type: keywords, functions, your tables and columns, and file names inside quotes. Tab or Return takes the chosen one, Esc closes the list.
- **Documentation**: rest the pointer on a function, a table or a column to see what it is.
- **Signatures**: inside the brackets of a function, a line shows its arguments.
- **Errors** are underlined where they are, with the message beside the line. Where {{app}} knows a fix, {{menu:Query > Apply Fix}} applies it.
- {{menu:Query > Format SQL}} lays the statement out; {{menu:Query > Format All SQL}} the whole tab. Settings decides whether this happens by itself.
- {{menu:Query > Rename…}} renames an alias or a common table expression everywhere in its statement. {{menu:Query > Go to Definition}} shows a table in the sidebar.

## Results {#results}

A result is a grid. Rows are read as you scroll, so a large result opens at once.

- Click a column's header to sort by it; click again for the other direction, and a third time for the order it came in.
- Select cells and copy them. Right-click for {{ui:Copy with Column Names}}, {{ui:Copy as CSV}}, {{ui:Copy as Markdown}} and {{ui:Copy as SQL INSERT}}.
- Double-click a cell, or press Space, to see a long or nested value whole.

To get a whole result out as a file, write it with SQL:

```sql
COPY (FROM flights WHERE delay > 60) TO 'late.csv';
```

## Column statistics {#columns}

{{menu:View > Show Column Explorer}} opens a panel beside the result with one card for each column: how many values are missing, how many are distinct, the range, the most common values and a small histogram. Click a card to select its column.

Clicking a table or a view in the sidebar shows a summary of it: its columns with the same statistics, its first rows and its definition.

## The Execution view {#execution}

Over a result, {{ui:Results}} and {{ui:Execution}} change what the area shows. Execution shows how DuckDB ran the statement: the operators it used, with the time each took and the rows that passed through it. Use it to see where a slow query spends its time.

## Kept results {#kept}

A preview is replaced as you type on. {{menu:Query > Keep Result}} keeps the preview that is on screen; the results of statements you run are kept by themselves. Kept and earlier results are shown as a strip of cards; {{menu:Query > Show Older Result}}, {{menu:Query > Show Newer Result}} and {{menu:Query > Show Latest Result}} step through them. The strip shows as many cards as fit. The button at its end, and {{ui:Earlier Results}} in the Query menu, list all of them, with a pin beside the ones you kept and a check mark at the one on screen; choose one to see it again.

{{menu:Query > Clear Results}} removes the earlier results; the ones you kept with {{menu:Query > Keep Result}} stay. Hold ⌥ and the command is {{ui:Clear All Including Pinned}}, which removes those too. Earlier results take up to {{results.kept}} for a window unless you change it ([Settings](help:settings#data)).

## Databases {#databases}

A window works on one database: a file, or a scratch database that is not a file yet. {{menu:File > Attach Database…}} adds another database file to the window, so that one query can read both. Right-click an attached database in the sidebar to detach it.

{{menu:File > Save Database As…}} writes the window's database to a new file, and the window goes on with that file.

## Extensions {#extensions}

{{menu:DuckDB > Extensions…}} lists DuckDB's extensions for the window in front, with which are built in, installed and loaded, and buttons to install, load and update them. Installed extensions are shared with the `duckdb` command line client.

As it comes, DuckDB installs one of its core extensions by itself when a query needs it; this uses the network. {{setting:Data > Install core extensions automatically when a query needs them}} switches that off.
