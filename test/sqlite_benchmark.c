/* Optional repeatable benchmark for the writer's journal insert pattern.
   Build with cc -O2 test/sqlite_benchmark.c -lsqlite3 -o /tmp/lac-sql-bench
   and run in a fresh scratch directory. No timings are acceptance gates. */
#define _POSIX_C_SOURCE 200809L
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC,&t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}
static void check(int result) {
    if (result!=SQLITE_OK) {fprintf(stderr,"SQLite benchmark: %s\n",sqlite3_errstr(result));exit(1);}
}
static void measure(int batch, int reuse) {
    char dbpath[]="writer-XXXXXX";
    int fd=mkstemp(dbpath);
    if (fd<0) exit(1);
    close(fd);
    sqlite3 *db=NULL;
    check(sqlite3_open(dbpath,&db));
    check(sqlite3_exec(db,"PRAGMA journal_mode=WAL;PRAGMA synchronous=FULL;"
        "CREATE TABLE journal_events(seq INTEGER PRIMARY KEY AUTOINCREMENT,session_id TEXT NOT NULL,kind TEXT NOT NULL,payload TEXT NOT NULL,created_at TEXT NOT NULL);"
        "CREATE INDEX journal_by_session ON journal_events(session_id);"
        "CREATE INDEX journal_by_session_kind ON journal_events(session_id,kind)",NULL,NULL,NULL));
    const char *sql="INSERT INTO journal_events (session_id,kind,payload,created_at) VALUES (?,?,?,?)";
    const char *data[]={"session","run_event.v1","lc1|event|prompt|6162|","2026-01-01T00:00:00Z"};
    double start=now();
    for (int i=0;i<4096/batch;i++) {
        check(sqlite3_exec(db,"BEGIN IMMEDIATE",NULL,NULL,NULL));
        sqlite3_stmt *stmt=NULL;
        for (int j=0;j<batch;j++) {
            if (!stmt) check(sqlite3_prepare_v2(db,sql,-1,&stmt,NULL));
            for (int k=0;k<4;k++) check(sqlite3_bind_text(stmt,k+1,data[k],-1,SQLITE_TRANSIENT));
            if (sqlite3_step(stmt)!=SQLITE_DONE) exit(1);
            if (reuse) {check(sqlite3_reset(stmt));check(sqlite3_clear_bindings(stmt));}
            else {check(sqlite3_finalize(stmt));stmt=NULL;}
        }
        if (stmt) check(sqlite3_finalize(stmt));
        check(sqlite3_exec(db,"COMMIT",NULL,NULL,NULL));
    }
    printf("batch=%d reuse=%d elapsed_ms=%.3f\n",batch,reuse,(now()-start)*1000);
    check(sqlite3_close(db));unlink(dbpath);
}
int main(void) {
    for (int batch=1;batch<=64;batch*=8)
        for (int trial=0;trial<4;trial++) measure(batch,trial%2);
    return 0;
}
