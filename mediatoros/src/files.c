/* Paths and file access for tools.
 *
 * Platform status: the POSIX and Windows parts are built and tested. */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#if defined(__linux__)
#define _GNU_SOURCE 1 /* glibc has O_PATH only with this */
#endif
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "files.h"

#include "mediatoros/json.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <io.h>
#include <windows.h>
#else
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

/* ---------- normal form ------------------------------------------------ */

static char lower(char c) { return c >= 'A' && c <= 'Z' ? (char)(c + 32) : c; }

/* Names that mean a device in every folder, with or without an extension. */
static int is_device_name(const char *c, size_t len)
{
    static const char *const NAMES[] = {"con", "prn", "aux", "nul", "conin$", "conout$"};
    size_t n = 0;
    while (n < len && c[n] != '.') n++;
    while (n > 0 && c[n - 1] == ' ') n--;
    for (size_t i = 0; i < sizeof(NAMES) / sizeof(NAMES[0]); i++) {
        size_t k = 0;
        while (k < n && NAMES[i][k] && lower(c[k]) == NAMES[i][k]) k++;
        if (k == n && !NAMES[i][k]) return 1;
    }
    if (n >= 4 && ((lower(c[0]) == 'c' && lower(c[1]) == 'o' && lower(c[2]) == 'm') ||
                   (lower(c[0]) == 'l' && lower(c[1]) == 'p' && lower(c[2]) == 't'))) {
        if (n == 4 && c[3] >= '0' && c[3] <= '9') return 1;
        /* superscript 1, 2 and 3 count as digits here */
        if (n == 5 && c[3] == '\xC2' && (c[4] == '\xB9' || c[4] == '\xB2' || c[4] == '\xB3')) return 1;
    }
    return 0;
}

static int windows_component_ok(const char *c, size_t len)
{
    for (size_t i = 0; i < len; i++)
        if ((unsigned char)c[i] < 32 || strchr("<>:\"|?*", c[i])) return 0;
    return c[len - 1] != '.' && c[len - 1] != ' ' && !is_device_name(c, len);
}

/* Appends the components of p to out, which already holds a root of rootlen
 * characters ending in "/". windows also accepts "\" and refuses the names
 * listed in files.h. */
static int add_components(const char *p, char *out, size_t outlen, size_t rootlen, int windows)
{
    size_t n = rootlen;
    while (*p) {
        while (*p == '/' || (windows && *p == '\\')) p++;
        if (!*p) break;
        const char *e = p;
        while (*e && *e != '/' && !(windows && *e == '\\')) e++;
        size_t len = (size_t)(e - p);
        if (len == 1 && p[0] == '.') {
            /* stay */
        } else if (len == 2 && p[0] == '.' && p[1] == '.') {
            while (n > rootlen && out[n - 1] != '/') n--;
            if (n > rootlen) n--; /* drop the separator too; never climbs above the root */
        } else {
            if (windows && !windows_component_ok(p, len)) return -1;
            if (n > rootlen) {
                if (n + 1 >= outlen) return -1;
                out[n++] = '/';
            }
            if (len >= outlen - n) return -1;
            memcpy(out + n, p, len);
            n += len;
        }
        p = e;
    }
    out[n] = '\0';
    return 0;
}

int an_path_normalize_posix(const char *in, char *out, size_t outlen)
{
    if (!in || in[0] != '/' || !out || outlen < 2) return -1;
    out[0] = '/';
    return add_components(in, out, outlen, 1, 0);
}

int an_path_normalize_windows(const char *in, char *out, size_t outlen)
{
    if (!in || !out || outlen < 4) return -1;
    char drive = lower(in[0]);
    if (drive < 'a' || drive > 'z' || in[1] != ':' || (in[2] != '/' && in[2] != '\\')) return -1;
    out[0] = (char)(drive - 32);
    out[1] = ':';
    out[2] = '/';
    return add_components(in + 2, out, outlen, 3, 1);
}

/* ---------- Windows ---------------------------------------------------- */

#if defined(_WIN32)

static wchar_t *widen(const char *s, const wchar_t *prefix)
{
    size_t pre = wcslen(prefix);
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, NULL, 0);
    wchar_t *w = n > 0 ? (wchar_t *)malloc((pre + (size_t)n) * sizeof(wchar_t)) : NULL;
    if (!w) return NULL;
    memcpy(w, prefix, pre * sizeof(wchar_t));
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s, -1, w + pre, n);
    return w;
}

long an_path_within(const char *scope, const char *path)
{
    size_t sl = strlen(scope);
    if (sl == 0) return -1;
    /* Same rule as NTFS: upper-case one UTF-16 unit at a time. So the number
     * of units is what has to match, not the number of bytes. */
    wchar_t *ws = widen(scope, L""), *wp = widen(path, L"");
    long r = -1;
    if (ws && wp) {
        size_t wsl = wcslen(ws), wpl = wcslen(wp);
        if (wpl >= wsl && CompareStringOrdinal(ws, (int)wsl, wp, (int)wsl, TRUE) == CSTR_EQUAL &&
            (wpl == wsl || ws[wsl - 1] == L'/' || wp[wsl] == L'/'))
            r = (long)sl;
    }
    free(ws);
    free(wp);
    return r;
}

/* "\\?\" turns off every rewriting Windows would do to the name. */
static HANDLE open_exact(const char *path, DWORD access, DWORD flags)
{
    wchar_t *w = widen(path, L"\\\\?\\");
    if (!w) {
        SetLastError(ERROR_INVALID_NAME);
        return INVALID_HANDLE_VALUE;
    }
    for (wchar_t *c = w; *c; c++)
        if (*c == L'/') *c = L'\\';
    HANDLE h = CreateFileW(w, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, flags,
                           NULL);
    free(w);
    return h;
}

/* The path of an open file, normalised. -1 if it has none with a drive
 * letter, such as a file on a network share. */
static int handle_path(HANDLE h, char *out, size_t outlen)
{
    int rc = -1;
    DWORD n = GetFinalPathNameByHandleW(h, NULL, 0, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    wchar_t *w = n > 0 ? (wchar_t *)malloc(((size_t)n + 1) * sizeof(wchar_t)) : NULL;
    if (w) {
        DWORD got = GetFinalPathNameByHandleW(h, w, n + 1, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
        char *u = NULL;
        if (got > 4 && got <= n && wcsncmp(w, L"\\\\?\\", 4) == 0 && w[5] == L':') {
            int un = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w + 4, -1, NULL, 0, NULL, NULL);
            u = un > 0 ? (char *)malloc((size_t)un) : NULL;
            if (u) WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w + 4, -1, u, un, NULL, NULL);
        }
        if (u) rc = an_path_normalize_windows(u, out, outlen);
        free(u);
    }
    free(w);
    return rc;
}

/* 1 = resolved, 0 = does not exist (or cannot be opened), -1 = refuse */
static int resolve_existing(const char *path, char *out, size_t outlen)
{
    HANDLE h = open_exact(path, 0, FILE_FLAG_BACKUP_SEMANTICS); /* no access asked for: only its name */
    if (h == INVALID_HANDLE_VALUE) return 0;
    int rc = handle_path(h, out, outlen);
    CloseHandle(h);
    return rc == 0 ? 1 : -1;
}

static int is_folder(const char *path)
{
    BY_HANDLE_FILE_INFORMATION info;
    HANDLE h = open_exact(path, 0, FILE_FLAG_BACKUP_SEMANTICS);
    if (h == INVALID_HANDLE_VALUE) return 0;
    int yes = GetFileInformationByHandle(h, &info) && (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY);
    CloseHandle(h);
    return yes;
}

static void win_error(char *err, size_t errlen, const char *what, DWORD code)
{
    char msg[160] = "";
    if (code == ERROR_FILE_NOT_FOUND || code == ERROR_PATH_NOT_FOUND) an_strlcpy(msg, "no such file", sizeof(msg));
    else if (code == ERROR_ACCESS_DENIED) an_strlcpy(msg, "access denied", sizeof(msg));
    else if (code == ERROR_SHARING_VIOLATION) an_strlcpy(msg, "another program has it open", sizeof(msg));
    else snprintf(msg, sizeof(msg), "Windows error %lu", (unsigned long)code);
    snprintf(err, errlen, "%s: %s", what, msg);
}

int an_fs_chain(const char *path, an_fs_node *out, int max)
{
    (void)path;
    (void)out;
    (void)max;
    return 0;
}

int an_fs_identify(const char *path, an_fs_node *out)
{
    (void)path;
    (void)out;
    return -1;
}

int an_fs_read(const char *path, const an_fs_node *expect, char *buf, size_t max, size_t *len, int *more, char *err, size_t errlen)
{
    char now[AN_FS_PATH_MAX];
    BY_HANDLE_FILE_INFORMATION info;
    (void)expect;
    *len = 0;
    *more = 0;
    /* Not with FILE_FLAG_BACKUP_SEMANTICS: an administrator would then read
     * what is locked or closed to them. Without it a folder does not open. */
    HANDLE h = open_exact(path, GENERIC_READ, 0);
    if (h == INVALID_HANDLE_VALUE) {
        DWORD code = GetLastError();
        if (is_folder(path)) snprintf(err, errlen, "not a regular file");
        else win_error(err, errlen, "cannot open file", code);
        return -1;
    }
    if (GetFileType(h) != FILE_TYPE_DISK || !GetFileInformationByHandle(h, &info) ||
        (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE))) {
        CloseHandle(h);
        snprintf(err, errlen, "not a regular file");
        return -1;
    }
    /* What was opened has to be what was approved. Asked of the open file, so
     * a folder swapped for a junction in between cannot change the answer. */
    if (handle_path(h, now, sizeof(now)) != 0 || strcmp(now, path) != 0) {
        CloseHandle(h);
        snprintf(err, errlen, "cannot open file: its path leads somewhere else");
        return -1;
    }
    for (;;) {
        char extra;
        int full = *len == max;
        DWORD want = full ? 1 : (DWORD)(max - *len), got = 0;
        if (!ReadFile(h, full ? &extra : buf + *len, want, &got, NULL)) {
            win_error(err, errlen, "read failed", GetLastError());
            CloseHandle(h);
            return -1;
        }
        if (full) *more = got > 0;
        if (full || got == 0) break;
        *len += got;
    }
    CloseHandle(h);
    return 0;
}

/* ---------- POSIX ------------------------------------------------------ */

#else

long an_path_within(const char *scope, const char *path)
{
    size_t sl = strlen(scope);
    if (sl == 0 || strncmp(scope, path, sl) != 0) return -1;
    return path[sl] == '\0' || path[sl] == '/' || scope[sl - 1] == '/' ? (long)sl : -1;
}

static int resolve_existing(const char *path, char *out, size_t outlen)
{
    char *rp = realpath(path, NULL);
    if (!rp) return 0;
    int cut = an_strlcpy(out, rp, outlen);
    free(rp);
    return cut ? -1 : 1;
}

#if defined(__linux__) && !defined(O_PATH)
#error "O_PATH is needed: without it a sandboxed daemon cannot walk down to the files it may read"
#endif
#if defined(O_PATH)
#define DIR_FLAGS (O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) /* works without read permission */
#elif defined(O_SEARCH)
#define DIR_FLAGS (O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
#else
#define DIR_FLAGS (O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
#endif

/* Opens an absolute path one component at a time, refusing links in each. */
static int open_without_links(const char *path, int flags)
{
    char part[AN_FS_PATH_MAX];
    int dir = open("/", DIR_FLAGS & ~O_NOFOLLOW);
    const char *p = path;
    while (dir >= 0) {
        while (*p == '/') p++;
        size_t len = strcspn(p, "/");
        if (len == 0 || len >= sizeof(part)) { /* the root itself, or absurd */
            close(dir);
            errno = len ? ENAMETOOLONG : EISDIR;
            return -1;
        }
        memcpy(part, p, len);
        part[len] = '\0';
        p += len;
        int last = *p == '\0';
        int next = openat(dir, part, last ? flags | O_NOFOLLOW | O_CLOEXEC : DIR_FLAGS);
        int e = errno;
        close(dir);
        errno = e;
        if (last || next < 0) return next;
        dir = next;
    }
    return -1;
}

static void fill_node(const struct stat *st, size_t len, an_fs_node *out)
{
    out->len = len;
    out->dev = (unsigned long long)st->st_dev;
    out->ino = (unsigned long long)st->st_ino;
}

int an_fs_chain(const char *path, an_fs_node *out, int max)
{
    char part[AN_FS_PATH_MAX];
    size_t n = strlen(path);
    int count = 0;
    if (path[0] != '/' || n >= sizeof(part)) return -1;
    for (size_t len = 1;;) { /* "/" first */
        struct stat st;
        memcpy(part, path, len);
        part[len] = '\0';
        if (lstat(part, &st) != 0) return errno == ENOENT || errno == ENOTDIR ? count : -1;
        if (count == max) return -1;
        fill_node(&st, len, &out[count++]);
        if (len >= n) return count;
        size_t next = len == 1 ? 1 : len + 1;
        len = next + strcspn(path + next, "/");
    }
}

int an_fs_identify(const char *path, an_fs_node *out)
{
    struct stat st;
    if (stat(path, &st) != 0) return -1;
    fill_node(&st, strlen(path), out);
    return 0;
}

int an_fs_read(const char *path, const an_fs_node *expect, char *buf, size_t max, size_t *len, int *more, char *err, size_t errlen)
{
    struct stat st;
    *len = 0;
    *more = 0;
    /* O_NONBLOCK: opening a FIFO nobody writes to would hang the daemon */
    int fd = open_without_links(path, O_RDONLY | O_NONBLOCK | O_NOCTTY);
    if (fd < 0) {
        snprintf(err, errlen, "cannot open file: %s", strerror(errno));
        return -1;
    }
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        snprintf(err, errlen, "not a regular file");
        return -1;
    }
    if (expect && (expect->dev != (unsigned long long)st.st_dev || expect->ino != (unsigned long long)st.st_ino)) {
        close(fd);
        snprintf(err, errlen, "the file was replaced while the request was checked; try again");
        return -1;
    }
    for (;;) {
        char extra;
        int full = *len == max;
        ssize_t r = read(fd, full ? &extra : buf + *len, full ? 1 : max - *len);
        if (r < 0) {
            if (errno == EINTR) continue;
            snprintf(err, errlen, "read failed: %s", strerror(errno));
            close(fd);
            return -1;
        }
        if (full) *more = r > 0;
        if (full || r == 0) break;
        *len += (size_t)r;
    }
    close(fd);
    return 0;
}
#endif

/* ---------- shared ------------------------------------------------------ */

int an_fs_resolve(const char *path, char *out, size_t outlen)
{
    char head[AN_FS_PATH_MAX];
    if (an_strlcpy(head, path, sizeof(head))) return -1;
    size_t cut = strlen(head), root = head[0] == '/' ? 1 : 3; /* "/" or "D:/" */
    if (cut < root) return -1;
    for (;;) {
        int r = resolve_existing(head, out, outlen);
        if (r < 0) return -1;
        if (r > 0) break;
        if (cut <= root) return an_strlcpy(out, path, outlen) ? -1 : 0; /* not even the root exists */
        while (cut > root && head[cut - 1] != '/') cut--; /* one component shorter */
        if (cut > root) cut--;
        head[cut] = '\0';
    }
    const char *rest = path + cut;
    while (*rest == '/') rest++;
    if (!*rest) return 0;
    size_t n = strlen(out), rl = strlen(rest);
    if (n + rl + 2 > outlen) return -1;
    if (out[n - 1] != '/') out[n++] = '/';
    memcpy(out + n, rest, rl + 1);
    return 0;
}

FILE *an_fopen(const char *path, const char *mode)
{
#if defined(_WIN32)
    WCHAR w[AN_FS_PATH_MAX], m[8];
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, w, AN_FS_PATH_MAX) ||
        !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, mode, -1, m, 8))
        return NULL;
    return _wfopen(w, m);
#else
    return fopen(path, mode);
#endif
}

int an_sync(FILE *f)
{
    if (fflush(f) != 0) return -1;
#if defined(_WIN32)
    if (_commit(_fileno(f)) == 0) return 0;
#else
    if (fsync(fileno(f)) == 0) return 0;
#endif
    /* what is no disk, or a file system without it: nothing more can be done there */
    return errno == EINVAL || errno == ENOTSUP || errno == ENOSYS ? 0 : -1;
}

int an_write_whole(const char *path, const char *data, size_t len)
{
    char part[AN_FS_PATH_MAX];
    if (snprintf(part, sizeof(part), "%s.part", path) >= (int)sizeof(part)) return -1;
    FILE *f = an_fopen(part, "wb");
    if (!f) return -1;
    int ok = fwrite(data, 1, len, f) == len && an_sync(f) == 0;
    if (fclose(f) != 0) ok = 0;
    if (ok && an_replace(part, path) != 0) ok = 0;
    if (!ok) an_remove(part);
    return ok ? 0 : -1;
}

FILE *an_fopen_log(const char *path)
{
#if defined(_WIN32)
    return an_fopen(path, "a"); /* a new file takes its folder's rights there */
#else
    int fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0600);
    FILE *f = fd >= 0 ? fdopen(fd, "a") : NULL;
    if (fd >= 0 && !f) close(fd);
    return f;
#endif
}

int an_replace(const char *from, const char *to)
{
#if defined(_WIN32)
    WCHAR a[AN_FS_PATH_MAX], b[AN_FS_PATH_MAX];
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, from, -1, a, AN_FS_PATH_MAX) ||
        !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, to, -1, b, AN_FS_PATH_MAX))
        return -1;
    return MoveFileExW(a, b, MOVEFILE_REPLACE_EXISTING) ? 0 : -1;
#else
    return rename(from, to) == 0 ? 0 : -1;
#endif
}

int an_remove(const char *path)
{
#if defined(_WIN32)
    WCHAR w[AN_FS_PATH_MAX];
    return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, w, AN_FS_PATH_MAX) && DeleteFileW(w) ? 0 : -1;
#else
    return unlink(path) == 0 ? 0 : -1;
#endif
}

int an_name_free(const char *path)
{
#if defined(_WIN32)
    WCHAR w[AN_FS_PATH_MAX];
    DWORD why;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, w, AN_FS_PATH_MAX)) return -1;
    if (GetFileAttributesW(w) != INVALID_FILE_ATTRIBUTES) return 0; /* of a link, these are the link's own */
    why = GetLastError();
    /* no such file, no such folder for it to be in, or a name no file can have */
    return why == ERROR_FILE_NOT_FOUND || why == ERROR_PATH_NOT_FOUND || why == ERROR_INVALID_NAME || why == ERROR_DIRECTORY ? 1 : -1;
#else
    struct stat st;
    if (lstat(path, &st) == 0) return 0;
    /* no such file, or what it would be in is no folder */
    return errno == ENOENT || errno == ENOTDIR ? 1 : -1;
#endif
}

int an_place_free(const char *path, int hold, char *err, size_t errlen)
{
    char part[AN_FS_PATH_MAX];
    const char *const mine[2] = {path, part};
    FILE *f;
    if (snprintf(part, sizeof(part), "%s.part", path) >= (int)sizeof(part)) {
        snprintf(err, errlen, "cannot write %.300s: the name is too long", path);
        return -1;
    }
    for (int i = 0; i < 2; i++) {
        int is_free = an_name_free(mine[i]);
        if (is_free == 1) continue;
        if (is_free == 0) snprintf(err, errlen, "%.1000s exists already; choose another name or remove it", mine[i]);
        else snprintf(err, errlen, "%.1000s: it cannot be seen whether a file of this name is there, so nothing is written to it", mine[i]);
        return -1;
    }
    f = an_fopen(part, "ab");
    if (!f) {
        snprintf(err, errlen, "cannot write %.1000s: the folder it goes in has to be there, and has to take a file of this name", path);
        return -1;
    }
    fclose(f);
    if (!hold) an_remove(part);
    return 0;
}

/* ---------- a file in memory -------------------------------------------- */

#if defined(_WIN32)
int an_map(an_mapped *m, const char *path)
{
    WCHAR w[AN_FS_PATH_MAX];
    LARGE_INTEGER size;
    HANDLE file, mapping = NULL;
    const unsigned char *base = NULL;
    memset(m, 0, sizeof(*m));
    if (!path || !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, w, AN_FS_PATH_MAX)) return -1;
    file = CreateFileW(w, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return -1;
    if (GetFileSizeEx(file, &size) && size.QuadPart > 0 && (uint64_t)size.QuadPart <= SIZE_MAX)
        mapping = CreateFileMappingW(file, NULL, PAGE_READONLY, 0, 0, NULL);
    if (mapping) base = (const unsigned char *)MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, 0);
    if (!base) {
        if (mapping) CloseHandle(mapping);
        CloseHandle(file);
        return -1;
    }
    m->base = base, m->size = (uint64_t)size.QuadPart, m->os[0] = file, m->os[1] = mapping;
    return 0;
}

void an_unmap(an_mapped *m)
{
    if (m->base) {
        UnmapViewOfFile(m->base);
        CloseHandle((HANDLE)m->os[1]);
        CloseHandle((HANDLE)m->os[0]);
    }
    memset(m, 0, sizeof(*m));
}
#else
int an_map(an_mapped *m, const char *path)
{
    struct stat st;
    int fd;
    void *p;
    memset(m, 0, sizeof(*m));
    fd = path ? open(path, O_RDONLY) : -1;
    if (fd < 0) return -1;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || (uint64_t)st.st_size > SIZE_MAX) {
        close(fd);
        return -1;
    }
    p = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return -1;
    m->base = (const unsigned char *)p, m->size = (uint64_t)st.st_size;
    return 0;
}

void an_unmap(an_mapped *m)
{
    if (m->base) munmap((void *)m->base, (size_t)m->size);
    memset(m, 0, sizeof(*m));
}
#endif
