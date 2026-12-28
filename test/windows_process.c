/* Standalone ABI tests. The executable doubles as its own child fixture. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "laccolith_sys.h"

#define CHECK(test) do { if (!(test)) { \
    fprintf(stderr, "line %d failed: %s (Win32 %lu)\n", __LINE__, #test, GetLastError()); \
    exit(1); \
} } while (0)

static void send_bytes(DWORD id, const char *text, DWORD size) {
    DWORD written;
    CHECK(WriteFile(GetStdHandle(id), text, size, &written, NULL) && written == size);
}

static void test_console(void) {
    /* Use a private console so this never changes the operator's terminal. */
    FreeConsole();
    CHECK(AllocConsole());
    HANDLE in = CreateFileW(L"CONIN$", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ |
                             FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    HANDLE out = CreateFileW(L"CONOUT$", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ |
                              FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    CHECK(SetStdHandle(STD_INPUT_HANDLE, in) && SetStdHandle(STD_OUTPUT_HANDLE, out));
    DWORD input, output, mode;
    CONSOLE_CURSOR_INFO before, after;
    CHECK(GetConsoleMode(in, &input) && GetConsoleMode(out, &output));
    CHECK(GetConsoleCursorInfo(out, &before));
    CHECK(!laccolith_sys_term_enter_raw() && !laccolith_sys_term_enter_raw());
    CHECK(GetConsoleMode(in, &mode) && !(mode & (ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT)));
    CHECK(mode & ENABLE_VIRTUAL_TERMINAL_INPUT);
    /* Inject native INPUT_RECORDs without the host rewriting repeats,
       control characters or arrow keys into its own VT stream. The ConPTY
       fixture separately drives the normal VT mode through the real CLI. */
    CHECK(SetConsoleMode(in, mode & ~ENABLE_VIRTUAL_TERMINAL_INPUT));
    CHECK(GetConsoleMode(out, &mode) && (mode & ENABLE_VIRTUAL_TERMINAL_PROCESSING));
    CHECK(!laccolith_sys_term_write_sync((const uint8_t *)"ok \xe2\x9c\x93", 6));
    CHECK(FlushConsoleInputBuffer(in));
    INPUT_RECORD events[5] = {0};
    WCHAR keys[] = { L'x', 0xd83d, 0xde00, 3, 0 };
    for (int i = 0; i < 5; i++) {
        events[i].EventType = KEY_EVENT;
        events[i].Event.KeyEvent.bKeyDown = TRUE;
        events[i].Event.KeyEvent.wRepeatCount = i ? 1 : 2;
        events[i].Event.KeyEvent.uChar.UnicodeChar = keys[i];
    }
    events[4].Event.KeyEvent.wVirtualKeyCode = VK_UP;
    DWORD written;
    CHECK(WriteConsoleInputW(in, events, 5, &written) && written == 5);
    const char expected[] = "xx\xf0\x9f\x98\x80\x03\x1b[A";
    size_t n;
    uint8_t key;
    for (size_t i = 0; i < sizeof(expected) - 1; i++) {
        CHECK(!laccolith_sys_term_read_input(500, &key, 1, &n));
        if (n != 1 || key != (uint8_t)expected[i])
            fprintf(stderr, "input byte %zu: expected %02x, received %zu bytes (first %02x)\n",
                    i, (unsigned)(uint8_t)expected[i], n, n ? (unsigned)key : 0);
        CHECK(n == 1 && key == (uint8_t)expected[i]);
    }
    CHECK(!laccolith_sys_term_read_input(5, &key, 1, &n) && n == 0);
    CHECK(!laccolith_sys_term_leave_raw() && !laccolith_sys_term_leave_raw());
    CHECK(GetConsoleMode(in, &mode) && mode == input);
    CHECK(GetConsoleMode(out, &mode) && mode == output);
    CHECK(GetConsoleCursorInfo(out, &after) && before.bVisible == after.bVisible &&
          before.dwSize == after.dwSize);
}

static int child(int argc, char **argv) {
    if (!strcmp(argv[1], "console")) { test_console(); return 0; }
    if (!strcmp(argv[1], "echo")) {
        CHECK(argc == 8 && !strcmp(argv[2], "") && !strcmp(argv[3], "a b") &&
              !strcmp(argv[4], "end\\") && !strcmp(argv[5], "a\\\"b") &&
              !strcmp(argv[6], "other & | > % $"));
        CHECK(wcsstr(GetCommandLineW(), L"\x2603"));
        WCHAR value[128];
        CHECK(GetEnvironmentVariableW(L"alpha", value, 128) && !wcscmp(value, L"a=\x2603"));
        CHECK(!GetEnvironmentVariableW(L"LACCOLITH_PRIVATE_TEST", value, 128));
        CHECK(GetEnvironmentVariableW(L"zulu", value, 128) && !wcscmp(value, L"z"));
        WCHAR cwd[512];
        CHECK(GetCurrentDirectoryW(512, cwd));
        CHECK(GetEnvironmentVariableW(L"ExpectedCwd", value, 128) && !_wcsicmp(cwd, value));
        send_bytes(STD_OUTPUT_HANDLE, "abc\0d", 5);
        send_bytes(STD_ERROR_HANDLE, "def", 3);
        return 17;
    }
    if (!strcmp(argv[1], "flood")) {
        char chunk[4096];
        memset(chunk, 'x', sizeof(chunk));
        for (int i = 0; i < 128; i++) {
            send_bytes(STD_OUTPUT_HANDLE, chunk, sizeof(chunk));
            send_bytes(STD_ERROR_HANDLE, chunk, sizeof(chunk));
        }
        return 0;
    }
    if (!strcmp(argv[1], "tty")) {
        DWORD mode;
        CHECK(GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode));
        CHECK(GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), &mode));
        send_bytes(STD_OUTPUT_HANDLE, "terminal-ok", 11);
        send_bytes(STD_ERROR_HANDLE, "merged-ok", 9);
        return 0;
    }
    if (!strcmp(argv[1], "descendant")) {
        WCHAR exe[32768], command[] = L"fixture sleep";
        STARTUPINFOW si = {0};
        PROCESS_INFORMATION pi;
        si.cb = sizeof(si);
        CHECK(GetModuleFileNameW(NULL, exe, 32768));
        CHECK(CreateProcessW(exe, command, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL,
                             NULL, &si, &pi));
        send_bytes(STD_OUTPUT_HANDLE, (char *)&pi.dwProcessId, sizeof(DWORD));
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        HANDLE event = OpenEventA(EVENT_MODIFY_STATE, FALSE, argv[2]);
        CHECK(event && SetEvent(event));
        CloseHandle(event);
        if (!strcmp(argv[3], "exit")) return 0;
    }
    CloseHandle(GetStdHandle(STD_OUTPUT_HANDLE));
    CloseHandle(GetStdHandle(STD_ERROR_HANDLE));
    Sleep(30000);
    return 1;
}

static int cancel_when_ready(void *event) {
    return WaitForSingleObject((HANDLE)event, 0) == WAIT_OBJECT_0;
}

static void release(laccolith_sys_proc_result_t *r) {
    laccolith_sys_free(r->stdout_buf);
    laccolith_sys_free(r->stderr_buf);
}

static int contains(const uint8_t *buf, size_t len, const char *text) {
    size_t n = strlen(text);
    for (size_t i = 0; i + n <= len; i++)
        if (!memcmp(buf + i, text, n)) return 1;
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 1) return child(argc, argv);
    WCHAR exe[32768], root[MAX_PATH];
    char program[65536], system_root[1024] = "SystemRoot=", cwd[1024] = "ExpectedCwd=";
    CHECK(GetModuleFileNameW(NULL, exe, 32768));
    CHECK(WideCharToMultiByte(CP_UTF8, 0, exe, -1, program, sizeof(program), NULL, NULL));
    CHECK(GetWindowsDirectoryW(root, MAX_PATH));
    CHECK(WideCharToMultiByte(CP_UTF8, 0, root, -1, system_root + 11,
                              sizeof(system_root) - 11, NULL, NULL));
    strcpy(cwd + 12, system_root + 11);
    CHECK(SetEnvironmentVariableW(L"LACCOLITH_PRIVATE_TEST", L"secret"));
    const char *env[] = {"Zulu=z", system_root, "Alpha=a=\xe2\x98\x83", cwd, NULL};
    const char *args[] = {program, "echo", "", "a b", "end\\", "a\\\"b",
                          "other & | > % $", "\xe2\x98\x83", NULL};
    laccolith_sys_proc_result_t r;
    CHECK(!laccolith_sys_run_process_v3(cwd + 12, args, 10000, 1024, env, 0, -1, &r));
    if (r.exit_code != 17 && r.stderr_len) fwrite(r.stderr_buf, 1, r.stderr_len, stderr);
    CHECK(r.exit_code == 17 && r.cleanup_observed && !r.timed_out && !r.truncated);
    CHECK(r.stdout_len == 5 && !memcmp(r.stdout_buf, "abc\0d", 5));
    CHECK(r.stderr_len == 3 && !memcmp(r.stderr_buf, "def", 3));
    release(&r);

    const char *missing[] = { "Z:\\nonexistent-laccolith-7a52.exe", NULL };
    const char *batch[] = { "C:\\fixture.CmD", "a&b", NULL };
    const char *invalid[] = { program, "\xff", NULL };
    const char *duplicate[] = { "path=x", "Path=y", NULL };
    CHECK(laccolith_sys_run_process_v3(NULL, missing, 1000, 0, env, 0, -1, &r) ==
          LACCOLITH_ERR_NOT_FOUND);
    CHECK(laccolith_sys_run_process_v3(NULL, batch, 1000, 0, env, 0, -1, &r) ==
          LACCOLITH_ERR_UNAVAILABLE);
    CHECK(laccolith_sys_run_process_v3(NULL, invalid, 1000, 0, env, 0, -1, &r) ==
          LACCOLITH_ERR_INVALID_PATH);
    CHECK(laccolith_sys_run_process_v3(NULL, args, 1000, 0, duplicate, 0, -1, &r) ==
          LACCOLITH_ERR_INVALID_PATH);
    CHECK(laccolith_sys_run_process_v3(NULL, args, 1000, 0, env, 0, 3, &r) ==
          LACCOLITH_ERR_UNAVAILABLE);

    const char *flood[] = {program, "flood", NULL};
    size_t limits[] = {0, 10001};
    for (int i = 0; i < 2; i++) {
        CHECK(!laccolith_sys_run_process_v3(NULL, flood, 10000, limits[i], env, 0, -1, &r));
        CHECK(!r.exit_code && !r.timed_out && r.truncated && r.cleanup_observed);
        CHECK(r.stdout_len == limits[i] && r.stderr_len == limits[i]);
        release(&r);
    }
    const char *sleep[] = {program, "sleep", NULL};
    ULONGLONG started = GetTickCount64();
    CHECK(!laccolith_sys_run_process_v3(NULL, sleep, 200, 64, env, 0, -1, &r));
    CHECK(r.timed_out && r.exit_code == -1 && r.cleanup_observed);
    CHECK(GetTickCount64() - started < 10000);
    release(&r);

    char name[80];
    snprintf(name, sizeof(name), "Local\\laccolith-process-%lu", GetCurrentProcessId());
    HANDLE event = CreateEventA(NULL, TRUE, FALSE, name);
    CHECK(event);
    for (int cancel = 0; cancel < 2; cancel++) {
        CHECK(ResetEvent(event));
        const char *tree[] = {program, "descendant", name, cancel ? "wait" : "exit", NULL};
        CHECK(!laccolith_sys_run_process_v4(NULL, tree, 10000, 128, env, 0, -1,
                                             cancel ? cancel_when_ready : NULL, event, &r));
        CHECK(cancel_when_ready(event) && !r.timed_out && r.cleanup_observed);
        CHECK(r.exit_code == (cancel ? -1 : 0) && r.stdout_len == sizeof(DWORD));
        DWORD pid;
        memcpy(&pid, r.stdout_buf, sizeof(pid));
        HANDLE descendant = OpenProcess(SYNCHRONIZE, FALSE, pid);
        if (descendant) {
            CHECK(WaitForSingleObject(descendant, 0) == WAIT_OBJECT_0);
            CloseHandle(descendant);
        } else CHECK(GetLastError() == ERROR_INVALID_PARAMETER);
        release(&r);
    }
    CloseHandle(event);

    HANDLE saved = GetStdHandle(STD_INPUT_HANDLE);
    CHECK(SetStdHandle(STD_INPUT_HANDLE, NULL));
    CHECK(laccolith_sys_term_enter_raw() == LACCOLITH_ERR_UNAVAILABLE);
    CHECK(SetStdHandle(STD_INPUT_HANDLE, saved));
    const char *console[] = {program, "console", NULL};
    CHECK(!laccolith_sys_run_process_v3(NULL, console, 10000, 1024, env, 0, -1, &r));
    if (r.stderr_len) fwrite(r.stderr_buf, 1, r.stderr_len, stderr);
    CHECK(!r.exit_code && r.cleanup_observed && !r.timed_out);
    release(&r);

    laccolith_sys_caps_t caps;
    laccolith_sys_capabilities(&caps);
    CHECK(caps.abi_version == laccolith_sys_abi_version() && !caps.has_openat_nofollow);
    CHECK(caps.term_cols && caps.term_rows);
    const char *tty[] = {program, "tty", NULL};
    int rc = laccolith_sys_run_process_v3(NULL, tty, 10000, 8192, env, 1, -1, &r);
    if (caps.has_pty) {
        CHECK(!rc && !r.exit_code && !r.stderr_len && r.cleanup_observed && !r.timed_out);
        CHECK(contains(r.stdout_buf, r.stdout_len, "terminal-ok"));
        CHECK(contains(r.stdout_buf, r.stdout_len, "merged-ok"));
        release(&r);
        CHECK(laccolith_sys_run_process_v3(NULL, missing, 1000, 128, env, 1, -1, &r) ==
              LACCOLITH_ERR_NOT_FOUND);
        release(&r);
        CHECK(!laccolith_sys_run_process_v3(NULL, sleep, 300, 128, env, 1, -1, &r));
        CHECK(r.timed_out && r.cleanup_observed);
    } else CHECK(rc == LACCOLITH_ERR_UNAVAILABLE);
    release(&r);
    printf("Windows process and terminal ABI passed (ConPTY %s)\n",
           caps.has_pty ? "exercised" : "unavailable");
    return 0;
}
