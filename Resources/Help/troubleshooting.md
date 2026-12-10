# When something is wrong

## Ask is not there, or says no model is ready {#no-model}

Ask needs a model on this Mac. {{menu:DuckDB > Models…}} shows the list; press {{ui:Download}} there ([The local model](help:model#download)). {{says:No model is ready. Choose one in Models.}} means the same.

On a Mac with less than {{model.minimum}} of memory the start page offers no model. The SQL editor and the terminal work as always.

## The model does not load, or there is not enough memory {#model}

- {{says:The model does not fit into this Mac’s memory right now. Close other apps, or choose a smaller model.}} The model needs its memory beside everything else that is open: {{model.name}} about {{model.memory}}, a larger model more (the list of models says how much). Close what you do not need and ask again, or choose a smaller model in {{menu:DuckDB > Models…}}.
- {{says:The model took too long to load.}} Ask again.
- A message that the model file could not be loaded means the file is damaged or of a kind this version cannot read. Delete the model in {{menu:DuckDB > Models…}} and download it again.
- If the model stops while it answers, the app starts it again by itself once. If it stops again, the answer says so; ask again.

## A download does not finish {#download}

A download that stops keeps what has arrived. {{ui:Resume}} goes on from there. The line under the model says why it stopped: the connection, the server, or the disk. The download needs its own size free on the disk and a little more.

A file that arrives damaged is removed and is not used. Press {{ui:Try Again}}.

## A question takes long, or stops {#slow}

- The first question after a while is slower, because the model has to be loaded.
- A question gets up to {{ask.seconds}} seconds. An answer that ran out of time ends with a line that says so, and shows what it found until then.
- {{ui:Cancel}} over the field, or Esc, stops an answer.
- Ask for less at once. "How many orders per month" is answered sooner than "tell me everything about the orders".
- Large files are slower to read. For a question you ask often, load the file into a table in the SQL editor and ask about the table.

## An answer is wrong {#wrong}

Open the query log of the answer and read the statements. Often the model picked the wrong column or filtered too much. Say so in the next question, or press {{ui:Open in SQL Editor}} and correct the statement yourself. The tables in an answer are always what DuckDB returned for the statement shown.

## A file is not read as expected {#files}

- The label over the field says what {{app}} took the file for. [Your files](help:files#kinds) lists what is read.
- A CSV file with an unusual separator, or with lines before its header, may be read wrongly. Say what is special about it in your question, or read it in the SQL editor with `read_csv` and its options.
- If the answer says that {{app}} is not allowed to read a file, allow it in System Settings, under Privacy & Security, Files and Folders, or move the file to another folder.
- An Excel file needs DuckDB's excel extension. With automatic installing switched off, install it in {{menu:DuckDB > Extensions…}}.

## A database does not open {#database}

A DuckDB database can be open for writing in one program at a time. If another program has it, {{app}} offers {{ui:Open Read-Only}}. The same holds between the SQL editor and a `duckdb` in a terminal.

A window whose database file was moved keeps its query tabs and offers {{ui:Locate…}}.

## Where the logs are {#logs}

- The app writes its messages to the system log. Open Console, and search for messages of the process DuckDB.
- `{{log.quit}}` records when the app was opened and how it was quit. It holds no queries and no data.

The model's helper keeps no log.

## Reporting a problem {#report}

Report problems at [{{issues}}]({{issues}}). Say what you did, what you expected and what happened, and give the app's version, which is in {{menu:DuckDB > About DuckDB}} and in the General pane of Settings. Look at what you attach before you send it: a query or a screenshot can show your data.
