/* Test only. SQLite permits an authorizer to turn a PRAGMA into a no-op.
   A driver checking just the return code would accept this connection. */
#include <caml/mlvalues.h>
#include <sqlite3.h>

static int ignore_wal(void *unused, int op, const char *key, const char *value,
                      const char *db, const char *trigger) {
    (void)unused; (void)db; (void)trigger;
    if (op == SQLITE_PRAGMA && key && value && !sqlite3_stricmp(key, "journal_mode") &&
        !sqlite3_stricmp(value, "WAL")) return SQLITE_IGNORE;
    return SQLITE_OK;
}

static int setup(sqlite3 *db, char **error, const sqlite3_api_routines *api) {
    (void)error; (void)api;
    return sqlite3_set_authorizer(db, ignore_wal, NULL);
}

CAMLprim value test_sqlite_ignore_wal(value enable) {
    void (*extension)(void) = (void (*)(void))setup;
    if (Bool_val(enable)) return Val_bool(sqlite3_auto_extension(extension) == SQLITE_OK);
    return Val_bool(sqlite3_cancel_auto_extension(extension) != 0);
}
