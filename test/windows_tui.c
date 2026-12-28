/* Windows 10 1809+ integration fixture. Run windows_tui.exe path-to-cli.exe.
   The runner's temporary directory owns the disposable profile and journal. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#ifndef NTDDI_VERSION
#define NTDDI_VERSION 0x0A000006
#endif
#include <windows.h>
#include <process.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

static volatile LONG stage;
static const char *const expected[] = {"cached", "winbridge_", "34x10"};
static char transcript[65536];
static size_t used;

/* Drain in parallel even during ClosePseudoConsole. ConPTY emits its own VT
   stream, so check visible text instead of relying on private mode sequences. */
static unsigned __stdcall drain(void *reader) {
    DWORD n;
    char chunk[4096];
    int index = 0;
    while (ReadFile(reader, chunk, sizeof(chunk), &n, NULL) && n) {
        if (used + n >= sizeof(transcript)) {
            memmove(transcript, transcript + used - 256, 256);
            used = 256;
        }
        memcpy(transcript + used, chunk, n);
        used += n;
        transcript[used] = 0;
        if (index < 3 && strstr(transcript, expected[index]))
            InterlockedExchange(&stage, ++index);
    }
    return 0;
}

static int wait_for_text(HANDLE process, LONG target) {
    ULONGLONG start = GetTickCount64();
    while (InterlockedCompareExchange(&stage, 0, 0) < target) {
        if (GetTickCount64() - start >= 15000 ||
            WaitForSingleObject(process, 20) != WAIT_TIMEOUT) {
            fprintf(stderr, "Missing console text '%s'\n", expected[target - 1]);
            return 0;
        }
    }
    return 1;
}

#define CHECK(test) do { if (!(test)) { \
    fprintf(stderr, "line %d failed: %s (Win32 %lu)\n", __LINE__, #test, GetLastError()); \
    goto cleanup; \
} } while (0)

int main(int argc, char **argv) {
    int status = 1, initialized = 0;
    HANDLE input = NULL, send = NULL, receive = NULL, output = NULL, thread = NULL;
    HPCON console = NULL;
    COORD initial = { 100, 26 }, small = { 30, 9 };
    STARTUPINFOEXW si = {0};
    PROCESS_INFORMATION child = {0};
    WCHAR executable[32768], path[32768], command[32768];
    WCHAR temp[MAX_PATH], profile[MAX_PATH], workspace[MAX_PATH];
    SIZE_T size = 0;
    DWORD n, code;
    CHECK(argc == 2);
    CHECK(MultiByteToWideChar(CP_ACP, 0, argv[1], -1, path, 32768));
    n = GetFullPathNameW(path, 32768, executable, NULL);
    CHECK(n && n < 32760 && !wcschr(executable, L'"'));
    CHECK(swprintf(command, 32768, L"\"%ls\"", executable) > 0);
    n = GetEnvironmentVariableW(L"RUNNER_TEMP", temp, MAX_PATH);
    if (!n) n = GetTempPathW(MAX_PATH, temp);
    CHECK(n && n < MAX_PATH - 64);
    CHECK(swprintf(profile, MAX_PATH, L"%ls\\lc-tui-%lu-%llu", temp, GetCurrentProcessId(),
                   (unsigned long long)GetTickCount64()) > 0);
    CHECK(CreateDirectoryW(profile, NULL));
    CHECK(swprintf(workspace, MAX_PATH, L"%ls\\workspace", profile) > 0);
    CHECK(CreateDirectoryW(workspace, NULL));
    CHECK(SetEnvironmentVariableW(L"HOME", profile));
    CHECK(SetEnvironmentVariableW(L"USERPROFILE", profile));
    CHECK(SetEnvironmentVariableW(L"LOCALAPPDATA", profile));
    CHECK(SetEnvironmentVariableW(L"XDG_STATE_HOME", profile));
    CHECK(SetEnvironmentVariableW(L"XDG_CONFIG_HOME", profile));
    CHECK(CreatePipe(&input, &send, NULL, 0));
    CHECK(CreatePipe(&receive, &output, NULL, 0));
    thread = (HANDLE)_beginthreadex(NULL, 0, drain, receive, 0, NULL);
    CHECK(thread);
    CHECK(SUCCEEDED(CreatePseudoConsole(initial, input, output, 0, &console)));
    InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    si.lpAttributeList = malloc(size);
    CHECK(si.lpAttributeList && InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size));
    initialized = 1;
    CHECK(UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                                    console, sizeof(console), NULL, NULL));
    si.StartupInfo.cb = sizeof(si);
    /* Bind to the pseudoconsole even when the test runner redirects stdio. */
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    CHECK(CreateProcessW(executable, command, NULL, NULL, FALSE, EXTENDED_STARTUPINFO_PRESENT,
                         NULL, workspace, &si.StartupInfo, &child));
    CloseHandle(input); input = NULL;
    CloseHandle(output); output = NULL;
    CHECK(wait_for_text(child.hProcess, 1));
    CHECK(WriteFile(send, "winbridge", 9, &n, NULL) && n == 9);
    CHECK(wait_for_text(child.hProcess, 2));
    CHECK(SUCCEEDED(ResizePseudoConsole(console, small)));
    CHECK(wait_for_text(child.hProcess, 3));
    CHECK(WriteFile(send, "\x11", 1, &n, NULL) && n == 1);
    CHECK(WaitForSingleObject(child.hProcess, 10000) == WAIT_OBJECT_0);
    CHECK(GetExitCodeProcess(child.hProcess, &code) && code == 0);
    status = 0;
cleanup:
    if (child.hProcess) {
        if (status) {
            TerminateProcess(child.hProcess, 1);
            WaitForSingleObject(child.hProcess, 2000);
        }
        CloseHandle(child.hThread);
        CloseHandle(child.hProcess);
    }
    if (initialized) DeleteProcThreadAttributeList(si.lpAttributeList);
    free(si.lpAttributeList);
    if (input) CloseHandle(input);
    if (output) CloseHandle(output);
    if (send) CloseHandle(send);
    if (console) ClosePseudoConsole(console);
    if (thread) {
        if (WaitForSingleObject(thread, 5000) != WAIT_OBJECT_0) return 1;
        CloseHandle(thread);
    }
    if (receive) CloseHandle(receive);
    if (status) {
        /* Render diagnostics as plain text instead of replaying VT commands. */
        for (size_t i = 0; i < used; i++)
            if ((unsigned char)transcript[i] < 32) transcript[i] = ' ';
        fprintf(stderr, "Captured terminal: %.4096s\n", transcript);
    } else puts("ConPTY TUI startup, typing, resize and quit passed");
    return status;
}
