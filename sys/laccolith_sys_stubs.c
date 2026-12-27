#include <caml/alloc.h>
#include <caml/callback.h>
#include <caml/custom.h>
#include <caml/fail.h>
#include <caml/memory.h>
#include <caml/mlvalues.h>
#include <caml/threads.h>

#include <curl/curl.h>
#include <sqlite3.h>
#include <stdlib.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#ifdef __APPLE__
#include <util.h>
#else
#include <pty.h>
#endif
#include <sys/file.h>
#include <unistd.h>
#include <string.h>

#include "laccolith_sys.h"

/* --- ABI & Capabilities --- */

CAMLprim value caml_laccolith_sys_abi_version(value v_unit) {
    CAMLparam1(v_unit);
    uint32_t version = laccolith_sys_abi_version();
    if (version != LACCOLITH_SYS_ABI_VERSION) caml_failwith("laccolith-sys ABI mismatch");
    CAMLreturn(Val_int((int)version));
}

CAMLprim value caml_laccolith_sys_capabilities(value v_unit) {
    CAMLparam1(v_unit);
    CAMLlocal1(v_res);
    laccolith_sys_caps_t caps;
    laccolith_sys_capabilities(&caps);
    if (caps.abi_version != LACCOLITH_SYS_ABI_VERSION) caml_failwith("laccolith-sys capability ABI mismatch");

    v_res = caml_alloc_tuple(7);
    Store_field(v_res, 0, Val_int((int)caps.abi_version));
    Store_field(v_res, 1, Val_bool(caps.has_openat_nofollow != 0));
    Store_field(v_res, 2, Val_bool(caps.has_pty != 0));
    Store_field(v_res, 3, Val_bool(caps.has_vt_mouse != 0));
    Store_field(v_res, 4, Val_bool(caps.is_tty != 0));
    Store_field(v_res, 5, Val_int((int)caps.term_cols));
    Store_field(v_res, 6, Val_int((int)caps.term_rows));
    CAMLreturn(v_res);
}

/* --- Workspace & Race-Safe Filesystem --- */

CAMLprim value caml_laccolith_sys_open_workspace(value v_root) {
    CAMLparam1(v_root);
    CAMLlocal1(v_pair);
    int32_t dirfd = -1;
    int32_t rc = laccolith_sys_open_workspace(String_val(v_root), &dirfd);
    v_pair = caml_alloc_tuple(2);
    Store_field(v_pair, 0, Val_int((int)rc));
    Store_field(v_pair, 1, Val_int((int)dirfd));
    CAMLreturn(v_pair);
}

CAMLprim value caml_laccolith_sys_close_workspace(value v_dirfd) {
    CAMLparam1(v_dirfd);
    int32_t rc = laccolith_sys_close_workspace((int32_t)Int_val(v_dirfd));
    CAMLreturn(Val_int((int)rc));
}

CAMLprim value caml_laccolith_sys_read_file_nofollow(value v_dirfd, value v_rel_path, value v_max_bytes) {
    CAMLparam3(v_dirfd, v_rel_path, v_max_bytes);
    CAMLlocal2(v_pair, v_data);
    uint8_t *buf = NULL;
    size_t len = 0;

    uint32_t mode = 0;
    int32_t rc = laccolith_sys_read_file_mode_nofollow_v2(
        (int32_t)Int_val(v_dirfd),
        String_val(v_rel_path),
        (size_t)Long_val(v_max_bytes),
        &buf,
        &len,
        &mode
    );

    if (rc == LACCOLITH_OK) {
        v_data = caml_alloc_string(len);
        if (len > 0 && buf != NULL) {
            memcpy(Bytes_val(v_data), buf, len);
        }
        laccolith_sys_free(buf);
    } else {
        v_data = caml_alloc_string(0);
    }

    v_pair = caml_alloc_tuple(3);
    Store_field(v_pair, 0, Val_int((int)rc));
    Store_field(v_pair, 1, v_data);
    Store_field(v_pair, 2, Val_int(mode));
    CAMLreturn(v_pair);
}

CAMLprim value caml_laccolith_sys_write_atomic_nofollow(value v_dirfd, value v_rel_path, value v_data) {
    CAMLparam3(v_dirfd, v_rel_path, v_data);
    size_t len = caml_string_length(v_data);
    int32_t rc = laccolith_sys_write_atomic_nofollow(
        (int32_t)Int_val(v_dirfd),
        String_val(v_rel_path),
        (const uint8_t *)String_val(v_data),
        len
    );
    CAMLreturn(Val_int((int)rc));
}

CAMLprim value caml_laccolith_sys_create_atomic_nofollow(value v_dirfd, value v_rel_path, value v_data) {
    CAMLparam3(v_dirfd, v_rel_path, v_data);
    size_t len = caml_string_length(v_data);
    int32_t rc = laccolith_sys_create_atomic_nofollow(
        (int32_t)Int_val(v_dirfd),
        String_val(v_rel_path),
        (const uint8_t *)String_val(v_data),
        len
    );
    CAMLreturn(Val_int((int)rc));
}

CAMLprim value caml_laccolith_sys_create_atomic_mode(value dirfd, value path, value data, value mode) {
    CAMLparam4(dirfd, path, data, mode);
    int32_t rc = laccolith_sys_create_atomic_mode_nofollow_v2(
        Int_val(dirfd), String_val(path), (const uint8_t *)String_val(data),
        caml_string_length(data), Int_val(mode));
    CAMLreturn(Val_int(rc));
}

CAMLprim value caml_laccolith_sys_move_nofollow(value dirfd, value src, value dst) {
    return Val_int(laccolith_sys_move_nofollow_v2(Int_val(dirfd), String_val(src), String_val(dst)));
}

CAMLprim value caml_laccolith_sys_unlink_nofollow(value dirfd, value path) {
    return Val_int(laccolith_sys_unlink_nofollow(Int_val(dirfd), String_val(path)));
}

/* Use a new open file description for each attempt. A dup would share the
   lock with another caller using the same workspace handle. */
CAMLprim value caml_laccolith_sys_try_lock(value dirfd) {
    int fd = openat(Int_val(dirfd), ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return Val_int(-1);
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return Val_int(-1);
    }
    return Val_int(fd);
}

/* These pointers refer to CAMLparam/CAMLlocal roots on the calling thread.
   Only read them with the runtime held. Defer exceptions until the native
   transfer or child has been cleaned up. */
typedef struct {
    value *should_cancel;
    value *exception;
    int cancelled;
} cancel_ctx_t;

static int poll_cancel(void *userdata) {
    cancel_ctx_t *ctx = userdata;
    if (ctx->cancelled) return 1;
    caml_acquire_runtime_system();
    value answer = caml_callback_exn(*ctx->should_cancel, Val_unit);
    if (Is_exception_result(answer)) {
        *ctx->exception = Extract_exception(answer);
        ctx->cancelled = 1;
    } else {
        ctx->cancelled = Bool_val(answer);
    }
    caml_release_runtime_system();
    return ctx->cancelled;
}

/* --- Process-Group Supervision --- */
int laccolith_openpty(int fds[2]) {
    return openpty(&fds[0], &fds[1], NULL, NULL, NULL);
}
int laccolith_child_stdio(int out, int err, int pty, int retained_lock_fd) {
    int in = pty ? out : open("/dev/null", O_RDONLY);
    if (in < 0 || (pty && ioctl(in, TIOCSCTTY, 0) < 0)) return -1;
    if (dup2(in, 0) < 0 || dup2(out, 1) < 0 || dup2(pty ? out : err, 2) < 0) return -1;
    /* Keep the same open file description until the trusted installer exits,
       even if its parent dies first. All ordinary child calls pass -1. */
    int first = 3;
    if (retained_lock_fd >= 0) {
        if (retained_lock_fd < 3 || dup2(retained_lock_fd, 3) < 0 || fcntl(3, F_SETFD, 0) < 0) return -1;
        first = 4;
    }
#ifdef __APPLE__
    for (int fd = getdtablesize() - 1; fd >= first; --fd) close(fd);
#else
    closefrom(first);
#endif
    return 0;
}


CAMLprim value caml_laccolith_sys_run_process(
    value v_cwd, value v_argv, value v_timeout_ms, value v_max_bytes, value v_options
) {
    CAMLparam5(v_cwd, v_argv, v_timeout_ms, v_max_bytes, v_options);
    CAMLlocal5(v_res, v_stdout, v_stderr, v_poll, v_exception);

    mlsize_t argc = Wosize_val(v_argv);
    const char **c_argv = (const char **)calloc(argc + 1, sizeof(char *));
    if (!c_argv) caml_raise_out_of_memory();

    char *c_cwd = strdup(String_val(v_cwd));
    for (mlsize_t i = 0; i < argc; i++) {
        c_argv[i] = strdup(String_val(Field(v_argv, i)));
    }
    c_argv[argc] = NULL;

    int pty = Bool_val(Field(v_options, 0));
    value env = Field(v_options, 1);
    mlsize_t count = Wosize_val(env);
    char **envp = calloc(count + 1, sizeof(char *));
    if (!envp) caml_raise_out_of_memory();
    for (mlsize_t i = 0; i < count; ++i) envp[i] = strdup(String_val(Field(env, i)));
    uint32_t timeout_ms = (uint32_t)Int_val(v_timeout_ms);
    size_t max_bytes = (size_t)Long_val(v_max_bytes);
    laccolith_sys_proc_result_t res;
    memset(&res, 0, sizeof(res));

    int retained_lock_fd = Int_val(Field(v_options, 2));
    value callback = Field(v_options, 3);
    laccolith_sys_cancel_fn check = NULL;
    if (Is_block(callback)) {
        v_poll = Field(callback, 0);
        check = poll_cancel;
    }
    cancel_ctx_t ctx = { &v_poll, &v_exception, 0 };
    caml_release_runtime_system();
    int32_t rc = laccolith_sys_run_process_v4(c_cwd, c_argv, timeout_ms, max_bytes,
        (const char *const *)envp, pty, retained_lock_fd, check, &ctx, &res);
    caml_acquire_runtime_system();

    for (mlsize_t i = 0; i < count; ++i) free(envp[i]);
    free(envp);
    free(c_cwd);
    for (mlsize_t i = 0; i < argc; i++) free((void *)c_argv[i]);
    free(c_argv);

    v_stdout = caml_alloc_string(res.stdout_len);
    if (res.stdout_len > 0 && res.stdout_buf != NULL) {
        memcpy(Bytes_val(v_stdout), res.stdout_buf, res.stdout_len);
    }
    laccolith_sys_free(res.stdout_buf);

    v_stderr = caml_alloc_string(res.stderr_len);
    if (res.stderr_len > 0 && res.stderr_buf != NULL) {
        memcpy(Bytes_val(v_stderr), res.stderr_buf, res.stderr_len);
    }
    laccolith_sys_free(res.stderr_buf);

    if (v_exception != Val_unit) caml_raise(v_exception);
    v_res = caml_alloc_tuple(8);
    Store_field(v_res, 0, Val_int((int)rc));
    Store_field(v_res, 1, Val_int((int)res.exit_code));
    Store_field(v_res, 2, Val_bool(res.timed_out != 0));
    Store_field(v_res, 3, Val_bool(res.truncated != 0));
    Store_field(v_res, 4, Val_bool(res.cleanup_observed != 0));
    Store_field(v_res, 5, v_stdout);
    Store_field(v_res, 6, v_stderr);
    Store_field(v_res, 7, Val_bool(ctx.cancelled != 0));
    CAMLreturn(v_res);
}

/* --- SQLite3 Bridge (WAL, parameterized, runtime-lock-free) --- */

#define Sqlite_val(v) (*((sqlite3 **)Data_custom_val(v)))

static void sqlite_finalize(value v_db) {
    sqlite3 *db = Sqlite_val(v_db);
    if (db != NULL) {
        sqlite3_close_v2(db);
        Sqlite_val(v_db) = NULL;
    }
}

static struct custom_operations sqlite_ops = {
    "laccolith.sqlite3",
    sqlite_finalize,
    custom_compare_default,
    custom_hash_default,
    custom_serialize_default,
    custom_deserialize_default,
    custom_compare_ext_default,
    custom_fixed_length_default
};

CAMLprim value caml_laccolith_sqlite_open(value v_path) {
    CAMLparam1(v_path);
    CAMLlocal1(v_db);
    char *path = strdup(String_val(v_path));
    sqlite3 *db = NULL;
    int rc;

    caml_release_runtime_system();
    rc = sqlite3_open_v2(
        path, &db,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
        NULL
    );
    if (rc == SQLITE_OK && db != NULL) {
        sqlite3_busy_timeout(db, 5000);
        sqlite3_exec(
            db,
            "PRAGMA journal_mode=WAL;"
            "PRAGMA synchronous=FULL;"
            "PRAGMA foreign_keys=ON;",
            NULL, NULL, NULL
        );
    }
    caml_acquire_runtime_system();
    free(path);

    if (rc != SQLITE_OK || db == NULL) {
        const char *msg = db ? sqlite3_errmsg(db) : "sqlite3_open_v2 failed";
        char errbuf[256];
        snprintf(errbuf, sizeof(errbuf), "%s", msg);
        if (db) sqlite3_close_v2(db);
        caml_failwith(errbuf);
    }

    v_db = caml_alloc_custom(&sqlite_ops, sizeof(sqlite3 *), 0, 1);
    Sqlite_val(v_db) = db;
    CAMLreturn(v_db);
}

CAMLprim value caml_laccolith_sqlite_close(value v_db) {
    CAMLparam1(v_db);
    sqlite3 *db = Sqlite_val(v_db);
    if (db != NULL) {
        Sqlite_val(v_db) = NULL;
        caml_release_runtime_system();
        sqlite3_close_v2(db);
        caml_acquire_runtime_system();
    }
    CAMLreturn(Val_unit);
}

CAMLprim value caml_laccolith_sqlite_exec(value v_db, value v_sql, value v_params) {
    CAMLparam3(v_db, v_sql, v_params);
    sqlite3 *db = Sqlite_val(v_db);
    if (db == NULL) caml_failwith("sqlite3 handle closed");

    char *sql = strdup(String_val(v_sql));
    mlsize_t nparams = Wosize_val(v_params);
    char **params = nparams > 0 ? (char **)calloc(nparams, sizeof(char *)) : NULL;
    size_t *lens = nparams > 0 ? (size_t *)calloc(nparams, sizeof(size_t)) : NULL;
    for (mlsize_t i = 0; i < nparams; i++) {
        value vp = Field(v_params, i);
        lens[i] = caml_string_length(vp);
        params[i] = (char *)malloc(lens[i] + 1);
        memcpy(params[i], String_val(vp), lens[i]);
        params[i][lens[i]] = '\0';
    }

    char errbuf[256];
    errbuf[0] = '\0';
    int ok = 1;

    caml_release_runtime_system();
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        snprintf(errbuf, sizeof(errbuf), "prepare: %s", sqlite3_errmsg(db));
        ok = 0;
    } else {
        for (mlsize_t i = 0; i < nparams; i++) {
            sqlite3_bind_text(stmt, (int)(i + 1), params[i], (int)lens[i], SQLITE_TRANSIENT);
        }
        rc = sqlite3_step(stmt);
        if (rc != SQLITE_DONE && rc != SQLITE_ROW) {
            snprintf(errbuf, sizeof(errbuf), "step: %s", sqlite3_errmsg(db));
            ok = 0;
        }
        sqlite3_finalize(stmt);
    }
    caml_acquire_runtime_system();

    free(sql);
    for (mlsize_t i = 0; i < nparams; i++) free(params[i]);
    free(params);
    free(lens);

    if (!ok) caml_failwith(errbuf);
    CAMLreturn(Val_unit);
}

CAMLprim value caml_laccolith_sqlite_query(value v_db, value v_sql, value v_params) {
    CAMLparam3(v_db, v_sql, v_params);
    CAMLlocal4(v_list, v_cons, v_row, v_cell);
    sqlite3 *db = Sqlite_val(v_db);
    if (db == NULL) caml_failwith("sqlite3 handle closed");

    const char *sql = String_val(v_sql);
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL);
    if (rc != SQLITE_OK) {
        caml_failwith(sqlite3_errmsg(db));
    }

    mlsize_t nparams = Wosize_val(v_params);
    for (mlsize_t i = 0; i < nparams; i++) {
        value vp = Field(v_params, i);
        sqlite3_bind_text(stmt, (int)(i + 1), String_val(vp), (int)caml_string_length(vp), SQLITE_TRANSIENT);
    }

    v_list = Val_emptylist;
    int ncols = sqlite3_column_count(stmt);
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        v_row = caml_alloc(ncols, 0);
        for (int c = 0; c < ncols; c++) {
            const unsigned char *txt = sqlite3_column_text(stmt, c);
            int nbytes = sqlite3_column_bytes(stmt, c);
            if (txt == NULL) {
                v_cell = caml_alloc_string(0);
            } else {
                v_cell = caml_alloc_string(nbytes);
                memcpy(Bytes_val(v_cell), txt, nbytes);
            }
            Store_field(v_row, c, v_cell);
        }
        v_cons = caml_alloc(2, 0);
        Store_field(v_cons, 0, v_row);
        Store_field(v_cons, 1, v_list);
        v_list = v_cons;
    }

    if (rc != SQLITE_DONE) {
        char errbuf[256];
        snprintf(errbuf, sizeof(errbuf), "query: %s", sqlite3_errmsg(db));
        sqlite3_finalize(stmt);
        caml_failwith(errbuf);
    }
    sqlite3_finalize(stmt);
    CAMLreturn(v_list);
}

/* --- libcurl HTTP/2 + SSE Streaming Bridge --- */

typedef struct {
    value *on_chunk;
    cancel_ctx_t cancel;
} curl_stream_ctx_t;

static int curl_progress_cb(void *userdata, curl_off_t dltotal, curl_off_t dlnow,
                            curl_off_t ultotal, curl_off_t ulnow) {
    (void)dltotal; (void)dlnow; (void)ultotal; (void)ulnow;
    return poll_cancel(userdata);
}

static size_t curl_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    size_t total = size * nmemb;
    curl_stream_ctx_t *ctx = (curl_stream_ctx_t *)userdata;
    if (ctx->cancel.cancelled) return 0;

    caml_acquire_runtime_system();
    value v_chunk = caml_alloc_string(total);
    if (total > 0) memcpy(Bytes_val(v_chunk), ptr, total);
    value answer = caml_callback_exn(*ctx->on_chunk, v_chunk);
    if (Is_exception_result(answer)) {
        *ctx->cancel.exception = Extract_exception(answer);
        ctx->cancel.cancelled = 1;
    } else if (!Bool_val(answer)) {
        ctx->cancel.cancelled = 1;
    }
    caml_release_runtime_system();
    return ctx->cancel.cancelled ? 0 : total;
}

CAMLprim value caml_laccolith_http_post_stream(
    value v_url, value v_headers, value v_body, value v_timeout_ms, value v_cb
) {
    CAMLparam5(v_url, v_headers, v_body, v_timeout_ms, v_cb);
    CAMLlocal5(v_res, v_err, v_chunk_cb, v_poll, v_exception);

    char *url = strdup(String_val(v_url));
    size_t body_len = caml_string_length(v_body);
    char *body = (char *)malloc(body_len + 1);
    memcpy(body, String_val(v_body), body_len);
    body[body_len] = '\0';

    struct curl_slist *hdrs = NULL;
    mlsize_t nhdrs = Wosize_val(v_headers);
    for (mlsize_t i = 0; i < nhdrs; i++) {
        hdrs = curl_slist_append(hdrs, String_val(Field(v_headers, i)));
    }

    long timeout_ms = Long_val(v_timeout_ms);
    v_chunk_cb = Field(v_cb, 0);
    v_poll = Field(v_cb, 1);
    curl_stream_ctx_t ctx = { &v_chunk_cb, { &v_poll, &v_exception, 0 } };
    long http_status = 0;
    CURLcode code = CURLE_FAILED_INIT;
    char errbuf[CURL_ERROR_SIZE];
    errbuf[0] = '\0';

    caml_release_runtime_system();

    CURL *curl = curl_easy_init();
    if (curl != NULL) {
        curl_easy_setopt(curl, CURLOPT_URL, url);
        curl_easy_setopt(curl, CURLOPT_POST, 1L);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_len);
        if (hdrs != NULL) curl_easy_setopt(curl, CURLOPT_HTTPHEADER, hdrs);
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, curl_write_cb);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, &ctx);
        curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, curl_progress_cb);
        curl_easy_setopt(curl, CURLOPT_XFERINFODATA, &ctx.cancel);
        curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, errbuf);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
        if (timeout_ms > 0) curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, timeout_ms);
        code = curl_easy_perform(curl);
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &http_status);
        curl_easy_cleanup(curl);
    }

    caml_acquire_runtime_system();

    if (hdrs != NULL) curl_slist_free_all(hdrs);
    free(url);
    free(body);

    if (v_exception != Val_unit) caml_raise(v_exception);
    v_err = caml_copy_string(errbuf[0] ? errbuf : curl_easy_strerror(code));
    v_res = caml_alloc_tuple(4);
    Store_field(v_res, 0, Val_int((int)http_status));
    Store_field(v_res, 1, Val_int((int)code));
    Store_field(v_res, 2, Val_bool(ctx.cancel.cancelled != 0));
    Store_field(v_res, 3, v_err);
    CAMLreturn(v_res);
}

typedef struct {
    char *data;
    size_t len;
    size_t cap;
    size_t max_bytes;
} curl_buf_t;

static size_t curl_buf_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    size_t total = size * nmemb;
    curl_buf_t *b = (curl_buf_t *)userdata;
    if (b->len + total > b->max_bytes) return 0;
    if (b->len + total + 1 > b->cap) {
        size_t new_cap = b->cap == 0 ? 4096 : b->cap * 2;
        while (new_cap < b->len + total + 1) new_cap *= 2;
        char *next = (char *)realloc(b->data, new_cap);
        if (!next) return 0;
        b->data = next;
        b->cap = new_cap;
    }
    memcpy(b->data + b->len, ptr, total);
    b->len += total;
    b->data[b->len] = '\0';
    return total;
}

CAMLprim value caml_laccolith_http_get(
    value v_url, value v_headers, value v_timeout_ms
) {
    CAMLparam3(v_url, v_headers, v_timeout_ms);
    CAMLlocal3(v_res, v_body, v_err);

    char *url = strdup(String_val(v_url));
    struct curl_slist *hdrs = NULL;
    mlsize_t nhdrs = Wosize_val(v_headers);
    for (mlsize_t i = 0; i < nhdrs; i++) {
        hdrs = curl_slist_append(hdrs, String_val(Field(v_headers, i)));
    }

    long timeout_ms = Long_val(v_timeout_ms);
    curl_buf_t buf = { NULL, 0, 0, 2 * 1024 * 1024 };
    long http_status = 0;
    CURLcode code = CURLE_FAILED_INIT;
    char errbuf[CURL_ERROR_SIZE];
    errbuf[0] = '\0';

    caml_release_runtime_system();
    CURL *curl = curl_easy_init();
    if (curl != NULL) {
        curl_easy_setopt(curl, CURLOPT_URL, url);
        if (hdrs != NULL) curl_easy_setopt(curl, CURLOPT_HTTPHEADER, hdrs);
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, curl_buf_write_cb);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, &buf);
        curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, errbuf);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
        if (timeout_ms > 0) curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, timeout_ms);
        code = curl_easy_perform(curl);
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &http_status);
        curl_easy_cleanup(curl);
    }
    caml_acquire_runtime_system();

    if (hdrs != NULL) curl_slist_free_all(hdrs);
    free(url);

    v_body = caml_alloc_string(buf.len);
    if (buf.len > 0 && buf.data != NULL) {
        memcpy(Bytes_val(v_body), buf.data, buf.len);
    }
    free(buf.data);

    v_err = caml_copy_string(errbuf[0] ? errbuf : curl_easy_strerror(code));
    v_res = caml_alloc_tuple(4);
    Store_field(v_res, 0, Val_int((int)http_status));
    Store_field(v_res, 1, Val_int((int)code));
    Store_field(v_res, 2, v_body);
    Store_field(v_res, 3, v_err);
    CAMLreturn(v_res);
}

/* --- Terminal Raw Mode, SGR Mouse & Synchronized Output --- */

#include <poll.h>
#include <termios.h>
#include <unistd.h>

static struct termios g_saved_termios;
static int g_in_raw_mode = 0;

static void write_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n <= 0) break;
        off += (size_t)n;
    }
}

int32_t laccolith_sys_term_enter_raw(void) {
    if (!isatty(STDIN_FILENO) || !isatty(STDOUT_FILENO)) {
        return LACCOLITH_ERR_UNAVAILABLE;
    }
    if (g_in_raw_mode) return LACCOLITH_OK;
    if (tcgetattr(STDIN_FILENO, &g_saved_termios) != 0) {
        return LACCOLITH_ERR_IO;
    }
    struct termios raw = g_saved_termios;
    cfmakeraw(&raw);
    raw.c_cc[VMIN] = 0;
    raw.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSANOW, &raw) != 0) {
        return LACCOLITH_ERR_IO;
    }
    g_in_raw_mode = 1;
    /* Alt screen + hide cursor + bracketed paste + SGR mouse (click/drag/hover) + Kitty keyboard */
    const char *init_seq =
        "\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h\x1b[>1u";
    write_all_fd(STDOUT_FILENO, (const uint8_t *)init_seq, strlen(init_seq));
    return LACCOLITH_OK;
}

int32_t laccolith_sys_term_leave_raw(void) {
    if (!g_in_raw_mode) return LACCOLITH_OK;
    const char *exit_seq =
        "\x1b[<u\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l\x1b[?2004l\x1b[?25h\x1b[?1049l";
    write_all_fd(STDOUT_FILENO, (const uint8_t *)exit_seq, strlen(exit_seq));
    tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_termios);
    g_in_raw_mode = 0;
    return LACCOLITH_OK;
}

int32_t laccolith_sys_term_write_sync(const uint8_t *data, size_t len) {
    const char *begin_sync = "\x1b[?2026h";
    const char *end_sync = "\x1b[?2026l";
    write_all_fd(STDOUT_FILENO, (const uint8_t *)begin_sync, 8);
    if (data != NULL && len > 0) {
        write_all_fd(STDOUT_FILENO, data, len);
    }
    write_all_fd(STDOUT_FILENO, (const uint8_t *)end_sync, 8);
    return LACCOLITH_OK;
}

int32_t laccolith_sys_term_read_input(
    uint32_t timeout_ms, uint8_t *out_buf, size_t max_len, size_t *out_len
) {
    if (!out_buf || !out_len || max_len == 0) return LACCOLITH_ERR_INVALID_PATH;
    *out_len = 0;
    struct pollfd pfd;
    pfd.fd = STDIN_FILENO;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int prc = poll(&pfd, 1, (int)timeout_ms);
    if (prc <= 0) return LACCOLITH_OK;
    if (pfd.revents & POLLIN) {
        ssize_t n = read(STDIN_FILENO, out_buf, max_len);
        if (n > 0) *out_len = (size_t)n;
    }
    return LACCOLITH_OK;
}

CAMLprim value caml_laccolith_term_enter_raw(value v_unit) {
    CAMLparam1(v_unit);
    CAMLreturn(Val_int((int)laccolith_sys_term_enter_raw()));
}

CAMLprim value caml_laccolith_term_leave_raw(value v_unit) {
    CAMLparam1(v_unit);
    CAMLreturn(Val_int((int)laccolith_sys_term_leave_raw()));
}

CAMLprim value caml_laccolith_term_write_sync(value v_data) {
    CAMLparam1(v_data);
    size_t len = caml_string_length(v_data);
    int32_t rc = laccolith_sys_term_write_sync((const uint8_t *)String_val(v_data), len);
    CAMLreturn(Val_int((int)rc));
}

CAMLprim value caml_laccolith_term_read_input(value v_timeout_ms) {
    CAMLparam1(v_timeout_ms);
    CAMLlocal1(v_str);
    uint8_t buf[1024];
    size_t out_len = 0;
    uint32_t timeout_ms = (uint32_t)Int_val(v_timeout_ms);

    caml_release_runtime_system();
    laccolith_sys_term_read_input(timeout_ms, buf, sizeof(buf), &out_len);
    caml_acquire_runtime_system();

    v_str = caml_alloc_string(out_len);
    if (out_len > 0) memcpy(Bytes_val(v_str), buf, out_len);
    CAMLreturn(v_str);
}

#include <dirent.h>
#include <errno.h>
#include <sys/stat.h>

/* Each step starts from the previously opened directory. Return file kind
   and executable bit from fstatat so callers need no pathname traversal. */
CAMLprim value caml_laccolith_sys_directory(value root, value rel, value create) {
    CAMLparam3(root, rel, create);
    CAMLlocal5(result, entries, pair, name, cell);
    int rc = 0;
    entries = Val_emptylist;
    const int flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW;
    int fd = openat(Int_val(root), ".", flags);
    char *path = strdup(String_val(rel));
    if (!path || fd < 0) { rc = 7; goto done; }
    if (path[0] == '/' || strlen(path) != caml_string_length(rel)) { rc = 1; goto done; }
    char *save = NULL;
    for (char *part = strtok_r(path, "/", &save); part; part = strtok_r(NULL, "/", &save)) {
        if (!strcmp(part, ".") || !strcmp(part, "..")) { rc = 1; goto done; }
        if (Bool_val(create) && mkdirat(fd, part, 0755) < 0 && errno != EEXIST) {
            rc = 7; goto done;
        }
        int next = openat(fd, part, flags);
        if (next < 0) { rc = errno == ENOENT ? 4 : 7; goto done; }
        close(fd);
        fd = next;
    }
    if (!Bool_val(create)) {
        DIR *dir = fdopendir(fd);
        if (!dir) { rc = 7; goto done; }
        int count = 0;
        for (;;) {
            errno = 0;
            struct dirent *item = readdir(dir);
            if (!item) { if (errno) rc = 7; break; }
            if (!strcmp(item->d_name, ".") || !strcmp(item->d_name, "..")) continue;
            if (++count > 16384) { rc = 6; break; }
            struct stat st;
            if (fstatat(fd, item->d_name, &st, AT_SYMLINK_NOFOLLOW) < 0) { rc = 7; break; }
            int kind = S_ISDIR(st.st_mode) ? 1 :
                S_ISREG(st.st_mode) && st.st_nlink == 1 ? ((st.st_mode & 0111) ? 3 : 2) : 0;
            name = caml_copy_string(item->d_name);
            pair = caml_alloc_tuple(2);
            Store_field(pair, 0, name);
            Store_field(pair, 1, Val_int(kind));
            cell = caml_alloc(2, 0);
            Store_field(cell, 0, pair);
            Store_field(cell, 1, entries);
            entries = cell;
        }
        closedir(dir);
        fd = -1;
    }
done:
    free(path);
    if (fd >= 0) close(fd);
    result = caml_alloc_tuple(2);
    Store_field(result, 0, Val_int(rc));
    Store_field(result, 1, entries);
    CAMLreturn(result);
}
