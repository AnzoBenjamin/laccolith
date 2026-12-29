/* Native Windows backend. Open each component relative to its pinned parent,
   including the rename destination. Win32 path concatenation would re-resolve
   the workspace and all the intermediate components on each operation. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include "windows_files.h"
#include <windows.h>
#include <winternl.h>
#include <aclapi.h>
#include <bcrypt.h>
#include <sddl.h>
#include <fcntl.h>
#include <io.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

/* Omitted from some versions of MinGW's winternl.h. */
NTSTATUS NTAPI NtQueryDirectoryFile(HANDLE, HANDLE, PIO_APC_ROUTINE, PVOID,
    PIO_STATUS_BLOCK, PVOID, ULONG, FILE_INFORMATION_CLASS, BOOLEAN,
    PUNICODE_STRING, BOOLEAN);
NTSTATUS NTAPI NtFlushBuffersFileEx(HANDLE, ULONG, PVOID, ULONG, PIO_STATUS_BLOCK);

#define DIR_ACCESS (FILE_TRAVERSE | FILE_READ_ATTRIBUTES)
#define SHARED (FILE_SHARE_READ | FILE_SHARE_WRITE)
#define MAX_ENTRIES 16384
#define MAX_COMPONENT 255

static int win_error(DWORD e) {
    switch (e) {
    case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND:
        return LACCOLITH_ERR_NOT_FOUND;
    case ERROR_ACCESS_DENIED: case ERROR_SHARING_VIOLATION: case ERROR_WRITE_PROTECT:
        return LACCOLITH_ERR_PERMISSION;
    case ERROR_INVALID_NAME: case ERROR_BAD_PATHNAME: case ERROR_FILENAME_EXCED_RANGE:
        return LACCOLITH_ERR_INVALID_PATH;
    case ERROR_OUTOFMEMORY: case ERROR_NOT_ENOUGH_MEMORY:
        return LACCOLITH_ERR_NO_MEM;
    case ERROR_NOT_SAME_DEVICE: case ERROR_NOT_SUPPORTED: case ERROR_INVALID_FUNCTION:
    case ERROR_CALL_NOT_IMPLEMENTED:
        return LACCOLITH_ERR_UNAVAILABLE;
    case ERROR_DIRECTORY:
        return LACCOLITH_ERR_NON_REGULAR_FILE;
    default:
        return LACCOLITH_ERR_IO;
    }
}

int laccolith_win_random(uint8_t *out, size_t len) {
    if (!out || len > ULONG_MAX) return LACCOLITH_ERR_INVALID_PATH;
    return BCryptGenRandom(NULL, out, (ULONG)len, BCRYPT_USE_SYSTEM_PREFERRED_RNG)
        == 0 ? LACCOLITH_OK : LACCOLITH_ERR_UNAVAILABLE;
}

static int utf16(const char *s, WCHAR **out) {
    if (!s) return LACCOLITH_ERR_INVALID_PATH;
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    if (n < 1 || n > 32767) return LACCOLITH_ERR_INVALID_PATH;
    WCHAR *w = malloc(n * sizeof(WCHAR));
    if (!w) return LACCOLITH_ERR_NO_MEM;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w, n)) {
        free(w);
        return LACCOLITH_ERR_INVALID_PATH;
    }
    *out = w;
    return LACCOLITH_OK;
}

/* No DOS devices (including superscript port numbers), trailing dots/spaces,
   alternate data streams, or alternate separators. Check before any mkdir. */
static int valid_component(const WCHAR *s, size_t n) {
    if (!n || n > MAX_COMPONENT || s[n-1] == L'.' || s[n-1] == L' ') return 0;
    size_t stem = n;
    for (size_t i = 0; i < n; i++) {
        if (s[i] < 32 || wcschr(L"\\/:*?\"<>|", s[i])) return 0;
        if (s[i] == L'.' && stem == n) stem = i;
    }
    while (stem && s[stem-1] == L' ') stem--;
    static const WCHAR *const devices[] = {
        L"CON", L"NUL", L"PRN", L"AUX", L"CONIN$", L"CONOUT$", L"CLOCK$"
    };
    for (size_t i = 0; i < sizeof devices / sizeof *devices; i++)
        if (stem == wcslen(devices[i]) && !_wcsnicmp(s, devices[i], stem)) return 0;
    if (stem == 4 && (!_wcsnicmp(s, L"COM", 3) || !_wcsnicmp(s, L"LPT", 3)) &&
        wcschr(L"0123456789\u00b9\u00b2\u00b3", s[3])) return 0;
    return 1;
}

static int valid_relative(const WCHAR *s) {
    for (;;) {
        const WCHAR *end = wcschr(s, L'/');
        if (!valid_component(s, end ? (size_t)(end - s) : wcslen(s))) return 0;
        if (!end) return 1;
        s = end + 1;
    }
}

static UNICODE_STRING component(WCHAR *name) {
    USHORT n = (USHORT)(wcslen(name) * sizeof(WCHAR));
    UNICODE_STRING u = {n, n, name};
    return u;
}

/* An empty name reopens a directory independently of its enumeration cursor. */
static int open_at(HANDLE parent, WCHAR *name, DWORD access, DWORD share,
                   DWORD disposition, DWORD options, PSECURITY_DESCRIPTOR security,
                   HANDLE *out) {
    OBJECT_ATTRIBUTES obj = {0};
    UNICODE_STRING u = component(name);
    InitializeObjectAttributes(&obj, &u, OBJ_CASE_INSENSITIVE, parent, security);
    IO_STATUS_BLOCK io;
    NTSTATUS status = NtCreateFile(out, access | SYNCHRONIZE | FILE_READ_ATTRIBUTES,
        &obj, &io, NULL, FILE_ATTRIBUTE_NORMAL, share, disposition,
        options | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
        NULL, 0);
    return status == 0 ? LACCOLITH_OK : win_error(RtlNtStatusToDosError(status));
}

static int reopen_dir(HANDLE parent, DWORD access, HANDLE *out) {
    return open_at(parent, L"", access, SHARED, FILE_OPEN, FILE_DIRECTORY_FILE, NULL, out);
}

/* The NT object manager may accept a case alias or an 8.3 name even with
   strict syntax. Query the corresponding long name in the pinned directory. */
static int exact_name(HANDLE parent, WCHAR *name) {
    HANDLE cursor;
    int rc = reopen_dir(parent, FILE_LIST_DIRECTORY, &cursor);
    if (rc) return rc;
    UNICODE_STRING u = component(name);
    IO_STATUS_BLOCK io;
    union { FILE_NAMES_INFORMATION entry; BYTE space[1024]; } buf;
    NTSTATUS status = NtQueryDirectoryFile(cursor, NULL, NULL, NULL, &io, &buf,
        sizeof buf, FileNamesInformation, TRUE, &u, TRUE);
    CloseHandle(cursor);
    if (status != 0) return win_error(RtlNtStatusToDosError(status));
    return buf.entry.FileNameLength == u.Length &&
        !memcmp(buf.entry.FileName, name, u.Length) ? LACCOLITH_OK : LACCOLITH_ERR_INVALID_PATH;
}

static int inspect(HANDLE h, int directory, BY_HANDLE_FILE_INFORMATION *info) {
    if (GetFileType(h) != FILE_TYPE_DISK) return LACCOLITH_ERR_NON_REGULAR_FILE;
    if (!GetFileInformationByHandle(h, info)) return win_error(GetLastError());
    if (info->dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)
        return LACCOLITH_ERR_SYMLINK_REJECTED;
    if (!!(info->dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != !!directory ||
        (!directory && info->nNumberOfLinks != 1))
        return LACCOLITH_ERR_NON_REGULAR_FILE;
    return LACCOLITH_OK;
}

static int open_file(HANDLE parent, WCHAR *name, DWORD access, DWORD share,
                     HANDLE *file, BY_HANDLE_FILE_INFORMATION *info) {
    int rc = open_at(parent, name, access, share, FILE_OPEN, 0, NULL, file);
    if (rc) return rc;
    rc = inspect(*file, 0, info);
    if (!rc) rc = exact_name(parent, name);
    if (rc) CloseHandle(*file);
    return rc;
}

static int sync_dir(HANDLE h) {
#ifdef LACCOLITH_TEST_WINDOWS_FILES
    extern int laccolith_win_fail_flush;
    if (laccolith_win_fail_flush > 0 && !--laccolith_win_fail_flush)
        return LACCOLITH_ERR_IO;
#endif
    HANDLE writable;
    int rc = reopen_dir(h, FILE_ADD_FILE | FILE_ADD_SUBDIRECTORY, &writable);
    if (rc) return rc;
    /* Request the OS data and metadata flush. Physical power-loss durability
       also depends on the filesystem, device and storage controller. */
    IO_STATUS_BLOCK io;
    NTSTATUS status = NtFlushBuffersFileEx(writable, 0, NULL, 0, &io);
    if (status != 0) rc = win_error(RtlNtStatusToDosError(status));
    CloseHandle(writable);
    return rc;
}

/* Hold an open directory without FILE_SHARE_DELETE while opening each child.
   The private state path may create missing components with an explicit DACL. */
static int walk(HANDLE *dir, WCHAR *path, int create, int exact,
                PSECURITY_DESCRIPTOR security) {
    if (!*path) return LACCOLITH_OK;
    if (!valid_relative(path)) return LACCOLITH_ERR_INVALID_PATH;
    while (path) {
        WCHAR *next = wcschr(path, L'/');
        if (next) *next++ = 0;
        HANDLE child;
        int rc = open_at(*dir, path, DIR_ACCESS | (security ? READ_CONTROL : 0),
            SHARED, create ? FILE_OPEN_IF : FILE_OPEN, FILE_DIRECTORY_FILE, security, &child);
        if (rc) return rc;
        BY_HANDLE_FILE_INFORMATION info;
        rc = inspect(child, 1, &info);
        if (!rc && exact) rc = exact_name(*dir, path);
        if (!rc && create && !security) rc = sync_dir(*dir);
        if (rc) {
            CloseHandle(child);
            return rc;
        }
        CloseHandle(*dir);
        *dir = child;
        path = next;
    }
    return LACCOLITH_OK;
}

/* Only resolve the host-supplied starting path through DOS. Walk its expanded
   local drive path from the volume root so a junction in a parent is refused. */
static int absolute(const char *path, int file, PSECURITY_DESCRIPTOR create, HANDLE *out) {
    WCHAR *input;
    int rc = utf16(path, &input);
    if (rc) return rc;
    if (!*input || (wcschr(L"\\/", input[0]) && wcschr(L"\\/", input[1]))) {
        free(input);
        return LACCOLITH_ERR_INVALID_PATH;
    }
    DWORD n = GetFullPathNameW(input, 0, NULL, NULL);
    if (n < 4 || n > 32767) { free(input); return LACCOLITH_ERR_INVALID_PATH; }
    WCHAR *full = malloc(n * sizeof(WCHAR));
    if (!full) { free(input); return LACCOLITH_ERR_NO_MEM; }
    DWORD used = GetFullPathNameW(input, n, full, NULL);
    free(input);
    if (used < 3 || used >= n || full[1] != L':' || full[2] != L'\\') {
        free(full);
        return LACCOLITH_ERR_INVALID_PATH;
    }
    WCHAR drive[] = {full[0], L':', L'\\', 0};
    UINT type = GetDriveTypeW(drive);
    if (type != DRIVE_FIXED && type != DRIVE_REMOVABLE) {
        free(full);
        return LACCOLITH_ERR_UNAVAILABLE;
    }
    HANDLE current = CreateFileW(drive, DIR_ACCESS, SHARED, NULL, OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (current == INVALID_HANDLE_VALUE) {
        rc = win_error(GetLastError());
        free(full);
        return rc;
    }
    BY_HANDLE_FILE_INFORMATION drive_info;
    rc = inspect(current, 1, &drive_info);
    for (size_t i = 3; i < used; i++) if (full[i] == L'\\') full[i] = L'/';
    if (used > 3 && full[used - 1] == L'/') full[used - 1] = 0;
    WCHAR *relative = full + 3;
    WCHAR *leaf = NULL;
    if (file) {
        if (!valid_relative(relative)) rc = LACCOLITH_ERR_INVALID_PATH;
        leaf = wcsrchr(relative, L'/');
        if (leaf) *leaf++ = 0;
        else { leaf = relative; relative = L""; }
    }
    if (!rc) rc = walk(&current, relative, create != NULL, 0, create);
    if (!rc && file) {
        BY_HANDLE_FILE_INFORMATION info;
        HANDLE child;
        rc = open_file(current, leaf, READ_CONTROL, SHARED, &child, &info);
        if (!rc) { CloseHandle(current); current = child; }
    } else if (!rc && !create) {
        HANDLE readable;
        rc = reopen_dir(current, DIR_ACCESS | FILE_LIST_DIRECTORY | READ_CONTROL, &readable);
        if (!rc) { CloseHandle(current); current = readable; }
    }
    free(full);
    if (rc) CloseHandle(current);
    else *out = current;
    return rc;
}

static int descriptor(HANDLE h) {
    int fd = _open_osfhandle((intptr_t)h, _O_BINARY | _O_NOINHERIT);
    if (fd < 0) CloseHandle(h);
    return fd;
}

int32_t laccolith_sys_open_workspace(const char *path, int32_t *out) {
    if (!out) return LACCOLITH_ERR_INVALID_PATH;
    *out = -1;
    HANDLE h;
    int rc = absolute(path, 0, NULL, &h);
    if (rc) return rc;
    *out = descriptor(h);
    return *out < 0 ? LACCOLITH_ERR_IO : LACCOLITH_OK;
}

int32_t laccolith_sys_close_workspace(int32_t fd) {
    return fd >= 0 && !_close(fd) ? LACCOLITH_OK : LACCOLITH_ERR_IO;
}

static int workspace(int32_t fd, HANDLE *out) {
    if (fd < 0) return LACCOLITH_ERR_INVALID_PATH;
    HANDLE root = (HANDLE)_get_osfhandle(fd);
    if (root == INVALID_HANDLE_VALUE) return LACCOLITH_ERR_INVALID_PATH;
    return reopen_dir(root, DIR_ACCESS, out);
}

typedef struct {
    HANDLE dir;
    WCHAR *path;
    WCHAR *leaf;
} parent_path;

static void release(parent_path *p) {
    CloseHandle(p->dir);
    free(p->path);
}

static int parent_of(int32_t fd, const char *path, parent_path *p) {
    int rc = utf16(path, &p->path);
    if (rc) return rc;
    if (!valid_relative(p->path)) { free(p->path); return LACCOLITH_ERR_INVALID_PATH; }
    rc = workspace(fd, &p->dir);
    if (rc) { free(p->path); return rc; }
    p->leaf = wcsrchr(p->path, L'/');
    if (!p->leaf) p->leaf = p->path;
    else {
        *p->leaf++ = 0;
        rc = walk(&p->dir, p->path, 0, 1, NULL);
        if (rc) release(p);
    }
    return rc;
}

int32_t laccolith_sys_sync_parent_v5(int32_t fd, const char *path) {
    parent_path p;
    int rc = parent_of(fd, path, &p);
    if (rc) return rc;
    rc = sync_dir(p.dir);
    release(&p);
    return rc;
}

static int identity(HANDLE h, char out[64]) {
    FILE_ID_INFO id;
    if (!GetFileInformationByHandleEx(h, FileIdInfo, &id, sizeof id))
        return LACCOLITH_ERR_UNAVAILABLE;
    snprintf(out, 64, "%016llx-", (unsigned long long)id.VolumeSerialNumber);
    for (size_t i = 0; i < sizeof id.FileId.Identifier; i++)
        snprintf(out + 17 + 2*i, 3, "%02x", id.FileId.Identifier[i]);
    return LACCOLITH_OK;
}

int laccolith_win_identity(const char *path, char out[64]) {
    if (!out) return LACCOLITH_ERR_INVALID_PATH;
    HANDLE h;
    int rc = absolute(path, 0, NULL, &h);
    if (rc) return rc;
    rc = identity(h, out);
    CloseHandle(h);
    return rc;
}

/* A first-instance named pipe is exclusive even for two attempts in one
   thread. No workspace lock file is needed. The name remains reserved until
   the last duplicated server handle closes, including an installer child. */
int laccolith_win_try_lock(int32_t fd) {
    HANDLE h;
    char id[64], name[128];
    if (workspace(fd, &h)) return -1;
    int rc = identity(h, id);
    CloseHandle(h);
    if (rc) return -1;
    snprintf(name, sizeof name, "\\\\.\\pipe\\laccolith-workspace-%s", id);
    HANDLE lock = CreateNamedPipeA(name, PIPE_ACCESS_INBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE,
        PIPE_REJECT_REMOTE_CLIENTS, 1, 0, 0, 0, NULL);
    return lock == INVALID_HANDLE_VALUE ? -1 : descriptor(lock);
}

typedef union {
    TOKEN_USER user;
    BYTE storage[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE];
} user_info;

typedef union {
    TOKEN_OWNER owner;
    BYTE storage[sizeof(TOKEN_OWNER) + SECURITY_MAX_SID_SIZE];
} owner_info;

static int current_user(user_info *user, owner_info *default_owner) {
    HANDLE token;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token))
        return win_error(GetLastError());
    DWORD bytes;
    int rc = GetTokenInformation(token, TokenUser, user, sizeof *user, &bytes) &&
        GetTokenInformation(token, TokenOwner, default_owner, sizeof *default_owner, &bytes) ?
        LACCOLITH_OK : win_error(GetLastError());
    CloseHandle(token);
    return rc;
}

static int private_object(const char *path, int directory, int create) {
    user_info user;
    owner_info default_owner;
    int rc = current_user(&user, &default_owner);
    if (rc) return rc;
    PSID me = user.user.User.Sid;
    PSECURITY_DESCRIPTOR initial = NULL;
    if (create) {
        WCHAR *sid;
        if (!ConvertSidToStringSidW(me, &sid)) return win_error(GetLastError());
        WCHAR sddl[512];
        int n = swprintf(sddl, 512, L"O:%lsD:P(A;OICI;FA;;;%ls)", sid, sid);
        LocalFree(sid);
        if (n < 0 || !ConvertStringSecurityDescriptorToSecurityDescriptorW(
                sddl, SDDL_REVISION_1, &initial, NULL))
            return LACCOLITH_ERR_UNAVAILABLE;
    }
    HANDLE h;
    rc = absolute(path, !directory, initial, &h);
    if (initial) LocalFree(initial);
    if (rc) return rc;
    PSID owner;
    PACL acl;
    PSECURITY_DESCRIPTOR sd = NULL;
    DWORD error = GetSecurityInfo(h, SE_FILE_OBJECT,
        OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
        &owner, NULL, &acl, NULL, &sd);
    CloseHandle(h);
    if (error) return win_error(error);
    /* Elevated tokens can assign BUILTIN\Administrators as the default owner
       of files created without an explicit descriptor, including SQLite
       sidecars. Accept it only for files under this token and still require
       the same user/System-only DACL. Private directories use an explicit
       user owner and inherit no grants from the surrounding profile. */
    int valid_owner = owner && (EqualSid(me, owner) ||
        (!directory && IsWellKnownSid(owner, WinBuiltinAdministratorsSid) &&
         EqualSid(owner, default_owner.owner.Owner)));
    if (!valid_owner || !acl || !acl->AceCount)
        rc = LACCOLITH_ERR_PERMISSION;
    /* Refuse unknown ACE types and grants outside the user and LocalSystem, including
       inherit-only grants that could expose a future database or journal. */
    int inherits = 0;
    for (DWORD i = 0; !rc && i < acl->AceCount; i++) {
        ACCESS_ALLOWED_ACE *ace;
        if (!GetAce(acl, i, (void **)&ace) || ace->Header.AceType != ACCESS_ALLOWED_ACE_TYPE ||
            (!EqualSid(me, &ace->SidStart) && !IsWellKnownSid(&ace->SidStart, WinLocalSystemSid))) {
            rc = LACCOLITH_ERR_PERMISSION;
            break;
        }
        DWORD flags = ace->Header.AceFlags;
        if (EqualSid(me, &ace->SidStart) && (flags & OBJECT_INHERIT_ACE) && (flags & CONTAINER_INHERIT_ACE) &&
            !(flags & NO_PROPAGATE_INHERIT_ACE)) inherits = 1;
    }
    if (directory && !inherits) rc = LACCOLITH_ERR_PERMISSION;
    LocalFree(sd);
    return rc;
}

int laccolith_win_private_dir(const char *path) { return private_object(path, 1, 1); }
int laccolith_win_check_owner(const char *path, int is_dir) {
    return private_object(path, is_dir, 0);
}

void laccolith_win_free_entries(laccolith_win_entry *entries, size_t count) {
    for (size_t i = 0; i < count; i++) free(entries[i].name);
    free(entries);
}

static int enumerate(HANDLE dir, laccolith_win_entry **entries, size_t *count) {
    HANDLE cursor;
    int rc = reopen_dir(dir, FILE_LIST_DIRECTORY, &cursor);
    if (rc) return rc;
    union { FILE_ID_BOTH_DIR_INFO entry; BYTE space[16384]; } buf;
    FILE_INFO_BY_HANDLE_CLASS query = FileIdBothDirectoryRestartInfo;
    size_t capacity = 0;
    while (!rc) {
        if (!GetFileInformationByHandleEx(cursor, query, &buf, sizeof buf)) {
            DWORD error = GetLastError();
            if (error != ERROR_NO_MORE_FILES) rc = win_error(error);
            break;
        }
        query = FileIdBothDirectoryInfo;
        FILE_ID_BOTH_DIR_INFO *item = &buf.entry;
        for (;;) {
            WCHAR name[MAX_COMPONENT+1];
            size_t n = item->FileNameLength / sizeof(WCHAR);
            if (n > MAX_COMPONENT) { rc = LACCOLITH_ERR_INVALID_PATH; break; }
            memcpy(name, item->FileName, n * sizeof(WCHAR));
            name[n] = 0;
            if (wcscmp(name, L".") && wcscmp(name, L"..")) {
                if (*count == MAX_ENTRIES) { rc = LACCOLITH_ERR_TOO_LARGE; break; }
                if (*count == capacity) {
                    capacity = capacity ? capacity * 2 : 32;
                    void *data = realloc(*entries, capacity * sizeof **entries);
                    if (!data) { rc = LACCOLITH_ERR_NO_MEM; break; }
                    *entries = data;
                }
                char utf8[MAX_COMPONENT*4+1];
                if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, name, -1,
                                         utf8, sizeof utf8, NULL, NULL)) {
                    rc = LACCOLITH_ERR_INVALID_PATH;
                    break;
                }
                int kind = 0;
                if (valid_component(name, n) && !(item->FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) {
                    if (item->FileAttributes & FILE_ATTRIBUTE_DIRECTORY) kind = 1;
                    else {
                        HANDLE h;
                        BY_HANDLE_FILE_INFORMATION info;
                        rc = open_at(dir, name, 0, SHARED, FILE_OPEN, 0, NULL, &h);
                        if (rc) break;
                        if (!inspect(h, 0, &info)) kind = 2;
                        CloseHandle(h);
                    }
                }
                char *copy = _strdup(utf8);
                if (!copy) { rc = LACCOLITH_ERR_NO_MEM; break; }
                (*entries)[(*count)++] = (laccolith_win_entry){copy, kind};
            }
            if (!item->NextEntryOffset) break;
            item = (FILE_ID_BOTH_DIR_INFO *)((BYTE *)item + item->NextEntryOffset);
        }
    }
    CloseHandle(cursor);
    return rc;
}

int laccolith_win_directory(int32_t fd, const char *rel, int create,
                            laccolith_win_entry **entries, size_t *count) {
    if (!entries || !count) return LACCOLITH_ERR_INVALID_PATH;
    *entries = NULL;
    *count = 0;
    WCHAR *path;
    int rc = utf16(rel, &path);
    if (rc) return rc;
    HANDLE dir;
    rc = workspace(fd, &dir);
    if (!rc) {
        rc = walk(&dir, path, create, 1, NULL);
        if (!rc && !create) rc = enumerate(dir, entries, count);
        CloseHandle(dir);
    }
    free(path);
    if (rc) {
        laccolith_win_free_entries(*entries, *count);
        *entries = NULL;
        *count = 0;
    }
    return rc;
}

int32_t laccolith_sys_read_file_mode_nofollow_v2(int32_t fd, const char *path,
    size_t max_bytes, uint8_t **out, size_t *len, uint32_t *mode) {
    if (!out || !len) return LACCOLITH_ERR_INVALID_PATH;
    *out = NULL;
    *len = 0;
    parent_path p;
    int rc = parent_of(fd, path, &p);
    if (rc) return rc;
    HANDLE h;
    BY_HANDLE_FILE_INFORMATION info;
    rc = open_file(p.dir, p.leaf, GENERIC_READ, FILE_SHARE_READ, &h, &info);
    release(&p);
    if (rc) return rc;
    uint64_t bytes = ((uint64_t)info.nFileSizeHigh << 32) | info.nFileSizeLow;
    if (bytes > max_bytes) rc = LACCOLITH_ERR_TOO_LARGE;
    else {
        uint8_t *buf = malloc(bytes ? (size_t)bytes : 1);
        if (!buf) rc = LACCOLITH_ERR_NO_MEM;
        size_t done = 0;
        while (!rc && done < bytes) {
            DWORD got;
            DWORD chunk = (DWORD)min(bytes - done, 1024*1024);
            if (!ReadFile(h, buf + done, chunk, &got, NULL)) rc = win_error(GetLastError());
            else if (!got) rc = LACCOLITH_ERR_IO;
            else done += got;
        }
        BY_HANDLE_FILE_INFORMATION after;
        if (!rc && (!GetFileInformationByHandle(h, &after) ||
            after.nFileSizeHigh != info.nFileSizeHigh || after.nFileSizeLow != info.nFileSizeLow ||
            after.nNumberOfLinks != info.nNumberOfLinks || after.dwFileAttributes != info.dwFileAttributes ||
            after.nFileIndexHigh != info.nFileIndexHigh || after.nFileIndexLow != info.nFileIndexLow ||
            CompareFileTime(&after.ftLastWriteTime, &info.ftLastWriteTime))) rc = LACCOLITH_ERR_IO;
        if (rc) free(buf);
        else {
            *out = buf;
            *len = done;
            if (mode) *mode = (info.dwFileAttributes & FILE_ATTRIBUTE_READONLY) ? 0444 : 0644;
        }
    }
    CloseHandle(h);
    return rc;
}

int32_t laccolith_sys_read_file_nofollow(int32_t fd, const char *path, size_t max_bytes,
                                         uint8_t **out, size_t *len) {
    return laccolith_sys_read_file_mode_nofollow_v2(fd, path, max_bytes, out, len, NULL);
}

/* FileRenameInformation accepts a directory handle and a single relative
   name. No copy fallback or replacement on a create/move conflict. */
static int rename_to(HANDLE h, parent_path *to, int replace) {
    union { FILE_RENAME_INFORMATION info; BYTE space[1024]; } buf = {0};
    FILE_RENAME_INFORMATION *r = &buf.info;
    r->ReplaceIfExists = replace != 0;
    r->RootDirectory = to->dir;
    r->FileNameLength = (DWORD)(wcslen(to->leaf) * sizeof(WCHAR));
    memcpy(r->FileName, to->leaf, r->FileNameLength);
    IO_STATUS_BLOCK io;
    NTSTATUS st = NtSetInformationFile(h, &io, r,
        (ULONG)sizeof(FILE_RENAME_INFORMATION) + r->FileNameLength,
        FileRenameInformation);
    return st == 0 ? LACCOLITH_OK : win_error(RtlNtStatusToDosError(st));
}

static int dispose(HANDLE h) {
    FILE_DISPOSITION_INFO info = {TRUE};
    return SetFileInformationByHandle(h, FileDispositionInfo, &info, sizeof info)
        ? LACCOLITH_OK : win_error(GetLastError());
}

static int temporary(HANDLE dir, HANDLE *out) {
    BYTE nonce[16];
    int rc = laccolith_win_random(nonce, sizeof nonce);
    if (rc) return rc;
    WCHAR name[64] = L".laccolith.tmp.";
    size_t n = wcslen(name);
    for (size_t i = 0; i < sizeof nonce; i++) {
        name[n++] = L"0123456789abcdef"[nonce[i] >> 4];
        name[n++] = L"0123456789abcdef"[nonce[i] & 15];
    }
    return open_at(dir, name, GENERIC_WRITE | DELETE | READ_CONTROL, 0, FILE_CREATE,
        FILE_NON_DIRECTORY_FILE | FILE_WRITE_THROUGH, NULL, out);
}

/* A receipt can only recreate ordinary files. Refuse to drop named streams,
   extended attributes, encryption, compression or other special metadata. */
static int ordinary(HANDLE file, DWORD attributes) {
    if (attributes & FILE_ATTRIBUTE_READONLY) return LACCOLITH_ERR_PERMISSION;
    if (attributes & ~(FILE_ATTRIBUTE_NORMAL | FILE_ATTRIBUTE_ARCHIVE |
                       FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM))
        return LACCOLITH_ERR_UNAVAILABLE;
    FILE_EA_INFORMATION ea;
    IO_STATUS_BLOCK io;
    if (NtQueryInformationFile(file, &io, &ea, sizeof ea, FileEaInformation) || ea.EaSize)
        return LACCOLITH_ERR_UNAVAILABLE;
    DWORD flags;
    if (!GetVolumeInformationByHandleW(file, NULL, 0, NULL, NULL, &flags, NULL, 0))
        return LACCOLITH_ERR_UNAVAILABLE;
    if (flags & FILE_NAMED_STREAMS) {
        union { FILE_STREAM_INFO info; BYTE space[1024]; } streams;
        if (!GetFileInformationByHandleEx(file, FileStreamInfo, &streams, sizeof streams) ||
            streams.info.NextEntryOffset || streams.info.StreamNameLength != 7 * sizeof(WCHAR) ||
            memcmp(streams.info.StreamName, L"::$DATA", 7 * sizeof(WCHAR)))
            return LACCOLITH_ERR_UNAVAILABLE;
    }
    return LACCOLITH_OK;
}

/* Check the actual ACL of a freshly created sibling before writing any
   contents. Undo of deletion also creates a new file in this directory.
   Refuse a different owner/DACL rather than silently widening access. */
static int same_access(HANDLE original, HANDLE fresh) {
    PSECURITY_DESCRIPTOR sd[2] = {NULL, NULL};
    PACL acl[2];
    PSID owner[2];
    int rc = LACCOLITH_OK;
    for (int i = 0; i < 2; i++) {
        DWORD e = GetSecurityInfo(i ? fresh : original, SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &owner[i], NULL, &acl[i], NULL, &sd[i]);
        if (e) { rc = win_error(e); goto done; }
        SECURITY_DESCRIPTOR_CONTROL control;
        DWORD revision;
        if (!owner[i] || !acl[i] ||
            !GetSecurityDescriptorControl(sd[i], &control, &revision) ||
            (control & SE_DACL_PROTECTED)) {
            rc = LACCOLITH_ERR_UNAVAILABLE;
            goto done;
        }
    }
    if (!EqualSid(owner[0], owner[1]) || acl[0]->AceCount != acl[1]->AceCount)
        rc = LACCOLITH_ERR_UNAVAILABLE;
    for (DWORD i = 0; !rc && i < acl[0]->AceCount; i++) {
        ACE_HEADER *a, *b;
        if (!GetAce(acl[0], i, (void **)&a) || !GetAce(acl[1], i, (void **)&b) ||
            a->AceSize != b->AceSize || memcmp(a, b, a->AceSize))
            rc = LACCOLITH_ERR_UNAVAILABLE;
    }
done:
    if (sd[0]) LocalFree(sd[0]);
    if (sd[1]) LocalFree(sd[1]);
    return rc;
}

static int write_data(HANDLE h, const uint8_t *data, size_t len,
                      const BY_HANDLE_FILE_INFORMATION *original, uint32_t mode) {
    while (len) {
        DWORD wrote;
        if (!WriteFile(h, data, (DWORD)min(len, 1024*1024), &wrote, NULL))
            return win_error(GetLastError());
        if (!wrote) return LACCOLITH_ERR_IO;
        data += wrote;
        len -= wrote;
    }
    if (original || mode == 0444) {
        FILE_BASIC_INFO info = {0};
        if (original) {
            memcpy(&info.CreationTime, &original->ftCreationTime, sizeof info.CreationTime);
            info.FileAttributes = original->dwFileAttributes;
        } else info.FileAttributes = FILE_ATTRIBUTE_READONLY;
        if (!SetFileInformationByHandle(h, FileBasicInfo, &info, sizeof info))
            return win_error(GetLastError());
    }
    return FlushFileBuffers(h) ? LACCOLITH_OK : win_error(GetLastError());
}

static int install(int32_t fd, const char *path, const uint8_t *data,
                   size_t len, int replace, uint32_t mode) {
    if ((len && !data) || mode > 0777) return LACCOLITH_ERR_INVALID_PATH;
    if (mode != 0644 && mode != 0444) return LACCOLITH_ERR_UNAVAILABLE;
    parent_path p;
    int rc = parent_of(fd, path, &p);
    if (rc) return rc;
    HANDLE prior, temp;
    BY_HANDLE_FILE_INFORMATION info;
    rc = open_file(p.dir, p.leaf, GENERIC_READ, FILE_SHARE_READ, &prior, &info);
    int existing = rc == LACCOLITH_OK;
    if (existing) rc = replace ? ordinary(prior, info.dwFileAttributes) : LACCOLITH_ERR_IO;
    else if (rc == LACCOLITH_ERR_NOT_FOUND) rc = LACCOLITH_OK;
    if (!rc) rc = temporary(p.dir, &temp);
    if (rc) {
        if (existing) CloseHandle(prior);
        release(&p);
        return rc;
    }
    if (existing) rc = same_access(prior, temp);
    if (!rc) rc = write_data(temp, data, len, existing ? &info : NULL, mode);
    /* A classic Windows replace requires the previous handle to close. Keep
       the parent and the new object pinned throughout the rename. */
    if (existing) CloseHandle(prior);
    if (!rc) rc = rename_to(temp, &p, existing);
    if (rc) {
        if (mode == 0444) {
            FILE_BASIC_INFO normal = {0};
            normal.FileAttributes = FILE_ATTRIBUTE_NORMAL;
            SetFileInformationByHandle(temp, FileBasicInfo, &normal, sizeof normal);
        }
        dispose(temp);
    }
    BOOL closed = CloseHandle(temp);
    if (!rc && (!closed || sync_dir(p.dir))) rc = LACCOLITH_ERR_DURABILITY_UNCERTAIN;
    release(&p);
    return rc;
}

int32_t laccolith_sys_create_atomic_nofollow(int32_t fd, const char *path,
                                            const uint8_t *data, size_t len) {
    return install(fd, path, data, len, 0, 0644);
}

int32_t laccolith_sys_create_observed_v6(int32_t fd, const char *path,
    const uint8_t *data, size_t len, uint32_t *out_mode) {
    if (!out_mode) return LACCOLITH_ERR_INVALID_PATH;
    int rc = install(fd, path, data, len, 0, 0644);
    /* The Windows adapter exposes a writable file as 0644. */
    if (!rc) *out_mode = 0644;
    return rc;
}

int32_t laccolith_sys_create_atomic_mode_nofollow_v2(int32_t fd, const char *path,
    const uint8_t *data, size_t len, uint32_t mode) {
    return install(fd, path, data, len, 0, mode);
}

int32_t laccolith_sys_write_atomic_nofollow(int32_t fd, const char *path,
                                           const uint8_t *data, size_t len) {
    return install(fd, path, data, len, 1, 0644);
}

int32_t laccolith_sys_unlink_nofollow(int32_t fd, const char *path) {
    parent_path p;
    int rc = parent_of(fd, path, &p);
    if (rc) return rc;
    HANDLE h;
    BY_HANDLE_FILE_INFORMATION info;
    rc = open_file(p.dir, p.leaf, GENERIC_READ | DELETE, 0, &h, &info);
    if (!rc) {
        rc = ordinary(h, info.dwFileAttributes);
        if (!rc && (info.dwFileAttributes & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM)))
            rc = LACCOLITH_ERR_UNAVAILABLE;
        HANDLE sibling;
        if (!rc) rc = temporary(p.dir, &sibling);
        if (!rc) {
            rc = same_access(h, sibling);
            int cleanup = dispose(sibling);
            CloseHandle(sibling);
            if (!rc) rc = cleanup;
        }
        if (!rc) rc = dispose(h);
        BOOL closed = CloseHandle(h);
        if (!rc && (!closed || sync_dir(p.dir))) rc = LACCOLITH_ERR_DURABILITY_UNCERTAIN;
    }
    release(&p);
    return rc;
}

int32_t laccolith_sys_move_nofollow_v2(int32_t fd, const char *src, const char *dst) {
    parent_path from, to;
    int rc = parent_of(fd, src, &from);
    if (rc) return rc;
    rc = parent_of(fd, dst, &to);
    if (!rc) {
        HANDLE h;
        BY_HANDLE_FILE_INFORMATION info;
        /* Windows can treat a case-only rename as a rename of the same
           object. Refuse any occupied name, then still use no-replace for
           races with a newly created destination. */
        rc = open_file(to.dir, to.leaf, 0, SHARED, &h, &info);
        if (!rc) {
            CloseHandle(h);
            rc = LACCOLITH_ERR_IO;
        } else if (rc == LACCOLITH_ERR_NOT_FOUND) {
            rc = open_file(from.dir, from.leaf, DELETE, 0, &h, &info);
        }
        if (!rc) {
            rc = rename_to(h, &to, 0);
            BOOL closed = CloseHandle(h);
            if (!rc) {
                int dst_sync = sync_dir(to.dir);
                int src_sync = sync_dir(from.dir);
                if (!closed || dst_sync || src_sync) rc = LACCOLITH_ERR_DURABILITY_UNCERTAIN;
            }
        }
        release(&to);
    }
    release(&from);
    return rc;
}
