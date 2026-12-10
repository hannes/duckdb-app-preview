# Your files

{{app}} reads data where it is. A file you open or drop is not copied into a database and not changed.

## Giving files to a conversation {#giving}

In Ask, drop files or folders anywhere on the conversation, or use {{ui:Open…}} on the start page or {{menu:File > Open…}}. {{app}} looks into them at once and tells you what is there. If you typed a question first, it is asked about the files instead.

Each file or folder is shown as a small label over the field. Click the label to see the file in the Finder; its x stops asking about it. What you give replaces what the conversation was about before.

## What can be read {#kinds}

| Kind | Names that end in |
|---|---|
| CSV and other delimited text | .csv, .tsv, .psv |
| Parquet | .parquet, .pq |
| JSON | .json, .jsonl, .ndjson, .geojson |
| Excel | .xlsx |
| DuckDB databases | .duckdb, .ddb, .db |
| Archives | .zip, .tar, .tgz, .tar.gz, .tar.bz2, .tar.xz, .tar.zst, .7z |

A file whose name says nothing is recognised by how it begins. A single compressed file, such as a .csv.gz, is read as it is.

A database you give to a conversation is attached read-only.

## Folders {#folders}

A folder is read as the tables that are in it. Files whose names differ only in their numbers, such as one file per month, are one table. A folder that holds only folders, such as one folder per year, is read as one table over everything inside.

## Archives {#archives}

An archive is unpacked into the app's own cache folder and then read like a folder. The archive itself is not changed. An archive inside an archive stays packed.

An archive with more than {{archive.files}} files, or more than {{archive.size}} unpacked, is not unpacked without asking: the answer says so and offers to unpack it anyway. An archive with a password is not unpacked; unpack it yourself and drop the folder.

Unpacked copies that were not used for a week are removed. {{setting:Ask > Clear Unpacked Files}} in Settings removes them now.

## Your files in the SQL editor {#views}

Files you gave to a conversation can be queried by name in the SQL editor of the same window. The sidebar lists a database called `files` with one view for each file:

```sql
FROM files.penguins
WHERE species = 'Gentoo';
```

A view is named after its file, in lower case, with anything that is not a letter or a digit written as an underscore. The view only names the file: nothing is copied, and nothing is written into your own database. The `files` database goes when the window is closed.

Database files, SQL files and text files get no view. An Excel file gets one only when DuckDB's excel extension is loaded.

## In the Finder {#finder}

Select a file in the Finder and press Space, and {{app}} shows what is in it without opening the app:

| File | What the preview shows |
|---|---|
| Parquet | The first rows as a table, the columns with their types, and how many rows the file has |
| SQL | The statements laid out and coloured as in the editor. They are shown and never run |
| DuckDB database | Its schemas, tables and views, the columns of the table you choose with their types, and its first rows |
| SQLite database | The same: tables and views, columns, indexes, and the first rows of the table you choose |

In the preview of a database, click a table in the list at the left to see its columns and rows. A view is shown as its SQL; the view is not run, so it has no rows there.

A file that ends in .db is told by how it begins, not by its name. A database that is open in another program, that was written by a newer DuckDB, or that is encrypted shows a sentence that says so.

The Finder's preview pane and the last column of its column view have less room. There the preview is a short overview: the tables of a database with their row counts, the columns of a Parquet file with their types, the first lines of a SQL file.

The preview only reads the file. It changes nothing, and it cannot reach other files or the network.

## Reading files in SQL {#sql}

In the SQL editor and the terminal you read a file by naming it:

```sql
FROM 'measurements.csv';
SELECT count(*) FROM 'logs/*.parquet';
```

A name without a folder is looked for in your home folder. Dropping a file into the editor's text writes its full path for you.
