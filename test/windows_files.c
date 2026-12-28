/* Run as an ordinary user in a local Windows temp directory. Under Wine,
   set umask 077 before starting Wine to model private file inheritance. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include "windows_files.h"
#include <windows.h>
#include <winioctl.h>
#include <sddl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "windows_files:%d: %s, Windows error %lu\n", __LINE__, #e, GetLastError()); \
    exit(1); \
} } while (0)
#define OK(e) do { int result = (e); if (result) { \
    fprintf(stderr, "windows_files:%d: %s returned %d, Windows error %lu\n", \
            __LINE__, #e, result, GetLastError()); exit(1); \
} } while (0)

static const uint8_t original[] = {'a', 0, 'b'};
static const uint8_t changed[] = "new content";
static const char unicode_name[] = "nested/sub/r\xc3\xa9sum\xc3\xa9.txt";

static void read_exact(int fd, const char *path, const uint8_t *expected,
                       size_t length, uint32_t wanted_mode) {
    uint8_t *data;
    size_t n;
    uint32_t mode;
    OK(laccolith_sys_read_file_mode_nofollow_v2(fd, path, length, &data, &n, &mode));
    CHECK(n == length && mode == wanted_mode && !memcmp(data, expected, length));
    free(data);
}

static int read_status(int fd, const char *path) {
    uint8_t *data = NULL;
    size_t n = 0;
    int rc = laccolith_sys_read_file_nofollow(fd, path, 4096, &data, &n);
    free(data);
    return rc;
}

static void invalid_paths(int fd) {
    const char *bad[] = {
        "", ".", "..", "/abs", "../escape", "bad/../escape", "nested//file",
        "nested/./file", "nested/", "nested\\sub\\file", "C:relative",
        "C:/absolute", "\\\\server\\file", "alias ", "alias.", "name:stream",
        "AUX.txt", "CoN", "com1.dat", "lpt\xc2\xb2.txt", "NUL .log",
        "conin$", "conout$.txt", "a?b", "a*b", "\xff"
    };
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        CHECK(read_status(fd, bad[i]) == LACCOLITH_ERR_INVALID_PATH);
        CHECK(laccolith_sys_create_atomic_nofollow(fd, bad[i], original, sizeof original)
            == LACCOLITH_ERR_INVALID_PATH);
    }
    laccolith_win_entry *entries;
    size_t count;
    CHECK(laccolith_win_directory(fd, "notcreated/../escape", 1, &entries, &count)
        == LACCOLITH_ERR_INVALID_PATH);
    CHECK(GetFileAttributesW(L"workspace\\notcreated") == INVALID_FILE_ATTRIBUTES);
}

/* Mount points require no symlink privilege. Wine may expose a filesystem
   with no reparse support, in which case report that test as unavailable. */
static int junction(void) {
    struct {
        DWORD tag;
        WORD size, reserved, sub_offset, sub_size, print_offset, print_size;
        WCHAR names[2*MAX_PATH+8];
    } point = {0};
    WCHAR target[MAX_PATH];
    DWORD n = GetFullPathNameW(L"outside", MAX_PATH, target, NULL);
    CHECK(n && n < MAX_PATH);
    point.tag = IO_REPARSE_TAG_MOUNT_POINT;
    wcscpy(point.names, L"\\??\\");
    wcscat(point.names, target);
    point.sub_size = (WORD)((n + 4) * sizeof(WCHAR));
    point.print_offset = (WORD)(point.sub_size + sizeof(WCHAR));
    point.print_size = (WORD)(n * sizeof(WCHAR));
    wcscpy(point.names + n + 5, target);
    point.size = (WORD)(8 + point.print_offset + point.print_size + sizeof(WCHAR));
    CHECK(CreateDirectoryW(L"workspace\\junction", NULL));
    HANDLE h = CreateFileW(L"workspace\\junction", GENERIC_WRITE, 0, NULL, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    CHECK(h != INVALID_HANDLE_VALUE);
    DWORD written;
    BOOL made = DeviceIoControl(h, FSCTL_SET_REPARSE_POINT, &point, 8 + point.size,
        NULL, 0, &written, NULL);
    DWORD error = GetLastError();
    CloseHandle(h);
    if (!made) {
        CHECK(error == ERROR_INVALID_FUNCTION || error == ERROR_NOT_SUPPORTED ||
              error == ERROR_CALL_NOT_IMPLEMENTED || error == ERROR_PRIVILEGE_NOT_HELD);
        printf("junction fixture unavailable (Windows error %lu)\n", error);
    }
    return made;
}

static void paths_and_links(int fd) {
    invalid_paths(fd);
    CHECK(CreateDirectoryW(L"outside", NULL));
    if (junction()) {
        int32_t other;
        CHECK(laccolith_sys_open_workspace("workspace/junction", &other) != LACCOLITH_OK);
        CHECK(laccolith_sys_create_atomic_nofollow(fd, "junction/escape", original, sizeof original)
            == LACCOLITH_ERR_SYMLINK_REJECTED);
        CHECK(GetFileAttributesW(L"outside\\escape") == INVALID_FILE_ATTRIBUTES);
    }
    CHECK(RemoveDirectoryW(L"workspace\\junction"));
    CHECK(RemoveDirectoryW(L"outside"));

    OK(laccolith_sys_create_atomic_nofollow(fd, "Long documented name.txt", original, sizeof original));
    CHECK(read_status(fd, "long documented name.txt") == LACCOLITH_ERR_INVALID_PATH);
    CHECK(laccolith_sys_write_atomic_nofollow(fd, "long documented name.txt", changed, sizeof changed)
        == LACCOLITH_ERR_INVALID_PATH);
    CHECK(laccolith_sys_move_nofollow_v2(fd, "Long documented name.txt", "long documented name.txt")
        != LACCOLITH_OK);
    char short_name[MAX_PATH];
    DWORD n = GetShortPathNameA("workspace\\Long documented name.txt", short_name, MAX_PATH);
    CHECK(n && n < MAX_PATH);
    char *base = strrchr(short_name, '\\');
    CHECK(base);
    if (strcmp(base+1, "Long documented name.txt"))
        CHECK(read_status(fd, base+1) != LACCOLITH_OK);

    CHECK(CreateHardLinkW(L"workspace\\duplicate", L"workspace\\Long documented name.txt", NULL));
    CHECK(read_status(fd, "duplicate") == LACCOLITH_ERR_NON_REGULAR_FILE);
    CHECK(laccolith_sys_write_atomic_nofollow(fd, "duplicate", changed, sizeof changed)
        == LACCOLITH_ERR_NON_REGULAR_FILE);
    CHECK(laccolith_sys_move_nofollow_v2(fd, "duplicate", "other") == LACCOLITH_ERR_NON_REGULAR_FILE);
    CHECK(laccolith_sys_unlink_nofollow(fd, "duplicate") == LACCOLITH_ERR_NON_REGULAR_FILE);
    CHECK(DeleteFileW(L"workspace\\duplicate"));
    read_exact(fd, "Long documented name.txt", original, sizeof original, 0644);
    OK(laccolith_sys_unlink_nofollow(fd, "Long documented name.txt"));
}

static void private_state(void) {
    OK(laccolith_win_private_dir("state/private"));
    OK(laccolith_win_private_dir("state/private"));
    OK(laccolith_win_check_owner("state/private", 1));
    CHECK(laccolith_win_check_owner("state/private/missing", 0) == LACCOLITH_ERR_NOT_FOUND);
    HANDLE h = CreateFileW(L"state\\private\\journal.db", GENERIC_WRITE, 0,
        NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
    CHECK(h != INVALID_HANDLE_VALUE);
    CloseHandle(h);
    OK(laccolith_win_check_owner("state/private/journal.db", 0));
    CHECK(CreateHardLinkW(L"state\\private\\duplicate", L"state\\private\\journal.db", NULL));
    CHECK(laccolith_win_check_owner("state/private/journal.db", 0)
        == LACCOLITH_ERR_NON_REGULAR_FILE);
    CHECK(DeleteFileW(L"state\\private\\duplicate"));
    CHECK(DeleteFileW(L"state\\private\\journal.db"));

    int fd;
    OK(laccolith_sys_open_workspace("state/private", &fd));
    OK(laccolith_sys_create_atomic_nofollow(fd, "registry.toml", original, sizeof original));
    OK(laccolith_win_check_owner("state/private/registry.toml", 0));
    OK(laccolith_sys_write_atomic_nofollow(fd, "registry.toml", changed, sizeof changed));
    OK(laccolith_win_check_owner("state/private/registry.toml", 0));
    PSECURITY_DESCRIPTOR exposed;
    CHECK(ConvertStringSecurityDescriptorToSecurityDescriptorW(
        L"D:P(A;;FA;;;WD)", SDDL_REVISION_1, &exposed, NULL));
    CHECK(SetFileSecurityW(L"state\\private\\registry.toml", DACL_SECURITY_INFORMATION, exposed));
    LocalFree(exposed);
    CHECK(laccolith_win_check_owner("state/private/registry.toml", 0) == LACCOLITH_ERR_PERMISSION);
    CHECK(DeleteFileW(L"state\\private\\registry.toml"));
    OK(laccolith_sys_close_workspace(fd));

    PSECURITY_DESCRIPTOR sd;
    CHECK(ConvertStringSecurityDescriptorToSecurityDescriptorW(
        L"D:P(A;OICI;FA;;;WD)", SDDL_REVISION_1, &sd, NULL));
    SECURITY_ATTRIBUTES security = {sizeof security, sd, FALSE};
    CHECK(CreateDirectoryW(L"state\\insecure", &security));
    CHECK(SetFileSecurityW(L"state\\insecure", DACL_SECURITY_INFORMATION, sd));
    LocalFree(sd);
    CHECK(laccolith_win_private_dir("state/insecure") == LACCOLITH_ERR_PERMISSION);
    CHECK(laccolith_win_check_owner("state/insecure", 1) == LACCOLITH_ERR_PERMISSION);
    CHECK(RemoveDirectoryW(L"state\\insecure"));
    CHECK(RemoveDirectoryW(L"state\\private"));
    CHECK(RemoveDirectoryW(L"state"));
}

static void metadata(int fd) {
    OK(laccolith_sys_create_atomic_nofollow(fd, "x", original, sizeof original));
    CHECK(SetFileAttributesW(L"workspace\\x", FILE_ATTRIBUTE_HIDDEN));
    OK(laccolith_sys_write_atomic_nofollow(fd, "x", changed, sizeof changed));
    CHECK(GetFileAttributesW(L"workspace\\x") & FILE_ATTRIBUTE_HIDDEN);
    CHECK(laccolith_sys_unlink_nofollow(fd, "x") == LACCOLITH_ERR_UNAVAILABLE);
    CHECK(SetFileAttributesW(L"workspace\\x", FILE_ATTRIBUTE_NORMAL));
    read_exact(fd, "x", changed, sizeof changed, 0644);
    DWORD flags;
    CHECK(GetVolumeInformationW(NULL, NULL, 0, NULL, NULL, &flags, NULL, 0));
    if (flags & FILE_NAMED_STREAMS) {
        HANDLE stream = CreateFileW(L"workspace\\x:annotation", GENERIC_WRITE, 0, NULL,
            CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
        CHECK(stream != INVALID_HANDLE_VALUE);
        DWORD bytes;
        CHECK(WriteFile(stream, original, sizeof original, &bytes, NULL));
        CloseHandle(stream);
        CHECK(laccolith_sys_write_atomic_nofollow(fd, "x", original, sizeof original)
            == LACCOLITH_ERR_UNAVAILABLE);
        CHECK(laccolith_sys_unlink_nofollow(fd, "x") == LACCOLITH_ERR_UNAVAILABLE);
        read_exact(fd, "x", changed, sizeof changed, 0644);
        CHECK(DeleteFileW(L"workspace\\x:annotation"));
    } else puts("named stream metadata fixture unavailable on this volume");
    OK(laccolith_sys_unlink_nofollow(fd, "x"));
}

#ifdef LACCOLITH_TEST_WINDOWS_FILES
int laccolith_win_fail_flush;

static void uncertain_changes(int fd) {
    laccolith_win_fail_flush = 1;
    CHECK(laccolith_sys_create_atomic_nofollow(fd, "visible", original, sizeof original)
        == LACCOLITH_ERR_DURABILITY_UNCERTAIN);
    read_exact(fd, "visible", original, sizeof original, 0644);
    laccolith_win_fail_flush = 1;
    CHECK(laccolith_sys_write_atomic_nofollow(fd, "visible", changed, sizeof changed)
        == LACCOLITH_ERR_DURABILITY_UNCERTAIN);
    read_exact(fd, "visible", changed, sizeof changed, 0644);
    laccolith_win_fail_flush = 1;
    CHECK(laccolith_sys_move_nofollow_v2(fd, "visible", "nested/visible")
        == LACCOLITH_ERR_DURABILITY_UNCERTAIN);
    CHECK(read_status(fd, "visible") == LACCOLITH_ERR_NOT_FOUND);
    read_exact(fd, "nested/visible", changed, sizeof changed, 0644);
    laccolith_win_fail_flush = 2;
    CHECK(laccolith_sys_move_nofollow_v2(fd, "nested/visible", "visible")
        == LACCOLITH_ERR_DURABILITY_UNCERTAIN);
    CHECK(read_status(fd, "nested/visible") == LACCOLITH_ERR_NOT_FOUND);
    read_exact(fd, "visible", changed, sizeof changed, 0644);
    laccolith_win_fail_flush = 1;
    CHECK(laccolith_sys_unlink_nofollow(fd, "visible")
        == LACCOLITH_ERR_DURABILITY_UNCERTAIN);
    CHECK(read_status(fd, "visible") == LACCOLITH_ERR_NOT_FOUND);
    laccolith_win_fail_flush = 1;
    CHECK(laccolith_sys_sync_parent_v5(fd, "visible") == LACCOLITH_ERR_IO);
    OK(laccolith_sys_sync_parent_v5(fd, "visible"));
}
#endif

static void file_roundtrip(int fd) {
    laccolith_win_entry *entries;
    size_t count;
    OK(laccolith_win_directory(fd, "nested/sub", 1, &entries, &count));
    CHECK(!count && !entries);
    CHECK(read_status(fd, "nested") == LACCOLITH_ERR_NON_REGULAR_FILE);
    OK(laccolith_sys_create_atomic_nofollow(fd, unicode_name, original, sizeof original));
    CHECK(laccolith_sys_create_atomic_nofollow(fd, unicode_name, changed, sizeof changed)
        != LACCOLITH_OK);
    uint8_t *buf;
    size_t len;
    CHECK(laccolith_sys_read_file_nofollow(fd, unicode_name, 2, &buf, &len)
        == LACCOLITH_ERR_TOO_LARGE);
    CHECK(!buf && !len);
    read_exact(fd, unicode_name, original, sizeof original, 0644);
    OK(laccolith_win_directory(fd, "nested/sub", 0, &entries, &count));
    CHECK(count == 1 && entries[0].kind == 2 &&
          !strcmp(entries[0].name, strrchr(unicode_name, '/')+1));
    laccolith_win_free_entries(entries, count);

    OK(laccolith_sys_write_atomic_nofollow(fd, unicode_name, changed, sizeof changed));
    read_exact(fd, unicode_name, changed, sizeof changed, 0644);
    OK(laccolith_sys_write_atomic_nofollow(fd, unicode_name, original, sizeof original));
    read_exact(fd, unicode_name, original, sizeof original, 0644);
    OK(laccolith_sys_create_atomic_nofollow(fd, "occupied", changed, sizeof changed));
    CHECK(laccolith_sys_move_nofollow_v2(fd, unicode_name, "occupied") != LACCOLITH_OK);
    read_exact(fd, "occupied", changed, sizeof changed, 0644);
    OK(laccolith_sys_unlink_nofollow(fd, "occupied"));
    OK(laccolith_sys_move_nofollow_v2(fd, unicode_name, "moved"));
    CHECK(read_status(fd, unicode_name) == LACCOLITH_ERR_NOT_FOUND);
    OK(laccolith_sys_sync_parent_v5(fd, unicode_name));
    read_exact(fd, "moved", original, sizeof original, 0644);
    OK(laccolith_sys_unlink_nofollow(fd, "moved"));
    OK(laccolith_sys_create_atomic_mode_nofollow_v2(fd, "moved", original, sizeof original, 0644));
    read_exact(fd, "moved", original, sizeof original, 0644);
    OK(laccolith_sys_unlink_nofollow(fd, "moved"));

    CHECK(laccolith_sys_create_atomic_mode_nofollow_v2(fd, "unsupported", NULL, 0, 0751)
        == LACCOLITH_ERR_UNAVAILABLE);
    CHECK(read_status(fd, "unsupported") == LACCOLITH_ERR_NOT_FOUND);
    OK(laccolith_sys_create_atomic_mode_nofollow_v2(fd, "readonly", NULL, 0, 0444));
    read_exact(fd, "readonly", original, 0, 0444);
    CHECK(laccolith_sys_write_atomic_nofollow(fd, "readonly", original, sizeof original)
        == LACCOLITH_ERR_PERMISSION);
    CHECK(SetFileAttributesW(L"workspace\\readonly", FILE_ATTRIBUTE_NORMAL));
    CHECK(DeleteFileW(L"workspace\\readonly"));
#ifdef LACCOLITH_TEST_WINDOWS_FILES
    uncertain_changes(fd);
#endif
    CHECK(RemoveDirectoryW(L"workspace\\nested\\sub"));
    CHECK(RemoveDirectoryW(L"workspace\\nested"));
}

int main(void) {
    WCHAR cwd[MAX_PATH], temp[MAX_PATH], path[MAX_PATH];
    DWORD n = GetCurrentDirectoryW(MAX_PATH, cwd);
    CHECK(n && n < MAX_PATH);
    n = GetTempPathW(MAX_PATH, temp);
    CHECK(n && n < MAX_PATH);
    CHECK(GetTempFileNameW(temp, L"lcf", 0, path));
    CHECK(DeleteFileW(path) && CreateDirectoryW(path, NULL) && SetCurrentDirectoryW(path));
    CHECK(CreateDirectoryW(L"workspace", NULL));
    int32_t fd, other;
    OK(laccolith_sys_open_workspace("workspace", &fd));
    OK(laccolith_sys_open_workspace("./workspace", &other));
    char id[64], again[64];
    OK(laccolith_win_identity("workspace", id));
    OK(laccolith_win_identity("workspace/.", again));
    CHECK(strlen(id) == 49 && !strcmp(id, again));
    OK(laccolith_win_identity(".", again));
    CHECK(strcmp(id, again));
    int lock = laccolith_win_try_lock(fd);
    CHECK(lock >= 0 && laccolith_win_try_lock(other) < 0);
    OK(laccolith_sys_close_workspace(lock));
    lock = laccolith_win_try_lock(other);
    CHECK(lock >= 0);
    OK(laccolith_sys_close_workspace(lock));
    OK(laccolith_sys_close_workspace(other));
    paths_and_links(fd);
    file_roundtrip(fd);
    metadata(fd);
    private_state();
    OK(laccolith_sys_close_workspace(fd));
    CHECK(RemoveDirectoryW(L"workspace"));
    CHECK(SetCurrentDirectoryW(cwd) && RemoveDirectoryW(path));
    puts("Windows filesystem, identity, lock, private state and refusal cases passed");
    return 0;
}
