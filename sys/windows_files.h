#ifndef LACCOLITH_WINDOWS_FILES_H
#define LACCOLITH_WINDOWS_FILES_H

#include "laccolith_sys.h"

/* Internal helpers for the OCaml bridge. Paths are UTF-8, workspace names
   are slash-separated. The lock uses the same close routine as a workspace. */
typedef struct {
    char *name;
    int kind;
} laccolith_win_entry;

int laccolith_win_directory(int32_t fd, const char *rel, int create,
                            laccolith_win_entry **entries, size_t *count);
void laccolith_win_free_entries(laccolith_win_entry *entries, size_t count);
int laccolith_win_try_lock(int32_t fd);
int laccolith_win_private_dir(const char *path);
int laccolith_win_check_owner(const char *path, int is_dir);
int laccolith_win_identity(const char *path, char out[64]);
int laccolith_win_random(uint8_t *out, size_t len);

#endif
