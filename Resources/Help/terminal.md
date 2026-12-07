# The terminal

The terminal is the DuckDB command line client in a window of the app: the same program as `duckdb` in any terminal, with its prompt, its dot commands and its history. The client comes with the app; nothing else has to be installed.

## Two kinds of terminal {#kinds}

- {{menu:View > Terminal}} turns a database window into a terminal on the same database file. The editor closes the database first, so the client can open it. {{menu:View > Editor}} brings the editor back; so does leaving the client with `.quit`.
- {{menu:File > New Terminal Window}} opens a terminal by itself, with a database in memory, as `duckdb` without a file does.

A scratch database that is only in memory cannot be handed to the client. The terminal of such a window is a session of its own and says so.

## In the window {#window}

- {{menu:View > Bigger}}, {{menu:View > Smaller}} and {{menu:View > Default Size}} change the size of the text. The font and its size are also in Settings, and are the SQL editor's too.
- {{menu:View > Clear}} forgets what was printed and shows the prompt again.
- {{menu:Edit > Find > Find…}} searches what was printed.
- Hold ⌘ and click a web address to open it in your browser.

When the client ends, its window closes. If it ended with an error, the window stays and says how it ended.

Closing a window whose client is running asks first. {{setting:General > Confirm before closing a running session}} switches the question off.

## duckdb in your own terminal {#path}

{{app}} can make `duckdb` in Terminal, or any other terminal, run the client inside the app. For that it adds three marked lines to your shell's startup file, which put the app's `duckdb` on your PATH. It does this by itself when the app is in the Applications folder and your shell finds no `duckdb` yet. When another `duckdb` is already there, it asks first: {{says:Add duckdb to your shell PATH?}}

Settings shows how things stand under {{setting:General > Command line:}}, with an {{setting:General > Add to PATH}} button and the name of the file. To undo it, delete the three lines marked DuckDB.app from that file.

## Your .duckdbrc {#duckdbrc}

The client reads the file `.duckdbrc` in your home folder when it starts, in the app's terminal as anywhere else. {{app}} does not read or change that file. The SQL editor and Ask do not use it.
