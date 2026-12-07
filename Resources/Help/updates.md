# Updates

{{app}} looks for a new version by itself, about once a day, and tells you when there is one. It never downloads or installs an update by itself: a window offers the update, and it is installed when you say so. Installing closes the app and opens the new version; your windows, tabs and conversations come back.

## Looking now {#check}

{{menu:DuckDB > Check for Updates…}} looks at once. So does {{setting:General > Check Now}} in Settings.

## Switching the checks off {#off}

Untick {{setting:General > Check for updates automatically}} in Settings. {{menu:DuckDB > Check for Updates…}} still works.

## From the command line {#shell}

If `duckdb` in your shell is the one in this app ([The terminal](help:terminal#path)), starting it there also asks the app to look for an update, at most once a day and in the background. Nothing is printed and nothing waits. With the checks switched off in Settings it does not look.

## What a check sends {#sends}

A check fetches a small file that lists the versions there are. The request says which app is asking and its version, as any such request does, and nothing else about you or your Mac ([Privacy and security](help:privacy#network)). An update is checked against the app's signing key before it is installed.

A copy of the app that was built without an update feed does not look for updates; the menu command is grey there.

## The DuckDB inside {#duckdb}

The app has its own version, and the DuckDB inside it has another. The top of the menu with the DuckDB mark shows DuckDB's. A new version of the app can bring a new DuckDB.
