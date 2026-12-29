/* Native Windows implementation of the process bridge. All strings crossing
   the ABI are UTF-8. Never invoke a shell or search the parent's current path. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <process.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "laccolith_sys.h"

/* Load dynamically so the rest of the bridge works on pre-1809 Windows 10. */
#ifndef PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE
#define PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE 0x00020016
#endif

typedef HRESULT (WINAPI *winproc_create_console)(COORD, HANDLE, HANDLE, DWORD, HANDLE *);
typedef void (WINAPI *winproc_close_console)(HANDLE);

void laccolith_sys_free(void *ptr) { free(ptr); }

static void winproc_close(HANDLE *handle) {
    if (*handle && *handle != INVALID_HANDLE_VALUE) CloseHandle(*handle);
    *handle = NULL;
}

static int winproc_wide(const char *text, WCHAR **out) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, NULL, 0);
    if (!n) return LACCOLITH_ERR_INVALID_PATH;
    WCHAR *w = malloc((size_t)n * sizeof(*w));
    if (!w) return LACCOLITH_ERR_NO_MEM;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, w, n)) {
        free(w);
        return LACCOLITH_ERR_INVALID_PATH;
    }
    *out = w;
    return LACCOLITH_OK;
}

static int winproc_absolute(const WCHAR *path) {
    return (((path[0] >= L'A' && path[0] <= L'Z') ||
             (path[0] >= L'a' && path[0] <= L'z')) &&
            path[1] == L':' && (path[2] == L'\\' || path[2] == L'/')) ||
           (path[0] == L'\\' && path[1] == L'\\');
}

/* Microsoft CRT quoting. A literal quote needs 2n+1 preceding backslashes,
   and a closing quote needs 2n. Ordinary backslashes are unchanged. */
static int winproc_command_line(const char *const *argv, WCHAR **out) {
    const size_t limit = 32767; /* CreateProcessW includes the final NUL. */
    WCHAR *line = malloc(limit * sizeof(*line));
    if (!line) return LACCOLITH_ERR_NO_MEM;
    *out = line;
    size_t len = 0;
    for (size_t i = 0; argv[i]; i++) {
        WCHAR *arg;
        int rc = winproc_wide(argv[i], &arg);
        if (rc) return rc;
        if (len + 3 + (i != 0) > limit) goto too_long;
        if (i) line[len++] = L' ';
        line[len++] = L'"';
        for (const WCHAR *p = arg; ; p++) {
            size_t n = 0;
            while (*p == L'\\') { n++; p++; }
            if (!*p || *p == L'"') n = 2 * n + (*p == L'"');
            if (len + n + 2 + (*p != 0) > limit) goto too_long;
            while (n) { line[len++] = L'\\'; n--; }
            if (!*p) break;
            line[len++] = *p;
        }
        line[len++] = L'"';
        free(arg);
        continue;
    too_long:
        free(arg);
        return LACCOLITH_ERR_TOO_LARGE;
    }
    line[len] = 0;
    return LACCOLITH_OK;
}

static int winproc_compare_keys(const void *a, const void *b) {
    const WCHAR *x = *(WCHAR *const *)a, *y = *(WCHAR *const *)b;
    return CompareStringOrdinal(x, (int)(wcschr(x, L'=') - x),
                                y, (int)(wcschr(y, L'=') - y), TRUE) - CSTR_EQUAL;
}

/* CreateProcessW expects a case-insensitively sorted, double-NUL terminated
   block. Even an empty environment must not inherit the parent's variables. */
static int winproc_environment(const char *const *envp, WCHAR **out) {
    size_t count = 0, units = 1;
    while (envp[count]) count++;
    WCHAR **items = calloc(count + 1, sizeof(*items));
    if (!items) return LACCOLITH_ERR_NO_MEM;
    int rc = LACCOLITH_OK;
    for (size_t i = 0; i < count; i++) {
        rc = winproc_wide(envp[i], &items[i]);
        if (rc) goto done;
        if (*items[i] == L'=' || !wcschr(items[i], L'=')) {
            rc = LACCOLITH_ERR_INVALID_PATH;
            goto done;
        }
        units += wcslen(items[i]) + 1;
    }
    qsort(items, count, sizeof(*items), winproc_compare_keys);
    WCHAR *env = calloc(units + 1, sizeof(*env));
    if (!env) { rc = LACCOLITH_ERR_NO_MEM; goto done; }
    *out = env;
    for (size_t i = 0; i < count; i++) {
        if (i && !winproc_compare_keys(&items[i - 1], &items[i])) {
            rc = LACCOLITH_ERR_INVALID_PATH;
            goto done;
        }
        size_t n = wcslen(items[i]) + 1;
        memcpy(env, items[i], n * sizeof(*env));
        env += n;
    }
done:
    for (size_t i = 0; i < count; i++) free(items[i]);
    free(items);
    return rc;
}

/* A synchronous reader per stream drains even after reaching the capture cap.
   ClosePseudoConsole can block until its last screen update has been read. */
typedef struct {
    HANDLE reader, writer, thread;
    size_t limit, len, capacity, total;
    uint8_t *bytes;
    int truncated, capture_error;
    volatile LONG stopping;
} winproc_stream;

static unsigned __stdcall winproc_drain(void *arg) {
    winproc_stream *s = arg;
    uint8_t chunk[8192];
    while (!InterlockedCompareExchange(&s->stopping, 0, 0)) {
        DWORD got;
        if (!ReadFile(s->reader, chunk, sizeof(chunk), &got, NULL)) {
            if (GetLastError() != ERROR_BROKEN_PIPE) s->capture_error = s->truncated = 1;
            break;
        }
        s->total += got;
        size_t n = got;
        if (n > s->limit - s->len) {
            s->truncated = 1;
            n = s->limit - s->len;
        }
        if (!n) continue;
        if (s->len + n > s->capacity) {
            size_t cap = s->capacity ? s->capacity * 2 : sizeof(chunk);
            if (cap > s->limit) cap = s->limit;
            uint8_t *p = realloc(s->bytes, cap);
            if (!p) { s->capture_error = s->truncated = 1; s->limit = s->len; continue; }
            s->bytes = p;
            s->capacity = cap;
        }
        memcpy(s->bytes + s->len, chunk, n);
        s->len += n;
    }
    return 0;
}

static int winproc_pipe(winproc_stream *s, size_t limit, int inherit_writer) {
    s->limit = limit;
    if (!CreatePipe(&s->reader, &s->writer, NULL, 0)) return LACCOLITH_ERR_IO;
    if (inherit_writer && !SetHandleInformation(s->writer, HANDLE_FLAG_INHERIT,
                                               HANDLE_FLAG_INHERIT)) return LACCOLITH_ERR_IO;
    s->thread = (HANDLE)_beginthreadex(NULL, 0, winproc_drain, s, 0, NULL);
    return s->thread ? LACCOLITH_OK : LACCOLITH_ERR_IO;
}

static void winproc_finish(winproc_stream *s) {
    winproc_close(&s->writer);
    if (s->thread && WaitForSingleObject(s->thread, 2000) != WAIT_OBJECT_0) {
        /* A leaked writer must not leave a read blocked forever. Repeating
           cancellation covers the interval between checking and ReadFile. */
        InterlockedExchange(&s->stopping, 1);
        do { CancelSynchronousIo(s->thread); }
        while (WaitForSingleObject(s->thread, 10) == WAIT_TIMEOUT);
        s->capture_error = s->truncated = 1;
    }
    winproc_close(&s->thread);
    winproc_close(&s->reader);
}

typedef struct {
    HANDLE input, keep_input, console;
    winproc_close_console close_console;
    winproc_stream out, err;
} winproc_stdio;

static int winproc_pty(winproc_stdio *io, size_t limit) {
    HMODULE kernel = GetModuleHandleW(L"kernel32.dll");
    FARPROC create = GetProcAddress(kernel, "CreatePseudoConsole");
    FARPROC close = GetProcAddress(kernel, "ClosePseudoConsole");
    if (!create || !close) return LACCOLITH_ERR_UNAVAILABLE;
    winproc_create_console create_console;
    memcpy(&create_console, &create, sizeof(create_console));
    memcpy(&io->close_console, &close, sizeof(io->close_console));
    int rc = winproc_pipe(&io->out, limit, 0);
    if (rc) return rc;
    if (!CreatePipe(&io->input, &io->keep_input, NULL, 0)) return LACCOLITH_ERR_IO;
    COORD size = { 80, 24 };
    HANDLE console = NULL;
    if (FAILED(create_console(size, io->input, io->out.writer, 0, &console)))
        return LACCOLITH_ERR_UNAVAILABLE;
    io->console = console;
    return LACCOLITH_OK;
}

static void winproc_finish_io(winproc_stdio *io) {
    winproc_close(&io->input);
    winproc_close(&io->keep_input);
    if (io->console) io->close_console(io->console);
    winproc_finish(&io->out);
    winproc_finish(&io->err);
}

int laccolith_windows_has_pty(void) {
    winproc_stdio io = {0};
    int rc = winproc_pty(&io, 0);
    winproc_finish_io(&io);
    return rc == LACCOLITH_OK;
}

static int winproc_startup(winproc_stdio *io, STARTUPINFOEXW *si,
                           int pty, size_t limit, HANDLE inherited[3]) {
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    if (!size) return LACCOLITH_ERR_UNAVAILABLE;
    LPPROC_THREAD_ATTRIBUTE_LIST attrs = malloc(size);
    if (!attrs) return LACCOLITH_ERR_NO_MEM;
    if (!InitializeProcThreadAttributeList(attrs, 1, 0, &size)) {
        free(attrs);
        return LACCOLITH_ERR_UNAVAILABLE;
    }
    si->StartupInfo.cb = sizeof(*si);
    si->lpAttributeList = attrs;
    if (pty) {
        int rc = winproc_pty(io, limit);
        if (rc) return rc;
        /* Explicit NULL standard handles let ConPTY bind all three streams.
           Otherwise Windows can copy a redirected parent's pipes even with
           handle inheritance disabled (microsoft/terminal#11276). */
        si->StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        if (!UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                                       io->console, sizeof(io->console), NULL, NULL))
            return LACCOLITH_ERR_UNAVAILABLE;
    } else {
        SECURITY_ATTRIBUTES sa = { sizeof(sa), NULL, TRUE };
        io->input = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                &sa, OPEN_EXISTING, 0, NULL);
        if (io->input == INVALID_HANDLE_VALUE || winproc_pipe(&io->out, limit, 1) ||
            winproc_pipe(&io->err, limit, 1)) return LACCOLITH_ERR_IO;
        si->StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        inherited[0] = si->StartupInfo.hStdInput = io->input;
        inherited[1] = si->StartupInfo.hStdOutput = io->out.writer;
        inherited[2] = si->StartupInfo.hStdError = io->err.writer;
        if (!UpdateProcThreadAttribute(attrs, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                       inherited, 3 * sizeof(HANDLE), NULL, NULL))
            return LACCOLITH_ERR_UNAVAILABLE;
    }
    return LACCOLITH_OK;
}

static int winproc_wait(HANDLE process, ULONGLONG start, uint32_t timeout_ms,
                        laccolith_sys_cancel_fn cancel, void *userdata,
                        laccolith_sys_proc_result_t *out) {
    for (;;) {
        ULONGLONG elapsed = GetTickCount64() - start;
        if (timeout_ms && elapsed >= timeout_ms) {
            out->timed_out = 1;
            return LACCOLITH_OK;
        }
        if (cancel && cancel(userdata)) return LACCOLITH_OK;
        DWORD delay = timeout_ms ? timeout_ms - (DWORD)elapsed : INFINITE;
        if (cancel && delay > 25) delay = 25;
        DWORD rc = WaitForSingleObject(process, delay);
        if (rc == WAIT_TIMEOUT) continue;
        DWORD code;
        if (rc != WAIT_OBJECT_0 || !GetExitCodeProcess(process, &code))
            return LACCOLITH_ERR_IO;
        out->exit_code = (int32_t)code;
        return LACCOLITH_OK;
    }
}

/* Job accounting can reach zero before a terminated process handle is
   signalled. Pin the current members before termination, while we can still
   enumerate them, then wait on those handles as well as checking the job. */
static JOBOBJECT_BASIC_PROCESS_ID_LIST *winproc_members(HANDLE job) {
    for (DWORD capacity = 16; capacity <= 65536; capacity *= 2) {
        DWORD bytes = sizeof(JOBOBJECT_BASIC_PROCESS_ID_LIST) +
                      (capacity - 1) * sizeof(ULONG_PTR);
        JOBOBJECT_BASIC_PROCESS_ID_LIST *ids = malloc(bytes);
        if (!ids) return NULL;
        BOOL ok = QueryInformationJobObject(job, JobObjectBasicProcessIdList,
                                             ids, bytes, NULL);
        DWORD error = GetLastError();
        if (ok && ids->NumberOfProcessIdsInList == ids->NumberOfAssignedProcesses)
            return ids;
        free(ids);
        if (!ok && error != ERROR_MORE_DATA) break;
    }
    return NULL;
}

static int winproc_join(HANDLE process, ULONGLONG start) {
    ULONGLONG elapsed = GetTickCount64() - start;
    DWORD remaining = elapsed >= 2000 ? 0 : (DWORD)(2000 - elapsed);
    return WaitForSingleObject(process, remaining) == WAIT_OBJECT_0;
}

static int winproc_cleanup(HANDLE job, HANDLE leader) {
    JOBOBJECT_BASIC_PROCESS_ID_LIST *ids = winproc_members(job);
    DWORD count = ids ? ids->NumberOfProcessIdsInList : 0;
    HANDLE *members = count ? calloc(count, sizeof(HANDLE)) : NULL;
    int observed = ids != NULL && (!count || members != NULL);
    for (DWORD i = 0; members && i < count; i++) {
        DWORD pid = (DWORD)ids->ProcessIdList[i];
        if (pid == GetProcessId(leader)) continue;
        members[i] = OpenProcess(SYNCHRONIZE, FALSE, pid);
        if (!members[i] && GetLastError() != ERROR_INVALID_PARAMETER) observed = 0;
    }
    free(ids);
    /* Never skip termination if we could not acquire observation handles. */
    ULONGLONG start = GetTickCount64();
    if (!TerminateJobObject(job, 1)) observed = 0;
    if (!winproc_join(leader, start)) observed = 0;
    for (DWORD i = 0; members && i < count; i++) {
        if (members[i] && !winproc_join(members[i], start)) observed = 0;
        winproc_close(&members[i]);
    }
    free(members);
    /* Also cover descendants created between the snapshot and termination. */
    do {
        JOBOBJECT_BASIC_ACCOUNTING_INFORMATION info;
        if (!QueryInformationJobObject(job, JobObjectBasicAccountingInformation,
                                       &info, sizeof(info), NULL)) return 0;
        if (info.ActiveProcesses == 0) return observed;
        Sleep(5);
    } while (GetTickCount64() - start < 2000);
    return 0;
}

int32_t laccolith_sys_run_process_v6(
    const char *cwd, const char *const *argv, uint32_t timeout_ms, size_t limit,
    const char *const *envp, int32_t pty, int32_t retained_lock_fd,
    laccolith_sys_cancel_fn cancel, void *userdata, laccolith_sys_proc_result_t *out,
    laccolith_sys_proc_metadata_t *metadata
) {
    if (metadata) memset(metadata, 0, sizeof(*metadata));
    uint32_t *launch = metadata ? &metadata->launch : NULL;
    ULONGLONG start = GetTickCount64();
    if (launch) *launch = LACCOLITH_LAUNCH_SETUP_FAILED;
    if (!out) return LACCOLITH_ERR_INVALID_PATH;
    memset(out, 0, sizeof(*out));
    out->exit_code = -1;
    if (retained_lock_fd != -1) return LACCOLITH_ERR_UNAVAILABLE;
    if (!argv || !argv[0] || !envp) return LACCOLITH_ERR_INVALID_PATH;
    WCHAR *program = NULL, *line = NULL, *dir = NULL, *env = NULL;
    HANDLE job = NULL, inherited[3];
    winproc_stdio io = {0};
    STARTUPINFOEXW si = {0};
    PROCESS_INFORMATION pi = {0};
    int rc = winproc_wide(argv[0], &program);
    if (rc) goto done;
    if (!winproc_absolute(program) || wcschr(program, L'"')) {
        rc = LACCOLITH_ERR_INVALID_PATH;
        goto done;
    }
    /* A batch file can make Windows reinterpret this CRT-quoted argument
       vector through cmd.exe. This bridge launches native executables only. */
    const WCHAR *extension = wcsrchr(program, L'.');
    if (!extension || _wcsicmp(extension, L".exe")) {
        rc = LACCOLITH_ERR_UNAVAILABLE;
        goto done;
    }
    if ((cwd && (rc = winproc_wide(cwd, &dir))) ||
        (rc = winproc_command_line(argv, &line)) ||
        (rc = winproc_environment(envp, &env))) goto done;

    job = CreateJobObjectW(NULL, NULL);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!job || !SetInformationJobObject(job, JobObjectExtendedLimitInformation,
                                         &limits, sizeof(limits))) {
        rc = LACCOLITH_ERR_UNAVAILABLE;
        goto done;
    }
    rc = winproc_startup(&io, &si, pty, limit, inherited);
    if (rc) goto done;
    DWORD flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT |
                  CREATE_SUSPENDED | (pty ? 0 : CREATE_NO_WINDOW);
    if (!CreateProcessW(program, line, NULL, NULL, !pty, flags, env, dir,
                        &si.StartupInfo, &pi)) {
        DWORD cause = GetLastError();
        if (launch) *launch = cause == ERROR_DIRECTORY ? LACCOLITH_LAUNCH_SETUP_FAILED : LACCOLITH_LAUNCH_EXEC_FAILED;
        switch (cause) {
        case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND:
            if (launch) *launch = LACCOLITH_LAUNCH_MISSING;
            rc = LACCOLITH_ERR_NOT_FOUND; break;
        case ERROR_DIRECTORY: rc = LACCOLITH_ERR_NOT_FOUND; break;
        case ERROR_ACCESS_DENIED: rc = LACCOLITH_ERR_PERMISSION; break;
        default: rc = LACCOLITH_ERR_IO; break;
        }
        if (launch) {
            out->cleanup_observed = 1; /* CreateProcessW created no child. */
            out->exit_code = *launch == LACCOLITH_LAUNCH_MISSING ? 127 : 126;
            rc = LACCOLITH_OK;
        }
        goto done;
    }
    winproc_close(&io.input);
    winproc_close(&io.out.writer);
    winproc_close(&io.err.writer);
    /* No child code runs until the process is subject to the job. */
    if (!AssignProcessToJobObject(job, pi.hProcess)) {
        TerminateProcess(pi.hProcess, 1);
        WaitForSingleObject(pi.hProcess, 2000);
        rc = LACCOLITH_ERR_UNAVAILABLE;
        goto done;
    }
    if (ResumeThread(pi.hThread) == (DWORD)-1) rc = LACCOLITH_ERR_IO;
    else {
        if (launch) *launch = LACCOLITH_LAUNCH_EXECUTED;
        rc = winproc_wait(pi.hProcess, start, timeout_ms, cancel, userdata, out);
    }
    out->cleanup_observed = winproc_cleanup(job, pi.hProcess);
done:
    winproc_close(&pi.hThread);
    winproc_close(&pi.hProcess);
    winproc_close(&job);
    if (si.lpAttributeList) {
        DeleteProcThreadAttributeList(si.lpAttributeList);
        free(si.lpAttributeList);
    }
    winproc_finish_io(&io);
    out->stdout_buf = io.out.bytes;
    out->stdout_len = io.out.len;
    out->stderr_buf = io.err.bytes;
    out->stderr_len = io.err.len;
    out->truncated = io.out.truncated || io.err.truncated;
    if (metadata) {
        metadata->stdout_omitted = io.out.total - io.out.len;
        metadata->stderr_omitted = io.err.total - io.err.len;
        metadata->capture_error = io.out.capture_error || io.err.capture_error;
    }
    free(program);
    free(line);
    free(dir);
    free(env);
    return rc;
}

int32_t laccolith_sys_run_process_v4(
    const char *cwd, const char *const *argv, uint32_t timeout_ms, size_t limit,
    const char *const *envp, int32_t pty, int32_t retained_lock_fd,
    laccolith_sys_cancel_fn cancel, void *userdata, laccolith_sys_proc_result_t *out
) {
    return laccolith_sys_run_process_v6(cwd, argv, timeout_ms, limit, envp, pty,
                                        retained_lock_fd, cancel, userdata, out, NULL);
}

int32_t laccolith_sys_run_process_v3(
    const char *cwd, const char *const *argv, uint32_t timeout_ms, size_t limit,
    const char *const *envp, int32_t pty, int32_t retained_lock_fd,
    laccolith_sys_proc_result_t *out
) {
    return laccolith_sys_run_process_v4(cwd, argv, timeout_ms, limit, envp, pty,
                                         retained_lock_fd, NULL, NULL, out);
}
