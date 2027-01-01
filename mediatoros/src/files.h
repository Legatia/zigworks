/* Internal: paths and file access for tools, per platform.
 *
 * The permission check compares paths as text, so every path is first brought
 * into one form: absolute, "/" between components, no "." or "..", no
 * trailing "/" except on a root ("/" or "D:/"). */
#ifndef MEDIATOROS_FILES_H
#define MEDIATOROS_FILES_H

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define AN_FS_PATH_MAX 4096

/* Both forms are built everywhere so the tests cover both; an_path_normalize
 * in tools.h is the one for this platform.
 *
 * Windows: only a drive letter with an absolute path. Refused: network and
 * device paths, "D:x" and "\x" (they depend on a current folder), ":" further
 * on (alternate data streams), characters no file name can hold, device names
 * such as NUL, and components ending in a dot or space, which Windows drops. */
int an_path_normalize_posix(const char *in, char *out, size_t outlen);
int an_path_normalize_windows(const char *in, char *out, size_t outlen);

/* Does scope (normalised) contain path (normalised)? Returns the length of
 * scope, or -1. Compares the way this platform's file systems do: exactly on
 * POSIX, ignoring case on Windows. */
long an_path_within(const char *scope, const char *path);

/* Where path really leads, with every link followed. Components that do not
 * exist are kept as written after the part that does. Returns 0, or -1 if the
 * answer cannot be written as a path this platform's tools accept. */
int an_fs_resolve(const char *path, char *out, size_t outlen);

/* A file or folder by what it is, not by what it is called. */
typedef struct an_fs_node {
    size_t len; /* it is the first len characters of the path */
    unsigned long long dev, ino;
} an_fs_node;

/* The folders path goes through, from the root down, and the file itself,
 * as far as they exist. path must come from an_fs_resolve. Returns how many,
 * or -1 if there are more than max or one cannot be looked at.
 *
 * Needed where one thing can have several names that are not links: folders
 * that ignore case, and folders mounted in two places. On Windows this is
 * always 0: an_fs_resolve gives the one name the system itself uses. */
int an_fs_chain(const char *path, an_fs_node *out, int max);
/* What path is, following links. Returns 0, or -1 if that cannot be told. */
int an_fs_identify(const char *path, an_fs_node *out);

/* Reads up to max bytes of a regular file. path must come from an_fs_resolve:
 * if any part of it has become a link since then, this fails rather than
 * follow it. If expect is not NULL, so does any other file than that one;
 * all zeros stands for a file that did not exist. (On Windows expect is not
 * looked at.) *more is set when the file is longer. Returns 0, or -1 with a
 * message in err. */
int an_fs_read(const char *path, const an_fs_node *expect, char *buf, size_t max, size_t *len, int *more, char *err, size_t errlen);

/* fopen for a path in UTF-8, which on Windows fopen itself does not take. */
FILE *an_fopen(const char *path, const char *mode);
/* Opens a log to add to. If it has to be made, it is made for this user alone:
 * a log names what was asked for. */
FILE *an_fopen_log(const char *path);
/* Puts from in the place of to, whether that exists or not. Returns 0 or -1. */
int an_replace(const char *from, const char *to);
/* Writes a whole file: beside it first, as PATH.part, then in its place. So an
 * error on the way, as on a full disk, leaves what was there. 0 or -1. */
int an_write_whole(const char *path, const char *data, size_t len);
/* Hands what was written to f to the disk, not only to the system: a file
 * that takes another's place right after must not be empty after a power
 * cut. 0, or -1 when it could not be written. A file system that has no such
 * thing is no error. */
int an_sync(FILE *f);
int an_remove(const char *path); /* a file. Returns 0 or -1 */
/* Whether nothing has this name: 1 when the system says there is no such
 * file, 0 when something has it, and -1 when the system does not say, as in
 * a folder that may not be looked into. Something is whatever has the name,
 * whether or not it can be opened: a file that may not be read, a folder,
 * and a link, which is looked at itself, so also one that leads nowhere.
 * Opening a file to see whether it is there takes all of these for free. */
int an_name_free(const char *path);
/* The place for a file that is to be written, looked at before the work:
 * what can go wrong with it should do so then. Nothing may have the name,
 * nor the name PATH.part that an_write_whole writes under first, which is as
 * little the caller's to take. Then a file is made under PATH.part, to see
 * that one can be; both names were free, so it is the caller's own. It is
 * removed again, unless hold is set: then it stays for the caller to remove,
 * and while it is there no second name for the same file passes this.
 * Returns 0, or -1 with the reason in err. */
int an_place_free(const char *path, int hold, char *err, size_t errlen);

/* A whole file in memory without reading it: the system brings in what is
 * touched, and a file larger than the memory still opens. For reading only. */
typedef struct {
    const unsigned char *base; /* NULL while nothing is mapped */
    uint64_t size;
    void *os[2]; /* the system's own, on Windows */
} an_mapped;
/* Returns 0, or -1 when it cannot be opened, is no plain file (a folder
 * opens on Linux and macOS, and is none) or is empty. m needs nothing done
 * to it before, and after a -1 nothing is left open. */
int an_map(an_mapped *m, const char *path);
/* m as an_map left it, or all zeros; it is all zeros after. */
void an_unmap(an_mapped *m);

#endif
