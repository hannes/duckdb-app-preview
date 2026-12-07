# Privacy and security

Everything {{app}} does with your data happens on this Mac. Your files, your questions and the answers are not sent anywhere. There is no account, no telemetry and no analytics: the app reports nothing about you or about how you use it, to anyone.

This page says exactly what stays here, what uses the network and when, and what the model may do.

## What stays on this Mac {#local}

- **Your data.** DuckDB runs inside the app and reads your files where they are.
- **Your questions and the answers.** The model is a file on your disk, run by a helper program inside the app ([The local model](help:model)). The app talks to the helper over a connection that exists only inside this Mac. The helper is started so that it cannot fetch anything.
- **Charts** are drawn by the app itself.
- **The documentation** the model can look things up in is part of the app, not fetched.
- **The sample data** comes with the app.
- **This help** comes with the app.

## What uses the network, and when {#network}

| What | When | Where to |
|---|---|---|
| The model download | When you press Download, Resume or Try Again | {{model.source}} |
| Looking for updates | About once a day, and when you choose Check for Updates… | {{update.where}} |
| Installing an update | When you agree to it | The same place |
| DuckDB extensions | When a query needs a core extension that is not installed, and when you install or update one | DuckDB's extension repository |
| Remote files and databases | When a statement names one | The server the statement names |
| Web pages | When you choose a documentation command in the menu or click a link | Your browser opens them |

These requests carry what such a request always carries: your network address, and the name and version of the program asking. The model download and the update check say that they come from {{app}}, with its version. They carry nothing about you, your data or your questions.

Each of these can be avoided:

- Do not download a model. The SQL editor and the terminal work without one.
- Switch off {{setting:General > Check for updates automatically}} in Settings.
- Switch off {{setting:Data > Install core extensions automatically when a query needs them}}.
- Set {{setting:SQL Editor > Preview remote files while typing:}} to {{ui:Ask first}} or {{ui:Off}}. Then nothing is read from the web until you run a statement yourself.

## Statements that reach the web {#remote}

DuckDB can read files from web addresses and from storage services, and can attach databases on servers. When a statement names such a place, DuckDB makes the request, and that server sees it. This is so for the statements you run in the SQL editor and the terminal.

It is also so for the live preview and for the model, in a narrower way. As it comes, a preview and a statement of the model may read a single file from a web address that the statement names. Neither ever queries a database on a server, and neither lists the files of a remote place. With {{setting:SQL Editor > Preview remote files while typing:}} set to {{ui:Ask first}} or {{ui:Off}}, the model is refused such a read and has to leave it to you. A window takes the setting as it is when the window opens.

## What the model may do {#model}

- **It only reads.** Every statement the model writes is run by DuckDB in a read-only way and undone afterwards. A statement that would change data, write a file, change a setting, attach a database or install an extension is refused before it runs.
- **Changes are yours.** When you ask for a change, the statement is shown to you and runs only when you press {{ui:Run This}} ([Asking questions](help:asking#changes)).
- **It can read what you can read.** A statement of the model can name any file on this Mac that your account may read, not only the files you gave it. macOS may ask you before the app first reads from folders such as Desktop, Documents and Downloads.
- **It is given no secrets.** The model's statements cannot list the secrets stored in DuckDB, and a statement with a password or a key in it is neither run nor proposed by the model.
- **It sees your data.** To answer, the model is shown the names of your tables and columns and rows of results. All of this stays on this Mac.

## What is kept on this Mac {#stored}

- `{{folder.support}}` holds the models, the state of your windows (the text of your query tabs and your conversations with their answers), scratch databases if you keep them on disk, and a small log of how the app was quit.
- `{{folder.caches}}` holds kept results and unpacked archives.
- Your settings are in the app's preferences file.
- Extensions that DuckDB installs are in the folder `.duckdb` in your home folder, shared with the `duckdb` command line client.
- If you let {{app}} put `duckdb` on your shell's PATH, three marked lines are in your shell's startup file ([The terminal](help:terminal#path)).

None of this is encrypted by the app. It relies on your macOS account and on FileVault, so keep FileVault switched on. Conversations are kept so that they can come back; closing a conversation removes its kept rows, and [Settings](help:settings#data) has the switches for kept results.

## Updates and where the app comes from {#updates}

Updates are offered, never installed by themselves. An update is checked against the app's signing key before it is installed ([Updates](help:updates)).
