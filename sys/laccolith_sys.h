#ifndef LACCOLITH_SYS_H
#define LACCOLITH_SYS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LACCOLITH_SYS_ABI_VERSION 6

typedef enum {
    LACCOLITH_OK = 0,
    LACCOLITH_ERR_INVALID_PATH = 1,
    LACCOLITH_ERR_SYMLINK_REJECTED = 2,
    LACCOLITH_ERR_NON_REGULAR_FILE = 3,
    LACCOLITH_ERR_NOT_FOUND = 4,
    LACCOLITH_ERR_PERMISSION = 5,
    LACCOLITH_ERR_TOO_LARGE = 6,
    LACCOLITH_ERR_IO = 7,
    LACCOLITH_ERR_NO_MEM = 8,
    LACCOLITH_ERR_UNAVAILABLE = 9,
    /* The namespace changed. Never classify this outcome as unapplied. */
    LACCOLITH_ERR_DURABILITY_UNCERTAIN = 10
} laccolith_sys_err_t;

typedef struct {
    uint32_t abi_version;
    uint32_t has_openat_nofollow;
    uint32_t has_pty;
    uint32_t has_vt_mouse;
    uint32_t is_tty;
    uint32_t term_cols;
    uint32_t term_rows;
} laccolith_sys_caps_t;

typedef struct {
    int32_t exit_code;
    uint32_t timed_out;
    uint32_t truncated;
    uint32_t cleanup_observed;
    uint8_t *stdout_buf;
    size_t stdout_len;
    uint8_t *stderr_buf;
    size_t stderr_len;
} laccolith_sys_proc_result_t;

uint32_t laccolith_sys_abi_version(void);
void laccolith_sys_capabilities(laccolith_sys_caps_t *out_caps);

/* ABI v5. Query dimensions independently of feature probes. */
void laccolith_sys_term_size_v5(uint32_t *cols, uint32_t *rows);
int32_t laccolith_sys_sync_parent_v5(int32_t dirfd, const char *rel_path);

int32_t laccolith_sys_open_workspace(const char *root_path, int32_t *out_dirfd);
int32_t laccolith_sys_close_workspace(int32_t dirfd);

int32_t laccolith_sys_read_file_nofollow(
    int32_t dirfd,
    const char *rel_path,
    size_t max_bytes,
    uint8_t **out_buf,
    size_t *out_len
);

/* Additive ABI v2 operations. Permission values contain only rwx bits.
   A POSIX mode observation with unrepresentable special bits is unavailable.
   Successful read buffers belong to the caller, including empty snapshots.
   Release each exactly once with laccolith_sys_free. */
int32_t laccolith_sys_read_file_mode_nofollow_v2(
    int32_t dirfd, const char *rel_path, size_t max_bytes,
    uint8_t **out_buf, size_t *out_len, uint32_t *out_mode
);
int32_t laccolith_sys_create_atomic_mode_nofollow_v2(
    int32_t dirfd, const char *rel_path, const uint8_t *data,
    size_t len, uint32_t mode
);
int32_t laccolith_sys_move_nofollow_v2(int32_t dirfd, const char *src, const char *dst);

int32_t laccolith_sys_write_atomic_nofollow(
    int32_t dirfd,
    const char *rel_path,
    const uint8_t *data,
    size_t len
);

int32_t laccolith_sys_unlink_nofollow(int32_t dirfd, const char *rel_path);

/* ABI v6. On success out_mode is the mode on the descriptor we installed,
   after applying the caller's umask. It is undefined on failure. */
int32_t laccolith_sys_create_observed_v6(int32_t dirfd, const char *rel_path,
    const uint8_t *data, size_t len, uint32_t *out_mode);

int32_t laccolith_sys_create_atomic_nofollow(
    int32_t dirfd,
    const char *rel_path,
    const uint8_t *data,
    size_t len
);

int32_t laccolith_sys_run_process_v3(
    const char *cwd,
    const char *const *argv,
    uint32_t timeout_ms,
    size_t max_output_bytes,
    const char *const *envp,
    int32_t pty,
    int32_t retained_lock_fd, /* -1 unless a supervised installer holds a lock */
    laccolith_sys_proc_result_t *out_res
);

/* Optional synchronous parent-side poll. Nonzero requests process-group
   termination with the same cleanup checks as a timeout. */
typedef int (*laccolith_sys_cancel_fn)(void *userdata);
int32_t laccolith_sys_run_process_v4(
    const char *cwd, const char *const *argv, uint32_t timeout_ms,
    size_t max_output_bytes, const char *const *envp, int32_t pty,
    int32_t retained_lock_fd, laccolith_sys_cancel_fn should_cancel,
    void *userdata, laccolith_sys_proc_result_t *out_res
);

/* ABI v6. Every non-null result buffer is caller-owned even on failure.
   Pass it to laccolith_sys_free exactly once. No callback or user data is
   retained after return. Launch status is independent of the program exit.
   The optional descriptor is borrowed, duplicated onto fd 3 in the child
   and used only for an installer lock or the Linux exec report writer. */
typedef enum {
    LACCOLITH_LAUNCH_UNKNOWN = 0,
    LACCOLITH_LAUNCH_EXECUTED = 1,
    LACCOLITH_LAUNCH_SETUP_FAILED = 2,
    LACCOLITH_LAUNCH_EXEC_FAILED = 3,
    LACCOLITH_LAUNCH_MISSING = 4
} laccolith_sys_launch_t;
/* Counts cover bytes drained but discarded by the capture limits. A read
   error, timeout or cancellation can leave additional bytes unobserved. */
typedef struct {
    uint32_t launch;
    uint32_t capture_error;
    size_t stdout_omitted;
    size_t stderr_omitted;
} laccolith_sys_proc_metadata_t;
int32_t laccolith_sys_run_process_v6(
    const char *cwd, const char *const *argv, uint32_t timeout_ms,
    size_t max_output_bytes, const char *const *envp, int32_t pty,
    int32_t retained_lock_fd, laccolith_sys_cancel_fn should_cancel,
    void *userdata, laccolith_sys_proc_result_t *out_res, laccolith_sys_proc_metadata_t *metadata
);

int32_t laccolith_sys_term_enter_raw(void);
int32_t laccolith_sys_term_leave_raw(void);
int32_t laccolith_sys_term_write_sync(const uint8_t *data, size_t len);
int32_t laccolith_sys_term_read_input(
    uint32_t timeout_ms,
    uint8_t *out_buf,
    size_t max_len,
    size_t *out_len
);

void laccolith_sys_free(void *ptr);

#ifdef __cplusplus
}
#endif

#endif /* LACCOLITH_SYS_H */
