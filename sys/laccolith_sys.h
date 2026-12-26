#ifndef LACCOLITH_SYS_H
#define LACCOLITH_SYS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LACCOLITH_SYS_ABI_VERSION 1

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
    LACCOLITH_ERR_UNAVAILABLE = 9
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

int32_t laccolith_sys_open_workspace(const char *root_path, int32_t *out_dirfd);
int32_t laccolith_sys_close_workspace(int32_t dirfd);

int32_t laccolith_sys_read_file_nofollow(
    int32_t dirfd,
    const char *rel_path,
    size_t max_bytes,
    uint8_t **out_buf,
    size_t *out_len
);

int32_t laccolith_sys_write_atomic_nofollow(
    int32_t dirfd,
    const char *rel_path,
    const uint8_t *data,
    size_t len
);

int32_t laccolith_sys_run_process(
    const char *cwd,
    const char *const *argv,
    uint32_t timeout_ms,
    size_t max_output_bytes,
    laccolith_sys_proc_result_t *out_res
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
