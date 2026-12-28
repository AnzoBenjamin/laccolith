/* One foreground console per process, as on the POSIX bridge. Use the wide
   console APIs on both sides so neither console code page needs changing. */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include <windows.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "laccolith_sys.h"

extern int laccolith_windows_has_pty(void);

uint32_t laccolith_sys_abi_version(void) { return LACCOLITH_SYS_ABI_VERSION; }

void laccolith_sys_term_size_v5(uint32_t *cols, uint32_t *rows) {
    CONSOLE_SCREEN_BUFFER_INFO info;
    int ok = GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE), &info);
    if (cols) *cols = ok ? info.srWindow.Right - info.srWindow.Left + 1 : 80;
    if (rows) *rows = ok ? info.srWindow.Bottom - info.srWindow.Top + 1 : 24;
}

void laccolith_sys_capabilities(laccolith_sys_caps_t *caps) {
    if (!caps) return;
    DWORD mode;
    memset(caps, 0, sizeof(*caps));
    caps->abi_version = LACCOLITH_SYS_ABI_VERSION;
    caps->is_tty = GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), &mode) != 0;
    caps->has_vt_mouse = caps->is_tty &&
        GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode);
    caps->has_pty = laccolith_windows_has_pty();
    laccolith_sys_term_size_v5(&caps->term_cols, &caps->term_rows);
}

static struct {
    int active;
    HANDLE input, output;
    DWORD input_mode, output_mode;
    CONSOLE_CURSOR_INFO cursor;
    WCHAR high;
    char bytes[64];
    size_t length, offset;
    WORD repeats;
} winterm;

static int winterm_write(const WCHAR *data, size_t len) {
    while (len) {
        DWORD n, chunk = len > 8192 ? 8192 : (DWORD)len;
        if (chunk < len && IS_HIGH_SURROGATE(data[chunk - 1])) chunk--;
        if (!WriteConsoleW(winterm.output, data, chunk, &n, NULL) || !n)
            return LACCOLITH_ERR_IO;
        data += n;
        len -= n;
    }
    return LACCOLITH_OK;
}

static int winterm_sequence(const WCHAR *text) {
    return winterm_write(text, wcslen(text));
}

int32_t laccolith_sys_term_leave_raw(void) {
    if (!winterm.active) return LACCOLITH_OK;
    int rc = winterm_sequence(L"\x1b[?1006l\x1b[?1000l\x1b[?2004l\x1b[?1049l");
    /* Try every restoration, even after a disconnected output stream. */
    if (!SetConsoleCursorInfo(winterm.output, &winterm.cursor)) rc = LACCOLITH_ERR_IO;
    if (!SetConsoleMode(winterm.output, winterm.output_mode)) rc = LACCOLITH_ERR_IO;
    /* Quick Edit and Insert Mode require ENABLE_EXTENDED_FLAGS to change.
       Restore their values before restoring that flag itself. */
    if (!(winterm.input_mode & ENABLE_EXTENDED_FLAGS) &&
        !SetConsoleMode(winterm.input, winterm.input_mode | ENABLE_EXTENDED_FLAGS))
        rc = LACCOLITH_ERR_IO;
    if (!SetConsoleMode(winterm.input, winterm.input_mode)) rc = LACCOLITH_ERR_IO;
    memset(&winterm, 0, sizeof(winterm));
    return rc;
}

static void winterm_restore(void) { laccolith_sys_term_leave_raw(); }

int32_t laccolith_sys_term_enter_raw(void) {
    static int registered;
    if (winterm.active) return LACCOLITH_OK;
    winterm.input = GetStdHandle(STD_INPUT_HANDLE);
    winterm.output = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!GetConsoleMode(winterm.input, &winterm.input_mode) ||
        !GetConsoleMode(winterm.output, &winterm.output_mode) ||
        !GetConsoleCursorInfo(winterm.output, &winterm.cursor))
        return LACCOLITH_ERR_UNAVAILABLE;
    if (!registered) {
        if (atexit(winterm_restore)) return LACCOLITH_ERR_IO;
        registered = 1;
    }
    DWORD output = winterm.output_mode | ENABLE_PROCESSED_OUTPUT |
                   ENABLE_VIRTUAL_TERMINAL_PROCESSING;
    DWORD input = (winterm.input_mode | ENABLE_EXTENDED_FLAGS | ENABLE_MOUSE_INPUT |
                   ENABLE_VIRTUAL_TERMINAL_INPUT) &
                  ~(ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT |
                    ENABLE_QUICK_EDIT_MODE);
    if (!SetConsoleMode(winterm.output, output)) return LACCOLITH_ERR_UNAVAILABLE;
    if (!SetConsoleMode(winterm.input, input)) {
        if (!SetConsoleMode(winterm.output, winterm.output_mode)) return LACCOLITH_ERR_IO;
        return LACCOLITH_ERR_UNAVAILABLE;
    }
    winterm.active = 1;
    if (winterm_sequence(L"\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1000h\x1b[?1006h")) {
        laccolith_sys_term_leave_raw();
        return LACCOLITH_ERR_IO;
    }
    return LACCOLITH_OK;
}

int32_t laccolith_sys_term_write_sync(const uint8_t *data, size_t len) {
    if (!winterm.active) return LACCOLITH_ERR_UNAVAILABLE;
    if (!data && len) return LACCOLITH_ERR_INVALID_PATH;
    if (len > INT_MAX) return LACCOLITH_ERR_TOO_LARGE;
    WCHAR *text = NULL;
    int count = 0;
    if (len) {
        text = malloc(len * sizeof(*text));
        if (!text) return LACCOLITH_ERR_NO_MEM;
        count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)data,
                                    (int)len, text, (int)len);
        if (!count) { free(text); return LACCOLITH_ERR_IO; }
    }
    int rc = winterm_sequence(L"\x1b[?2026h");
    if (!rc) rc = winterm_write(text, (size_t)count);
    int end = winterm_sequence(L"\x1b[?2026l");
    free(text);
    return rc ? rc : end;
}

/* Console hosts can return either translated VT characters or native records.
   Convert the latter into the byte stream consumed by the same input parser. */
static size_t winterm_key(const KEY_EVENT_RECORD *key) {
    if (!key->bKeyDown) return 0;
    const char *seq = NULL;
    WCHAR ch = key->uChar.UnicodeChar;
    if ((key->dwControlKeyState & SHIFT_PRESSED) && key->wVirtualKeyCode == VK_TAB)
        seq = "\x1b[Z";
    else if ((key->dwControlKeyState & SHIFT_PRESSED) && key->wVirtualKeyCode == VK_RETURN)
        seq = "\x1b[13;2u";
    else if (!ch) {
        switch (key->wVirtualKeyCode) {
        case VK_UP: seq = "\x1b[A"; break;
        case VK_DOWN: seq = "\x1b[B"; break;
        case VK_RIGHT: seq = "\x1b[C"; break;
        case VK_LEFT: seq = "\x1b[D"; break;
        case VK_PRIOR: seq = "\x1b[5~"; break;
        case VK_NEXT: seq = "\x1b[6~"; break;
        default: return 0;
        }
    }
    if (seq) {
        winterm.high = 0;
        size_t n = strlen(seq);
        memcpy(winterm.bytes, seq, n);
        return n;
    }
    if (IS_HIGH_SURROGATE(ch)) { winterm.high = ch; return 0; }
    WCHAR pair[2] = { winterm.high, ch };
    winterm.high = 0;
    int both = pair[0] && IS_LOW_SURROGATE(ch);
    return (size_t)WideCharToMultiByte(CP_UTF8, 0, both ? pair : pair + 1, both ? 2 : 1,
                                       winterm.bytes, sizeof(winterm.bytes), NULL, NULL);
}

static size_t winterm_mouse(const MOUSE_EVENT_RECORD *event) {
    int button;
    char final = 'M';
    if (event->dwEventFlags == MOUSE_WHEELED)
        button = (SHORT)HIWORD(event->dwButtonState) > 0 ? 64 : 65;
    else if (event->dwEventFlags & (MOUSE_MOVED | MOUSE_HWHEELED)) return 0;
    else if (event->dwButtonState & FROM_LEFT_1ST_BUTTON_PRESSED) button = 0;
    else if (event->dwButtonState & FROM_LEFT_2ND_BUTTON_PRESSED) button = 1;
    else if (event->dwButtonState & RIGHTMOST_BUTTON_PRESSED) button = 2;
    else { button = 3; final = 'm'; }
    CONSOLE_SCREEN_BUFFER_INFO info;
    if (!GetConsoleScreenBufferInfo(winterm.output, &info)) return 0;
    int col = event->dwMousePosition.X - info.srWindow.Left + 1;
    int row = event->dwMousePosition.Y - info.srWindow.Top + 1;
    if (col <= 0 || row <= 0) return 0;
    int n = snprintf(winterm.bytes, sizeof(winterm.bytes), "\x1b[<%d;%d;%d%c",
                     button, col, row, final);
    return n > 0 && (size_t)n < sizeof(winterm.bytes) ? (size_t)n : 0;
}

int32_t laccolith_sys_term_read_input(uint32_t timeout_ms, uint8_t *buf,
                                      size_t max_len, size_t *out_len) {
    if (!out_len || !buf || !max_len) return LACCOLITH_ERR_INVALID_PATH;
    *out_len = 0;
    if (!winterm.active) return LACCOLITH_ERR_UNAVAILABLE;
    ULONGLONG start = GetTickCount64();
    /* Bound discarded records per poll so a busy mouse cannot starve timers. */
    for (unsigned records = 0; records < 512; records++) {
        while (winterm.repeats) {
            size_t n = winterm.length - winterm.offset;
            if (n > max_len - *out_len) n = max_len - *out_len;
            memcpy(buf + *out_len, winterm.bytes + winterm.offset, n);
            *out_len += n;
            winterm.offset += n;
            if (winterm.offset == winterm.length) {
                winterm.offset = 0;
                winterm.repeats--;
            }
            if (*out_len == max_len) return LACCOLITH_OK;
        }
        ULONGLONG elapsed = GetTickCount64() - start;
        DWORD delay = *out_len || elapsed >= timeout_ms ? 0 : timeout_ms - (DWORD)elapsed;
        DWORD ready = WaitForSingleObject(winterm.input, delay);
        if (ready == WAIT_TIMEOUT) return LACCOLITH_OK;
        INPUT_RECORD record;
        DWORD n;
        if (ready != WAIT_OBJECT_0 || !ReadConsoleInputW(winterm.input, &record, 1, &n) || !n)
            return LACCOLITH_ERR_UNAVAILABLE;
        if (record.EventType == KEY_EVENT) {
            winterm.length = winterm_key(&record.Event.KeyEvent);
            if (winterm.length) winterm.repeats = record.Event.KeyEvent.wRepeatCount;
        } else if (record.EventType == MOUSE_EVENT) {
            winterm.length = winterm_mouse(&record.Event.MouseEvent);
            if (winterm.length) winterm.repeats = 1;
        }
    }
    return LACCOLITH_OK;
}
