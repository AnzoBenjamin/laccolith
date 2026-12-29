/* Linux link-time faults, with no test switches in the product. */
#define _POSIX_C_SOURCE 200809L
#include "laccolith_sys.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int failures, calls, probe_error, delayed_spawn, stall_reap, fail_alloc;
static int clock_calls, fail_clock, fail_growth;
static pid_t child;
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"failed line %d: %s\n",__LINE__,#x); ++failures; } } while (0)
static enum { FULL, SHORT, EARLY, INTERRUPTED, FAILED, GROW, SHRINK, CHMOD, REPLACE, NO_MEMORY, EMPTY } fault;
int __real_clock_gettime(clockid_t, struct timespec *);
int __wrap_clock_gettime(clockid_t id, struct timespec *t) {
    if (id == CLOCK_MONOTONIC && fail_clock && ++clock_calls >= fail_clock) {
        errno = EIO;
        return -1;
    }
    return __real_clock_gettime(id, t);
}
static long long now_ms(void) {
    struct timespec t;
    CHECK(__real_clock_gettime(CLOCK_MONOTONIC, &t) == 0);
    return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}
void *__real_malloc(size_t);
void *__wrap_malloc(size_t size) {
    if (fail_alloc && size == (size_t)fail_alloc) { fail_alloc = 0; return NULL; }
    return __real_malloc(size);
}
void *__real_realloc(void *, size_t);
void *__wrap_realloc(void *ptr, size_t size) {
    if (fail_growth && size == 8192) { fail_growth = 0; return NULL; }
    return __real_realloc(ptr, size);
}
ssize_t __real_read(int,void *,size_t);
ssize_t __wrap_read(int fd, void *buf, size_t n) {
    ++calls;
    if (fault == FAILED) { errno=EIO; return -1; }
    if (fault == INTERRUPTED && calls == 1) { errno=EINTR; return -1; }
    if (fault == EARLY && calls > 1) return 0;
    if ((fault == SHORT || fault == EARLY) && n > 3) n=3;
    ssize_t got = __real_read(fd,buf,n);
    if (got > 0 && calls == 1) {
        if (fault == GROW) CHECK(truncate("sample",11)==0);
        if (fault == SHRINK) CHECK(truncate("sample",9)==0);
        if (fault == CHMOD) CHECK(fchmod(fd,0700)==0);
        if (fault == REPLACE) {
            int replacement=open("replacement",O_CREAT|O_WRONLY|O_TRUNC,0600);
            CHECK(replacement>=0 && write(replacement,"0123456789",10)==10);
            CHECK(close(replacement)==0 && rename("replacement","sample")==0);
        }
    }
    return got;
}
int __real_kill(pid_t, int);
int __wrap_kill(pid_t pid, int sig) {
    if (pid < -1 && sig == 0 && probe_error) { ++calls; errno=probe_error; return -1; }
    return __real_kill(pid,sig);
}
pid_t __real_fork(void);
pid_t __wrap_fork(void) {
    if (delayed_spawn) {
        struct timespec t = {0,75000000L};
        while (nanosleep(&t,&t) < 0 && errno==EINTR) {}
    }
    child = __real_fork();
    return child;
}
pid_t __real_waitpid(pid_t,int *,int);
pid_t __wrap_waitpid(pid_t pid, int *status, int options) {
    if (stall_reap) { CHECK(options & WNOHANG); return 0; }
    return __real_waitpid(pid,status,options);
}
static int stop(void *data) { (void)data; return 1; }

/* A missing clock must never license an unbounded launch or a blocking reap.
   Keep the watchdog independent of the substituted time source. */
static void clock_failure(int at, int cancel) {
    const char *args[] = {"/bin/sleep", "0.15", NULL};
    const char *env[] = {NULL};
    laccolith_sys_proc_result_t result = {0};
    laccolith_sys_proc_metadata_t details = {0};
    child = -1; clock_calls = 0; fail_clock = at; stall_reap = cancel;
    long long start = now_ms();
    alarm(3);
    int rc = laccolith_sys_run_process_v6("/tmp", args, 1000, 16, env, 0, -1,
            cancel ? stop : NULL, NULL, &result, &details);
    alarm(0);
    fail_clock = stall_reap = 0;
    CHECK(clock_calls >= at && now_ms() - start < 1500);
    if (at == 1) CHECK(rc == LACCOLITH_ERR_UNAVAILABLE && child == -1);
    else {
        CHECK(child > 0 && rc == 0 && result.cleanup_observed == (unsigned)!cancel);
        CHECK(!result.timed_out && result.exit_code == -1 && details.launch == LACCOLITH_LAUNCH_UNKNOWN);
        if (cancel) CHECK(__real_waitpid(child, NULL, 0) == child);
        else CHECK(__real_waitpid(child, NULL, WNOHANG) == -1 && errno == ECHILD);
    }
    laccolith_sys_free(result.stdout_buf); laccolith_sys_free(result.stderr_buf);
}

static void capture_loss(int first, int growth, size_t limit) {
    const char *args[] = {"/bin/sh", "-c", "printf '%012000d' 0; printf end >&2", NULL};
    const char *env[] = {"LANG=C", NULL};
    laccolith_sys_proc_result_t result = {0};
    laccolith_sys_proc_metadata_t details = {0};
    fail_alloc = first ? 4096 : 0; fail_growth = growth;
    int rc = laccolith_sys_run_process_v6("/tmp", args, 2000, limit, env, 0, -1,
            NULL, NULL, &result, &details);
    CHECK(rc == 0 && result.exit_code == 0 && result.cleanup_observed);
    CHECK(!fail_alloc && !fail_growth && details.launch == LACCOLITH_LAUNCH_EXECUTED);
    CHECK(details.capture_error == (unsigned)(first || growth));
    CHECK(result.truncated == (unsigned)(first || growth || limit < 12000));
    CHECK(result.stdout_len + details.stdout_omitted == 12000);
    CHECK(result.stderr_len + details.stderr_omitted == 3);
    if (first) CHECK(!result.stdout_buf && !result.stdout_len);
    else if (growth) CHECK(result.stdout_len > 0 && result.stdout_len <= 4096);
    else CHECK(result.stdout_len == (limit < 12000 ? limit : 12000));
    for (size_t i=0; i<result.stdout_len; ++i) CHECK(result.stdout_buf[i] == '0');
    if (limit >= 3) CHECK(result.stderr_len == 3 && !memcmp(result.stderr_buf, "end", 3));
    laccolith_sys_free(result.stdout_buf); laccolith_sys_free(result.stderr_buf);
}
/* A launcher such as dune exec can make this process a child subreaper.
   A helper adopted after its parent exits must not be left as a zombie.
   An independent child is not part of the supervised group. */
static void adopted_group(void) {
    int previous = 0;
    CHECK(prctl(PR_GET_CHILD_SUBREAPER, &previous) == 0);
    CHECK(prctl(PR_SET_CHILD_SUBREAPER, 1) == 0);
    pid_t peer = __real_fork();
    if (peer == 0) _exit(32);
    CHECK(peer > 0);
    const char *args[] = {"/bin/sh", "-c", "sleep 5 </dev/null >/dev/null 2>&1 & exit 0", NULL};
    const char *env[] = {"PATH=/usr/bin:/bin", NULL};
    laccolith_sys_proc_result_t result={0};
    laccolith_sys_proc_metadata_t details={0};
    int rc = laccolith_sys_run_process_v6("/tmp", args, 1500, 16, env, 0, -1, NULL, NULL, &result, &details);
    CHECK(rc == 0 && result.exit_code == 0 && result.cleanup_observed && details.launch == LACCOLITH_LAUNCH_EXECUTED);
    int status = 0;
    CHECK(__real_waitpid(peer, &status, 0) == peer && WIFEXITED(status) && WEXITSTATUS(status) == 32);
    CHECK(__real_waitpid(-child, &status, WNOHANG) == -1 && errno == ECHILD);
    CHECK(prctl(PR_SET_CHILD_SUBREAPER, previous) == 0);
    laccolith_sys_free(result.stdout_buf); laccolith_sys_free(result.stderr_buf);
}
static void process(int timeout, int cancel, int error, int slow_spawn, int slow_reap) {
    const char *args[]={timeout||cancel ? "/bin/sleep" : "/bin/true", "1",NULL};
    const char *envp[]={"LANG=C",NULL};
    laccolith_sys_proc_result_t result={0};
    calls=0; probe_error=error; delayed_spawn=slow_spawn; stall_reap=slow_reap;
    long long start=now_ms();
    int rc=laccolith_sys_run_process_v4("/tmp",args,timeout||slow_spawn ? 25 : 1000,16,
                                      envp,0,-1,cancel ? stop : NULL,NULL,&result);
    CHECK(rc==0 && now_ms()-start < 1500);
    CHECK(result.timed_out==(unsigned)(timeout||slow_spawn));
    if (!timeout && !cancel && !slow_spawn) CHECK(result.exit_code==0);
    CHECK(result.cleanup_observed==(!slow_reap && (error==0 || error==ESRCH)));
    if (error) CHECK(calls>0);
    if (slow_reap) { stall_reap=0; CHECK(__real_waitpid(child,NULL,0)==child); }
    laccolith_sys_free(result.stdout_buf); laccolith_sys_free(result.stderr_buf);
}
int main(void) {
    int32_t root=-1;
    CHECK(laccolith_sys_open_workspace(".",&root)==0);
    for (int i=0;i<=EMPTY;i++) {
        int fd=open("sample",O_CREAT|O_WRONLY|O_TRUNC,0600);
        CHECK(fd>=0 && fchmod(fd,0600)==0);
        if (i!=EMPTY) CHECK(write(fd,"0123456789",10)==10);
        close(fd);
        fault=i; calls=0; fail_alloc=i==NO_MEMORY ? 10 : 0;
        uint8_t *p=NULL; size_t n=0; uint32_t mode=0;
        int rc=laccolith_sys_read_file_mode_nofollow_v2(root,"sample",32,&p,&n,&mode);
        if (i==FULL || i==SHORT || i==INTERRUPTED || i==EMPTY)
            CHECK(rc==0 && n==(i==EMPTY ? 0 : 10) && mode==0600 && (!n || !memcmp(p,"0123456789",n)));
        else CHECK(rc!=0 && p==NULL && n==0);
        if (i==NO_MEMORY) CHECK(rc==LACCOLITH_ERR_NO_MEM && !fail_alloc);
        laccolith_sys_free(p);
    }
    CHECK(unlink("sample")==0);
    CHECK(laccolith_sys_close_workspace(root)==0);
    fault=FULL;
    for (int i=0;i<3;i++) {
        process(i==1,i==2,0,0,0);
        process(i==1,i==2,ESRCH,0,0);
        process(i==1,i==2,EPERM,0,0);
        process(i==1,i==2,EIO,0,0);
    }
    process(0,0,0,1,0);
    process(1,0,0,0,1);
    adopted_group();
    capture_loss(0, 0, 0);
    capture_loss(0, 0, 100);
    capture_loss(0, 0, 16384);
    capture_loss(1, 0, 16384);
    capture_loss(0, 1, 16384);
    clock_failure(1, 0);
    clock_failure(2, 0);
    clock_failure(3, 1);
    if (!failures) puts("Native observations: partial reads, drift, capture allocation, group probes, deadlines and clock faults passed");
    return failures ? 1 : 0;
}
