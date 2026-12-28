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
#include <stdio.h>
#include <errno.h>
#ifdef _WIN32
#include <windows.h>
#include "windows_files.h"
#else
#include <pthread.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#endif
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
    /* Query the scalar version before writing into a potentially incompatible
       caller-owned structure. Also verify the version in the result. */
    if (laccolith_sys_abi_version() != LACCOLITH_SYS_ABI_VERSION)
        caml_failwith("laccolith-sys capability ABI mismatch");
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

CAMLprim value caml_laccolith_sys_term_size(value unit) {
    CAMLparam1(unit);
    CAMLlocal1(pair);
    uint32_t cols, rows;
    laccolith_sys_term_size_v5(&cols, &rows);
    pair = caml_alloc_tuple(2);
    Store_field(pair, 0, Val_int(cols));
    Store_field(pair, 1, Val_int(rows));
    CAMLreturn(pair);
}

CAMLprim value caml_laccolith_sys_sync_parent(value dirfd, value path) {
    return Val_int(laccolith_sys_sync_parent_v5(Int_val(dirfd), String_val(path)));
}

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
#ifdef _WIN32
    return Val_int(laccolith_win_try_lock(Int_val(dirfd)));
#else
    int fd = openat(Int_val(dirfd), ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return Val_int(-1);
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return Val_int(-1);
    }
    return Val_int(fd);
#endif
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
static void free_strings(char **items) {
    if (items) {
        for (char **item = items; *item; ++item) free(*item);
        free(items);
    }
}

static char **copy_strings(value values) {
    mlsize_t count = Wosize_val(values);
    char **items = calloc(count + 1, sizeof(*items));
    if (!items) return NULL;
    for (mlsize_t i = 0; i < count; ++i) {
        items[i] = strdup(String_val(Field(values, i)));
        if (!items[i]) { free_strings(items); return NULL; }
    }
    return items;
}

CAMLprim value caml_laccolith_sys_run_process(
    value v_cwd, value v_argv, value v_timeout_ms, value v_max_bytes, value v_options
) {
    CAMLparam5(v_cwd, v_argv, v_timeout_ms, v_max_bytes, v_options);
    CAMLlocal5(v_res, v_stdout, v_stderr, v_poll, v_exception);

    char *c_cwd = strdup(String_val(v_cwd));
    char **c_argv = copy_strings(v_argv);
    char **envp = copy_strings(Field(v_options, 1));
    if (!c_cwd || !c_argv || !envp) {
        free(c_cwd);
        free_strings(c_argv);
        free_strings(envp);
        caml_raise_out_of_memory();
    }
    int pty = Bool_val(Field(v_options, 0));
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
    int32_t rc = laccolith_sys_run_process_v4(c_cwd, (const char *const *)c_argv, timeout_ms, max_bytes,
        (const char *const *)envp, pty, retained_lock_fd, check, &ctx, &res);
    caml_acquire_runtime_system();

    free_strings(envp);
    free(c_cwd);
    free_strings(c_argv);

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
    if (!path) caml_raise_out_of_memory();
    sqlite3 *db = NULL;
    int rc;

    caml_release_runtime_system();
    rc = sqlite3_open_v2(
        path, &db,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
        NULL
    );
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

/* Prepare on the SQLite owner. SQLITE_TRANSIENT copies even embedded NUL
   bytes before we yield the OCaml runtime. No OCaml pointers escape. */
static sqlite3_stmt *sqlite_prepare(value v_db, value v_sql, value v_params) {
    sqlite3 *db = Sqlite_val(v_db);
    if (db == NULL) caml_failwith("sqlite3 handle closed");
    sqlite3_stmt *stmt = NULL;
    int rc = sqlite3_prepare_v2(db, String_val(v_sql), -1, &stmt, NULL);
    if (rc != SQLITE_OK) caml_failwith(sqlite3_errmsg(db));
    if (stmt == NULL) caml_failwith("empty SQLite statement");
    mlsize_t count = Wosize_val(v_params);
    if (count != (mlsize_t)sqlite3_bind_parameter_count(stmt)) {
        sqlite3_finalize(stmt);
        caml_failwith("SQLite parameter count mismatch");
    }
    for (mlsize_t i = 0; i < count; i++) {
        value v = Field(v_params, i);
        rc = sqlite3_bind_text64(stmt, (int)i + 1, String_val(v),
                                 caml_string_length(v), SQLITE_TRANSIENT, SQLITE_UTF8);
        if (rc != SQLITE_OK) {
            char message[256];
            snprintf(message, sizeof(message), "SQLite bind: %s", sqlite3_errmsg(db));
            sqlite3_finalize(stmt);
            caml_failwith(message);
        }
    }
    return stmt;
}

CAMLprim value caml_laccolith_sqlite_exec(value v_db, value v_sql, value v_params) {
    CAMLparam3(v_db, v_sql, v_params);
    sqlite3_stmt *stmt = sqlite_prepare(v_db, v_sql, v_params);
    sqlite3 *db = sqlite3_db_handle(stmt);
    char message[256];
    caml_release_runtime_system();
    int rc;
    do { rc = sqlite3_step(stmt); } while (rc == SQLITE_ROW);
    int finished = sqlite3_finalize(stmt);
    if (rc != SQLITE_DONE || finished != SQLITE_OK)
        snprintf(message, sizeof(message), "SQLite step: %s", sqlite3_errmsg(db));
    caml_acquire_runtime_system();
    if (rc != SQLITE_DONE || finished != SQLITE_OK) caml_failwith(message);
    CAMLreturn(Val_unit);
}

CAMLprim value caml_laccolith_sqlite_query(value v_db, value v_sql, value v_params) {
    CAMLparam3(v_db, v_sql, v_params);
    CAMLlocal4(v_list, v_cons, v_row, v_cell);
    sqlite3_stmt *stmt = sqlite_prepare(v_db, v_sql, v_params);
    sqlite3 *db = sqlite3_db_handle(stmt);
    int rc;
    v_list = Val_emptylist;
    int ncols = sqlite3_column_count(stmt);
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        v_row = caml_alloc(ncols, 0);
        for (int c = 0; c < ncols; c++) {
            if (sqlite3_column_type(stmt, c) == SQLITE_NULL) {
                v_cell = caml_alloc_string(0);
            } else {
                const unsigned char *txt = sqlite3_column_text(stmt, c);
                if (txt == NULL) {
                    sqlite3_finalize(stmt);
                    caml_failwith("SQLite could not read a result column");
                }
                int nbytes = sqlite3_column_bytes(stmt, c);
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
    if (sqlite3_finalize(stmt) != SQLITE_OK) caml_failwith(sqlite3_errmsg(db));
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
    if (size && nmemb > SIZE_MAX / size) return 0;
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

static CURLcode curl_startup = CURLE_FAILED_INIT;

#ifdef _WIN32
static INIT_ONCE curl_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK init_curl(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once; (void)parameter; (void)context;
    curl_startup = curl_global_init(CURL_GLOBAL_DEFAULT);
    return TRUE;
}

static int ensure_curl(void) {
    return InitOnceExecuteOnce(&curl_once, init_curl, NULL, NULL) != 0;
}
#else
static pthread_once_t curl_once = PTHREAD_ONCE_INIT;

static void init_curl(void) {
    curl_startup = curl_global_init(CURL_GLOBAL_DEFAULT);
}

static int ensure_curl(void) {
    return pthread_once(&curl_once, init_curl) == 0;
}
#endif

static struct curl_slist *copy_headers(value headers) {
    struct curl_slist *list = NULL;
    for (mlsize_t i = 0; i < Wosize_val(headers); ++i) {
        struct curl_slist *next = curl_slist_append(list, String_val(Field(headers, i)));
        if (!next) {
            curl_slist_free_all(list);
            caml_raise_out_of_memory();
        }
        list = next;
    }
    return list;
}

/* The progress callback can be idle for a second or more before the first
   byte. Bound the native poll too, so a local stop can promptly join the
   worker even when the peer has sent no headers. */
static CURLcode perform_cancellable(CURL *curl, cancel_ctx_t *cancel) {
    if (poll_cancel(cancel)) return CURLE_ABORTED_BY_CALLBACK;
    CURLM *multi = curl_multi_init();
    if (!multi) return CURLE_OUT_OF_MEMORY;
    CURLcode code = CURLE_FAILED_INIT;
    if (curl_multi_add_handle(multi, curl) != CURLM_OK) goto done;
    for (;;) {
        int active = 0;
        if (curl_multi_perform(multi, &active) != CURLM_OK) break;
        if (!active) {
            int pending;
            CURLMsg *message = curl_multi_info_read(multi, &pending);
            if (message && message->msg == CURLMSG_DONE && message->easy_handle == curl)
                code = message->data.result;
            break;
        }
        if (poll_cancel(cancel)) { code = CURLE_ABORTED_BY_CALLBACK; break; }
        int ready;
        if (curl_multi_poll(multi, NULL, 0, 50, &ready) != CURLM_OK) break;
    }
    if (curl_multi_remove_handle(multi, curl) != CURLM_OK && code == CURLE_OK)
        code = CURLE_RECV_ERROR;
done:
    if (curl_multi_cleanup(multi) != CURLM_OK && code == CURLE_OK)
        code = CURLE_RECV_ERROR;
    return code;
}

static CURLcode http_transfer(const char *url, struct curl_slist *headers,
                              const char *body, size_t body_len, long timeout_ms,
                              curl_write_callback write_cb, void *sink, cancel_ctx_t *cancel,
                              long *http_status, char errbuf[CURL_ERROR_SIZE]) {
    if (!ensure_curl()) return CURLE_FAILED_INIT;
    if (curl_startup != CURLE_OK) return curl_startup;
    CURL *curl = curl_easy_init();
    if (!curl) return CURLE_FAILED_INIT;
    CURLcode code;
#define SET_OPTION(option, arg) do { \
    code = curl_easy_setopt(curl, option, arg); \
    if (code != CURLE_OK) goto cleanup; \
} while (0)
    SET_OPTION(CURLOPT_ERRORBUFFER, errbuf);
    SET_OPTION(CURLOPT_URL, url);
    if (body) {
        SET_OPTION(CURLOPT_POST, 1L);
        SET_OPTION(CURLOPT_POSTFIELDS, body);
        SET_OPTION(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_len);
    }
    if (headers) SET_OPTION(CURLOPT_HTTPHEADER, headers);
    SET_OPTION(CURLOPT_WRITEFUNCTION, write_cb);
    SET_OPTION(CURLOPT_WRITEDATA, sink);
    SET_OPTION(CURLOPT_XFERINFOFUNCTION, curl_progress_cb);
    SET_OPTION(CURLOPT_XFERINFODATA, cancel);
    SET_OPTION(CURLOPT_NOPROGRESS, 0L);
    SET_OPTION(CURLOPT_NOSIGNAL, 1L);
    if (timeout_ms > 0) SET_OPTION(CURLOPT_TIMEOUT_MS, timeout_ms);
#undef SET_OPTION
    code = perform_cancellable(curl, cancel);
    CURLcode info = curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, http_status);
    if (code == CURLE_OK) code = info;
cleanup:
    curl_easy_cleanup(curl);
    return code;
}

CAMLprim value caml_laccolith_http_post_stream(
    value v_url, value v_headers, value v_body, value v_timeout_ms, value v_cb
) {
    CAMLparam5(v_url, v_headers, v_body, v_timeout_ms, v_cb);
    CAMLlocal5(v_res, v_err, v_chunk_cb, v_poll, v_exception);

    struct curl_slist *headers = copy_headers(v_headers);
    char *url = strdup(String_val(v_url));
    size_t body_len = caml_string_length(v_body);
    char *body = malloc(body_len + 1);
    if (!url || !body) {
        free(url); free(body); curl_slist_free_all(headers);
        caml_raise_out_of_memory();
    }
    memcpy(body, String_val(v_body), body_len);
    body[body_len] = '\0';
    long timeout_ms = Long_val(v_timeout_ms);
    v_chunk_cb = Field(v_cb, 0);
    v_poll = Field(v_cb, 1);
    curl_stream_ctx_t ctx = { &v_chunk_cb, { &v_poll, &v_exception, 0 } };
    long http_status = 0;
    char errbuf[CURL_ERROR_SIZE] = {0};

    caml_release_runtime_system();
    CURLcode code = http_transfer(url, headers, body, body_len, timeout_ms,
        curl_write_cb, &ctx, &ctx.cancel, &http_status, errbuf);
    curl_slist_free_all(headers);
    free(url);
    free(body);
    caml_acquire_runtime_system();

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
    if (size && nmemb > SIZE_MAX / size) return 0;
    size_t total = size * nmemb;
    curl_buf_t *b = (curl_buf_t *)userdata;
    if (total > b->max_bytes - b->len) return 0;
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
    value v_url, value v_headers, value v_timeout_ms, value v_poll
) {
    CAMLparam4(v_url, v_headers, v_timeout_ms, v_poll);
    CAMLlocal4(v_res, v_body, v_err, v_exception);
    struct curl_slist *headers = copy_headers(v_headers);
    char *url = strdup(String_val(v_url));
    if (!url) { curl_slist_free_all(headers); caml_raise_out_of_memory(); }
    long timeout_ms = Long_val(v_timeout_ms);
    curl_buf_t buf = { NULL, 0, 0, 2 * 1024 * 1024 };
    cancel_ctx_t cancel = { &v_poll, &v_exception, 0 };
    long http_status = 0;
    char errbuf[CURL_ERROR_SIZE] = {0};

    caml_release_runtime_system();
    CURLcode code = http_transfer(url, headers, NULL, 0, timeout_ms,
        curl_buf_write_cb, &buf, &cancel, &http_status, errbuf);
    curl_slist_free_all(headers);
    free(url);
    caml_acquire_runtime_system();

    if (v_exception != Val_unit) { free(buf.data); caml_raise(v_exception); }
    v_body = caml_alloc_string(buf.len);
    if (buf.len) memcpy(Bytes_val(v_body), buf.data, buf.len);
    free(buf.data);
    v_err = caml_copy_string(errbuf[0] ? errbuf : curl_easy_strerror(code));
    v_res = caml_alloc_tuple(5);
    Store_field(v_res, 0, Val_int((int)http_status));
    Store_field(v_res, 1, Val_int((int)code));
    Store_field(v_res, 2, v_body);
    Store_field(v_res, 3, v_err);
    Store_field(v_res, 4, Val_bool(cancel.cancelled != 0));
    CAMLreturn(v_res);
}

/* --- Terminal Raw Mode, SGR Mouse & Synchronized Output --- */

#ifndef _WIN32
#include <poll.h>
#include <termios.h>
#include <unistd.h>

static struct termios g_saved_termios;
static int g_in_raw_mode = 0;

static int write_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return LACCOLITH_ERR_IO;
        off += (size_t)n;
    }
    return LACCOLITH_OK;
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
    /* Alt screen + hide cursor + bracketed paste + SGR mouse (click/wheel) + Kitty keyboard */
    const char *init_seq =
        "\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1000h\x1b[?1006h\x1b[>1u";
    if (write_all_fd(STDOUT_FILENO, (const uint8_t *)init_seq, strlen(init_seq)) != LACCOLITH_OK) {
        laccolith_sys_term_leave_raw();
        return LACCOLITH_ERR_IO;
    }
    return LACCOLITH_OK;
}

int32_t laccolith_sys_term_leave_raw(void) {
    if (!g_in_raw_mode) return LACCOLITH_OK;
    const char *exit_seq =
        "\x1b[<u\x1b[?1006l\x1b[?1000l\x1b[?2004l\x1b[?25h\x1b[?1049l";
    int rc = write_all_fd(STDOUT_FILENO, (const uint8_t *)exit_seq, strlen(exit_seq));
    if (tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_termios) != 0) return LACCOLITH_ERR_IO;
    g_in_raw_mode = 0;
    return rc;
}

int32_t laccolith_sys_term_write_sync(const uint8_t *data, size_t len) {
    const char *begin_sync = "\x1b[?2026h";
    const char *end_sync = "\x1b[?2026l";
    int rc = write_all_fd(STDOUT_FILENO, (const uint8_t *)begin_sync, 8);
    if (rc == LACCOLITH_OK && data != NULL && len > 0)
        rc = write_all_fd(STDOUT_FILENO, data, len);
    /* Always try to release synchronized output after a short write. */
    int end = write_all_fd(STDOUT_FILENO, (const uint8_t *)end_sync, 8);
    return rc == LACCOLITH_OK ? end : rc;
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
    if (prc < 0) return errno == EINTR ? LACCOLITH_OK : LACCOLITH_ERR_IO;
    if (prc == 0) return LACCOLITH_OK;
    if (pfd.revents & POLLIN) {
        ssize_t n = read(STDIN_FILENO, out_buf, max_len);
        if (n > 0) { *out_len = (size_t)n; return LACCOLITH_OK; }
        if (n < 0 && errno != EINTR && errno != EAGAIN) return LACCOLITH_ERR_IO;
    }
    if (pfd.revents & POLLHUP) return LACCOLITH_ERR_UNAVAILABLE;
    if (pfd.revents & (POLLERR | POLLNVAL)) return LACCOLITH_ERR_IO;
    return LACCOLITH_OK;
}

#endif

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
    CAMLlocal2(v_str, v_result);
    uint8_t buf[1024];
    size_t out_len = 0;
    uint32_t timeout_ms = (uint32_t)Int_val(v_timeout_ms);

    caml_release_runtime_system();
    int rc = laccolith_sys_term_read_input(timeout_ms, buf, sizeof(buf), &out_len);
    caml_acquire_runtime_system();

    v_str = caml_alloc_string(out_len);
    if (out_len > 0) memcpy(Bytes_val(v_str), buf, out_len);
    v_result = caml_alloc_tuple(2);
    Store_field(v_result, 0, Val_int(rc));
    Store_field(v_result, 1, v_str);
    CAMLreturn(v_result);
}

#ifndef _WIN32
#include <dirent.h>
#include <sys/stat.h>
#endif

/* Each step starts from the previously opened directory. Return file kind
   and executable bit from fstatat so callers need no pathname traversal. */
CAMLprim value caml_laccolith_sys_directory(value root, value rel, value create) {
    CAMLparam3(root, rel, create);
    CAMLlocal5(result, entries, pair, name, cell);
    int rc = 0;
    entries = Val_emptylist;
#ifdef _WIN32
    laccolith_win_entry *items = NULL;
    size_t count = 0;
    if (strlen(String_val(rel)) != caml_string_length(rel)) rc = LACCOLITH_ERR_INVALID_PATH;
    else rc = laccolith_win_directory(Int_val(root), String_val(rel), Bool_val(create), &items, &count);
    if (rc == LACCOLITH_OK) {
        for (size_t i = 0; i < count; ++i) {
            name = caml_copy_string(items[i].name);
            pair = caml_alloc_tuple(2);
            Store_field(pair, 0, name);
            Store_field(pair, 1, Val_int(items[i].kind));
            cell = caml_alloc(2, 0);
            Store_field(cell, 0, pair);
            Store_field(cell, 1, entries);
            entries = cell;
        }
    }
    laccolith_win_free_entries(items, count);
#else
    const int flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW;
    int fd = openat(Int_val(root), ".", flags);
    char *path = strdup(String_val(rel));
    if (!path || fd < 0) { rc = 7; goto done; }
    if (path[0] == '/' || strlen(path) != caml_string_length(rel)) { rc = 1; goto done; }
    char *save = NULL;
    for (char *part = strtok_r(path, "/", &save); part; part = strtok_r(NULL, "/", &save)) {
        if (!strcmp(part, ".") || !strcmp(part, "..")) { rc = 1; goto done; }
        if (Bool_val(create)) {
            if (mkdirat(fd, part, 0755) != 0 && errno != EEXIST) {
                rc = LACCOLITH_ERR_IO; goto done;
            }
            /* Even EEXIST can be a visible, previously unsynced ancestor
               left by an earlier interruption. Confirm each parent before
               allowing any installation below it. */
            while (fsync(fd) < 0) {
                if (errno != EINTR) { rc = LACCOLITH_ERR_IO; goto done; }
            }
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
#endif
    result = caml_alloc_tuple(2);
    Store_field(result, 0, Val_int(rc));
    Store_field(result, 1, entries);
    CAMLreturn(result);
}

/* NTFS ownership and stable workspace facts cross the same private host
   boundary. A path never grants authority simply by being canonical. */
CAMLprim value caml_laccolith_win_private_dir(value path) {
#ifdef _WIN32
    return Val_int(laccolith_win_private_dir(String_val(path)));
#else
    (void)path; return Val_int(LACCOLITH_ERR_UNAVAILABLE);
#endif
}

CAMLprim value caml_laccolith_win_check_owner(value path, value is_dir) {
#ifdef _WIN32
    return Val_int(laccolith_win_check_owner(String_val(path), Bool_val(is_dir)));
#else
    (void)path; (void)is_dir; return Val_int(LACCOLITH_ERR_UNAVAILABLE);
#endif
}

CAMLprim value caml_laccolith_win_identity(value path) {
    CAMLparam1(path);
    CAMLlocal2(pair, id);
    char buf[64] = {0};
    int rc = LACCOLITH_ERR_UNAVAILABLE;
#ifdef _WIN32
    rc = laccolith_win_identity(String_val(path), buf);
#endif
    id = caml_copy_string(buf);
    pair = caml_alloc_tuple(2);
    Store_field(pair, 0, Val_int(rc));
    Store_field(pair, 1, id);
    CAMLreturn(pair);
}

CAMLprim value caml_laccolith_win_random(value bytes) {
#ifdef _WIN32
    return Val_int(laccolith_win_random(Bytes_val(bytes), caml_string_length(bytes)));
#else
    (void)bytes; return Val_int(LACCOLITH_ERR_UNAVAILABLE);
#endif
}
