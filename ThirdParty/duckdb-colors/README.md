# The colours of the app's windows: where they come from

The window shows SQL in DuckDB's own colours. They are defined in one place,
`Sources/LauncherCore/DuckDBColors.swift`; this file records the sources, looked up on
25 November 2026.

## 1. The website's code blocks (the colours the window shows)

Repository https://github.com/duckdb/duckdb-web at commit
`677193415190231c328302f13034ff5bb7a35a14`:

- `_sass/base/_syntax_highlighting.scss`: the colours of highlighted code, light and dark;
- `_sass/abstracts/_variables.scss`: `--doc-codebox-background-color` (`--grey-95` `#f2f2f2`
  light, `--grey-10` `#1a1a1a` dark), `--main-text-primary-color`, and the brand yellow
  `$duckDByellow: #fff100` (not used in the window: yellow on a light background does not read);
- `design/manual/index.html` (https://duckdb.org/design/manual) shows the same values.

| | light | dark |
| --- | --- | --- |
| code box background | `#f2f2f2` | `#1a1a1a` |
| text | `#0d0d0d` | `#f2f2f2` |
| comment | `#626262` | `#888888` |
| keyword (bold) | `#005fff` | `#5fafff` |
| string | `#875f00` | `#ffd700` |
| number | `#d700af` | `#ff00ff` |
| function name (bold) | `#008700` | `#00af00` |
| prompt (bold) | `#e15300` | `#e15300` |
| placeholder (the website's red) | `#d70000` | `#ff6a6a` |

## 2. What the DuckDB shell emits (which the window maps onto the above)

Repository https://github.com/duckdb/duckdb at tag `v2.0.1`
(`8d78114e90a53823803660bf821f6073ac87da8c`): `tools/shell/shell_highlight.cpp`
(`highlight_elements`, `ShellHighlight::ToggleMode`), `tools/shell/linenoise/terminal.cpp`
(the background query), and the bytes the bundled 2.0.1 CLI writes to a pseudo-terminal.

- The shell has three sets of colours (`.highlight_mode mixed|dark|light`; `.highlight_colors`
  changes single ones; `-dark-mode` and `-light-mode` on the command line). At start it asks
  the terminal for its background colour (`ESC ] 11 ; ? BEL`, then `ESC [ c`) and takes the
  dark or the light set; when it cannot tell, the mixed one.
- Dark and light use 256-colour indexes (`ESC [ 38;5;N m`), keywords in bold. Mixed uses the
  basic ANSI colours. All three use "gray" (ANSI bright black, `ESC [ 90 m`) for comments,
  table borders, column types, NULL, the footer and the start-up hint. No 24-bit colours.

| token | the shell emits: light set / dark set / mixed | shown in a light window | shown in a dark window | source of the shown colour |
| --- | --- | --- | --- | --- |
| keyword | 27 `#005fff` bold / 33 `#0087ff` bold / ANSI green | `#005fff` | `#5fafff` | website: keyword (mixed: ANSI green = website function `#008700` / `#00af00`) |
| string constant | 58 `#5f5f00` / 220 `#ffd700` / ANSI yellow | `#875f00` | `#ffd700` | website: string |
| numeric constant | 90 `#870087` / 212 `#ff87d7` / ANSI yellow | `#d700af` | `#ff00ff` | website: number (mixed: the string colour, as the shell uses one colour for both) |
| comment, table borders, column types, NULL, footer, hints | ANSI bright black in all sets | `#626262` | `#888888` | website: comment |
| prompt | 166 `#d75f00` bold / 208 `#ff8700` bold / 208 | `#e15300` | `#e15300` | website: prompt |
| error | 124 `#af0000` / 203 `#ff5f5f` / ANSI red | `#d70000` | `#ff6a6a` | website: its red (placeholders) |
| schema name (`.tables`) | 25 / 39 / 39 | `#005faf` | `#00afff` | the shell's own (xterm 25, 39): the website has none |
| database name (`.tables`) | 166 / 172 / 172 | `#e15300` | `#d78700` | light: the prompt colour (the shell uses one index for both); dark: the shell's own (xterm 172) |
| identifiers, results, punctuation | no colour | `#0d0d0d` | `#f2f2f2` | website: text |
| background | | `#f2f2f2` | `#1a1a1a` | website: code box |

Where the two sources differ (the hex values in the second column against those in the
third and fourth), the website's colour is shown: the window is meant to look like a code
block on duckdb.org. The mapping is by colour index and covers both of the shell's sets, so
it does not matter which set the shell picked. Nothing is passed to the CLI for this and no
file of the user's is read or written; colours a user sets with `.highlight_colors` in
`~/.duckdbrc` use other indexes or names and are shown as they are.

The remaining ANSI colours (cyan, white, the bright ones) have no source in DuckDB; they are
chosen to read on the two backgrounds, for whatever else runs in the window.

## What is here, and its terms

This folder holds this record only: no file of either repository is copied into it. What the
app takes from the two sources are the colour values in the tables above, written out in
`Sources/LauncherCore/DuckDBColors.swift`. Both sources are DuckDB's own and under the MIT
licence: the DuckDB repository (`ThirdParty/duckdb/LICENSE.txt`) and the website's repository
(as stated in `ThirdParty/duckdb-docs/NOTICE.md`).
