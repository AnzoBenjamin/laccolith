/* Check the C side of the public ABI independently of a POSIX implementation.
   This small program also builds and runs with native Windows LLP64 types. */
#include "laccolith_sys.h"
#include <stdio.h>
#include <string.h>

#if defined(__aarch64__) || defined(_M_ARM64)
#define TARGET "arm64"
#elif defined(__x86_64__) || defined(_M_X64)
#define TARGET "x86_64"
#else
#error "Unsupported CPU"
#endif

_Static_assert(sizeof(void *) == 8 && sizeof(size_t) == 8, "64-bit pointers and sizes required");
_Static_assert(LACCOLITH_SYS_ABI_VERSION == 6, "expected native ABI v6");
_Static_assert(LACCOLITH_ERR_DURABILITY_UNCERTAIN == 10, "unexpected file status");
_Static_assert(_Alignof(laccolith_sys_proc_result_t) == 8, "process result alignment");
_Static_assert(_Alignof(laccolith_sys_caps_t) == 4, "capabilities alignment");
_Static_assert(_Generic((laccolith_sys_cancel_fn)0, int (*)(void *): 1, default: 0), "callback signature");
_Static_assert(LACCOLITH_LAUNCH_SETUP_FAILED == 2 && LACCOLITH_LAUNCH_EXEC_FAILED == 3, "launch values");
_Static_assert(sizeof(laccolith_sys_caps_t) == 28, "capabilities size");
_Static_assert(offsetof(laccolith_sys_caps_t, term_cols) == 20, "column offset");
_Static_assert(offsetof(laccolith_sys_caps_t, term_rows) == 24, "row offset");
_Static_assert(sizeof(laccolith_sys_proc_metadata_t) == 24, "process metadata size");
_Static_assert(offsetof(laccolith_sys_proc_metadata_t, stdout_omitted) == 8, "capture offset");
_Static_assert(sizeof(laccolith_sys_proc_result_t) == 48, "process result size");
_Static_assert(offsetof(laccolith_sys_proc_result_t, cleanup_observed) == 12, "cleanup field");
_Static_assert(offsetof(laccolith_sys_proc_result_t, stdout_buf) == 16, "stdout field");
_Static_assert(offsetof(laccolith_sys_proc_result_t, stderr_len) == 40, "stderr length");

int main(int argc, char **argv) {
    if (argc != 2 || strcmp(argv[1], TARGET)) {
        fprintf(stderr, "Expected caller to request the actual compiled CPU (%s)\n", TARGET);
        return 1;
    }
    printf("C ABI %u layout passed on %s\n", (unsigned)LACCOLITH_SYS_ABI_VERSION, TARGET);
    return 0;
}
