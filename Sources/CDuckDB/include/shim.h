// The C module over DuckDB: the stable C API (duckdb.h), the new "v2" C API (duckdb_v2.h), and
// the registration of the extensions that are linked statically. Only DuckDBEngine imports this.
//
// The v2 API is unstable in DuckDB 2.0 (every function is behind DUCKDB_V2_API_ALLOW_UNSTABLE).
// The app uses two small parts of it, the tokenizer and the parser, and nothing on the path
// that runs statements; a DuckDB release that changes them breaks the build, not the app.
#pragma once

// The first include is a file that scripts/fetch-duckdb.sh writes beside DuckDB's headers
// (build/engine/include). Its name is what a build without the engine has to say: the error is
// "'run-scripts-fetch-duckdb-first.h' file not found". (Not an #error behind __has_include: the
// compiler remembers that a header was not there, and such a build stayed "missing" after the
// engine had been fetched.)
#include "run-scripts-fetch-duckdb-first.h"
#define DUCKDB_V2_API_ALLOW_UNSTABLE 1
#include "duckdb.h"
#include "duckdb_v2.h"
#include "duckdb_static_extension.h"

#ifdef __cplusplus
extern "C" {
#endif
// Every statically linked extension has duckdb_extension_<name>_describe; it is registered with
// duckdb_register_static_extension before the first database is opened.
int32_t duckdb_extension_core_functions_describe(duckdb_extension_descriptor *);
int32_t duckdb_extension_autocomplete_describe(duckdb_extension_descriptor *);
int32_t duckdb_extension_icu_describe(duckdb_extension_descriptor *);
int32_t duckdb_extension_json_describe(duckdb_extension_descriptor *);
int32_t duckdb_extension_parquet_describe(duckdb_extension_descriptor *);
// httpfs (https://, s3:// and the like): not in DuckDB's static archive; built for the app by
// scripts/build-httpfs.sh from the sources DuckDB's own extension is built from.
int32_t duckdb_extension_httpfs_describe(duckdb_extension_descriptor *);
// fts (full-text search: PRAGMA create_fts_index, match_bm25, stem): not in DuckDB's static
// archive either; built for the app by scripts/build-fts.sh from DuckDB's duckdb-fts.
int32_t duckdb_extension_fts_describe(duckdb_extension_descriptor *);
// Not extensions but linked the same way: loading and installing extensions at run time, and
// the HTTP client that INSTALL uses.
int32_t duckdb_extension_loadable_extensions_describe(duckdb_extension_descriptor *);
int32_t duckdb_extension_httplib_describe(duckdb_extension_descriptor *);
#ifdef __cplusplus
}
#endif
