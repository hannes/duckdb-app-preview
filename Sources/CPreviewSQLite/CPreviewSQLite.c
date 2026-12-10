#include "CPreviewSQLite.h"

int preview_sqlite_db_config(sqlite3 *db, int option, int value, int *now) {
    int found = -1;
    int result = sqlite3_db_config(db, option, value, &found);
    if (now) *now = found;
    return result;
}
