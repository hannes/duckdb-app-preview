// The system's SQLite (libsqlite3, part of macOS) for the Quick Look preview of SQLite files.
// sqlite3_db_config takes its arguments C's variadic way, which Swift cannot call; this is
// the one form of it the preview needs.
#ifndef CPREVIEWSQLITE_H
#define CPREVIEWSQLITE_H

#include <sqlite3.h>

/// sqlite3_db_config(db, option, value, &now) for the options that take an int and report
/// what the setting is afterwards. Returns SQLite's result code; `now` is -1 when SQLite did
/// not say.
int preview_sqlite_db_config(sqlite3 *db, int option, int value, int *now);

#endif
