/* Linked only into mutation_regressions. GNU ld wraps fsync/read from the static
   native archive, leaving the dynamically linked SQLite alone. The owner
   arms one matching call, which may occur on a system thread. */
#include <caml/mlvalues.h>
#ifdef __linux__
#include <errno.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

extern int __real_fsync(int fd);
static atomic_int remaining, directories;
enum { OFF, ARMED, PAUSED, RESUME, FINISHED, EXPIRED, READING, SYNC_FILE };
static atomic_int gate;

static void pause_if_armed(int expected) {
    if (atomic_compare_exchange_strong(&gate, &expected, PAUSED)) {
        /* A stuck runtime lock must fail the fixture instead of hanging. */
        const struct timespec tick = {0, 1000000L};
        for (int i = 0; i < 3000 && atomic_load(&gate) == PAUSED; ++i)
            nanosleep(&tick, NULL);
        atomic_store(&gate, atomic_load(&gate) == RESUME ? FINISHED : EXPIRED);
    }
}

extern ssize_t __real_read(int, void *, size_t);
ssize_t __wrap_read(int fd, void *buf, size_t size) {
    struct stat st;
    if (atomic_load(&gate) == READING && size == 13 && fstat(fd, &st) == 0 &&
        S_ISREG(st.st_mode) && st.st_size == 13) pause_if_armed(READING);
    return __real_read(fd, buf, size);
}

int __wrap_fsync(int fd) {
    struct stat st;
    if ((atomic_load(&remaining) || atomic_load(&gate) == ARMED || atomic_load(&gate) == SYNC_FILE)
        && fstat(fd, &st) == 0) {
        int directory = !!S_ISDIR(st.st_mode);
        pause_if_armed(directory ? ARMED : SYNC_FILE);
        int left = atomic_load(&remaining);
        if (directory == atomic_load(&directories)) {
            while (left > 0 && !atomic_compare_exchange_weak(&remaining, &left, left - 1)) {}
            if (left == 1) { errno = EIO; return -1; }
        }
    }
    return __real_fsync(fd);
}
#endif

CAMLprim value test_fail_sync(value directory, value nth) {
#ifdef __linux__
    atomic_store(&directories, Bool_val(directory));
    atomic_store(&remaining, Int_val(nth));
    return Val_true;
#else
    return Val_false;
#endif
}

CAMLprim value test_sync_gate(value action) {
#ifdef __linux__
    switch (Int_val(action)) {
    case 1: atomic_store(&gate, ARMED); break;
    case 2: atomic_store(&gate, RESUME); break;
    case 3: atomic_store(&gate, OFF); break;
    case 6: atomic_store(&gate, READING); break;
    case 7: atomic_store(&gate, SYNC_FILE); break;
    }
    return Val_int(atomic_load(&gate));
#else
    return Val_int(0);
#endif
}
