# Settings

{{menu:DuckDB > Settings…}} opens the Settings window. It has four panes; every change applies at once. The ? in the corner of a pane opens this page at its part.

## General {#general}

- {{setting:General > Appearance:}} is {{ui:System}}, {{ui:Light}} or {{ui:Dark}}. System follows macOS. The same choice is in the View menu.
- {{setting:General > Font:}} and {{setting:General > Text size:}} set the text of the terminal and of the SQL editor. The size goes from {{text.smallest}} to {{text.largest}} points and is {{text.default}} as it comes.
- {{setting:General > When DuckDB opens:}} is {{ui:Restore windows and tabs from last time}} or {{ui:Start with a new window}}. Restoring brings back your windows with their query tabs, their text and their conversations. Holding Shift while the app opens starts with a new window once; {{menu:File > Reopen Windows from Last Session}} then brings the others back.
- {{setting:General > New windows:}} decides whether a new window opens with the editor or with the terminal.
- {{setting:General > Confirm before closing a running session}} asks before a terminal whose DuckDB is still running is closed.
- {{setting:General > Check for updates automatically}} lets the app look for a new version about once a day. {{setting:General > Check Now}} looks at once ([Updates](help:updates)).
- {{setting:General > Command line:}} says whether `duckdb` in your shell is the one in this app, and {{setting:General > Add to PATH}} makes it so ([The terminal](help:terminal#path)).

## Ask {#ask}

The list at the top shows the models: which one answers, with buttons to download, use and delete them ([The local model](help:model)).

- {{setting:Ask > Hide the query log in Ask}}: off, every answer shows the statements that were run, with what came back. On, they are folded to one line that opens with a click.
- {{setting:Ask > Clear Unpacked Files}} removes the copies of archives that {{app}} unpacked to look into them ([Your files](help:files#archives)). They are unpacked again when needed.

## SQL Editor {#sql-editor}

- {{setting:SQL Editor > Preview queries while typing}} is the live preview ([The SQL editor](help:editor#live-preview)). Under it are how many rows a preview shows and how long it may take: {{preview.rows}} rows within {{preview.time}} as it comes.
- {{setting:SQL Editor > Preview remote files while typing:}} is {{ui:On}}, {{ui:Ask first}} or {{ui:Off}}. It decides whether a query that reads a file from the web is previewed as you type, and whether the model in Ask may read one ([Privacy and security](help:privacy#remote)).
- {{setting:SQL Editor > Show preview markers in the editor}} shows the marks beside the text with which you preview one part of a query.
- {{setting:SQL Editor > Format SQL:}} decides when the editor lays your SQL out by itself: {{ui:While typing}}, {{ui:When a statement ends (;)}}, {{ui:When a statement is run}}, or only when you ask for it.
- {{setting:SQL Editor > Keywords:}} writes keywords in {{ui:UPPER CASE}}, in {{ui:lower case}}, or leaves them {{ui:As typed}}.
- {{setting:SQL Editor > Format pasted statements}} lays out SQL that you paste.
- {{setting:SQL Editor > Show documentation when the pointer rests on a name}}, {{setting:SQL Editor > Show a function’s signature while typing its arguments}} and {{setting:SQL Editor > Close brackets and quotes automatically}} switch three of the editor's helps off and on.

## Data {#data}

- {{setting:Data > Reattach databases from the last session}} attaches again what was attached to a window when it comes back. Databases on a server are attached again only when you allow it.
- {{setting:Data > Keep scratch databases on disk between launches}}: off, a new database that is not a file yet is in memory, which is fast, and its tables are gone when the app ends. On, it is a file of the app's, and its tables come back.
- {{setting:Data > Show the Column Explorer beside results}} opens the column statistics in new windows.
- {{setting:Data > Keep previous results up to}} limits what earlier results of a window may take: {{results.kept}} as it comes.
- {{setting:Data > Keep results between launches}} brings results back with their tabs. They are stored on this Mac, in the app's cache folder.
- {{setting:Data > Install core extensions automatically when a query needs them}}: off, a query that needs an extension asks first. It applies to databases opened from then on.
