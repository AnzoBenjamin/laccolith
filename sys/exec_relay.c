/* Bubblewrap reports its own launch to the host. Carry the inner exec result
   separately, without interpreting stderr or reserving a program exit code.
   The checker never inherits the report descriptor. */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

static int report(char byte) {
    ssize_t n;
    do n = write(3, &byte, 1); while (n < 0 && errno == EINTR);
    return n == 1;
}

int main(int argc, char **argv) {
    if (argc < 2 || fcntl(3, F_SETFD, FD_CLOEXEC) < 0 || !report('R')) return 126;
    execv(argv[1], argv + 1);
    int missing = (errno == ENOENT || errno == ENOTDIR) && access(argv[1], F_OK) < 0 &&
                  (errno == ENOENT || errno == ENOTDIR);
    report(missing ? 'M' : 'E');
    return missing ? 127 : 126;
}
