# DuckDB icon

`DuckDB_icon-lightmode.svg` is the official DuckDB icon, unchanged, from the DuckDB website's
design manual:

- repository: https://github.com/duckdb/duckdb-web
- path: `images/designmanual/DuckDB_icon-lightmode.svg`
- fetched from `main` at commit 2e6b5de75bbf5def5bc50b97de018a92aae1c611 (the file was last
  changed in 689b8184f37c44ccc4faab6d7c1075f102618233, 2026-10-22)
- as served: https://duckdb.org/images/designmanual/DuckDB_icon-lightmode.svg
- SHA-256: dc75e0d2055e5f42560f4892efd4ce3219241ab801ab88c3dbc2c6b681af0782

The DuckDB name and logo are trademarks of the Stichting DuckDB Foundation
(https://duckdb.org/trademark_guidelines).

`Resources/AppIcon.icns` is made from it by `scripts/make-icon.sh`: the icon, not redrawn or
recoloured, centred on a white rounded-rectangle plate in the proportions of macOS app icons.
The `.icns` is committed, so a build does not depend on the renderer; run the script again only
when the logo changes.

## The inline logo (icon and word)

`DuckDB_inline-lightmode.svg` and `DuckDB_inline-darkmode.svg` are the official inline logo
(the icon followed by the word "DuckDB") for light and for dark backgrounds, unchanged, from
the same design manual:

- repository: https://github.com/duckdb/duckdb-web, path `images/designmanual/`
- as served on 26 November 2026: https://duckdb.org/images/designmanual/DuckDB_inline-lightmode.svg
  and https://duckdb.org/images/designmanual/DuckDB_inline-darkmode.svg
- SHA-256: 24f1ec624c2663322e3a3160ae66dba7d36363f64d75464e17a0092dac4687ae (lightmode), 90f3e1ad30cd83d5c0f5cf3c71883e539d28aa0e197f44a9f532e6a7b814adde (darkmode)

They are shown at the top left of a database window. `Sources/DuckDB/Window/DuckDBLogo.swift`
holds the same two texts (the app has no resource bundle besides its icon); when the files
here change, that file is to be regenerated from them.
