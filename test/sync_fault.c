/* Linked only into mutation_regressions. GNU ld rewrites references from
   the static native archive, leaving the dynamically linked SQLite alone.
   The test arms a fault on the calling thread only. */
#include <caml/mlvalues.h>
#include <errno.h>
#include <sys/stat.h>

#ifdef __linux__
extern int __real_fsync(int fd);
static _Thread_local int remaining;
static _Thread_local int directories;

int __wrap_fsync(int fd) {
    struct stat st;
    if (remaining > 0 && fstat(fd, &st) == 0 &&
        (!!S_ISDIR(st.st_mode)) == directories && --remaining == 0) {
        errno = EIO;
        return -1;
    }
    return __real_fsync(fd);
}
#endif

CAMLprim value test_fail_sync(value directory, value nth) {
#ifdef __linux__
    remaining = Int_val(nth);
    directories = Bool_val(directory);
    return Val_true;
#else
    return Val_false;
#endif
}
