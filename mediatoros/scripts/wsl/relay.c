/* Runs the checks of the command (tests/NAME.cmake) against the Linux build
 * from Windows, where WSL has no CMake: this stands in for a program the
 * checks start, and starts the Linux program of its own name under WSL, with
 * every Windows path among its arguments turned into the path Linux has for
 * it (D:/x becomes /mnt/d/x). checks.sh builds and uses it.
 *
 *   RELAY_DIR     the folder that holds the Linux programs, as Windows
 *                 names it (D:/tmp/checks/lin)
 *   RELAY_DISTRO  the WSL distribution, if not the default one
 *
 * Checks that look for a path in what the program says, or that choose by
 * the system CMake runs on (args, daemon), cannot be run this way. */
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

#define ROOM (1 << 16)
static wchar_t line[ROOM];
static size_t used;

static void put(wchar_t c)
{
    if (used + 1 < ROOM) line[used++] = c;
}

static void text(const wchar_t *s)
{
    while (*s) put(*s++);
}

/* one argument, quoted by the rules a command line is taken apart by */
static void quoted(const wchar_t *a)
{
    put(L' '), put(L'"');
    for (size_t i = 0;; i++) {
        size_t slashes = 0;
        while (a[i] == L'\\') slashes++, i++;
        if (!a[i] || a[i] == L'"') slashes = 2 * slashes + (a[i] ? 1 : 0);
        for (size_t k = 0; k < slashes; k++) put(L'\\');
        if (!a[i]) break;
        put(a[i]);
    }
    put(L'"');
}

/* one argument; a Windows path as the path Linux has for it */
static void arg(const wchar_t *a)
{
    static wchar_t path[8192];
    if (((a[0] >= L'A' && a[0] <= L'Z') || (a[0] >= L'a' && a[0] <= L'z')) && a[1] == L':' && (a[2] == L'/' || a[2] == L'\\')) {
        size_t n = (size_t)swprintf(path, 8192, L"/mnt/%lc", (wint_t)towlower(a[0]));
        for (size_t k = 2; a[k] && n + 1 < 8192; k++) path[n++] = a[k] == L'\\' ? L'/' : a[k];
        path[n] = 0;
        quoted(path);
    } else quoted(a);
}

int wmain(int argc, wchar_t **argv)
{
    static wchar_t self[MAX_PATH], dir[1024], distro[256], env[4096], prog[2048];
    wchar_t *base, *dot;
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    DWORD rc = 1;
    if (!GetEnvironmentVariableW(L"RELAY_DIR", dir, 1000)) {
        fprintf(stderr, "relay: RELAY_DIR is not set: the folder that holds the Linux programs, as Windows names it\n");
        return 127;
    }
    GetModuleFileNameW(NULL, self, MAX_PATH);
    base = wcsrchr(self, L'\\');
    base = base ? base + 1 : self;
    if ((dot = wcsrchr(base, L'.')) != NULL) *dot = 0;
    text(L"wsl.exe");
    if (GetEnvironmentVariableW(L"RELAY_DISTRO", distro, 250)) text(L" -d "), text(distro); /* wsl.exe takes the name as it stands, quotes and all */
    text(L" --exec");
    swprintf(prog, 2048, L"%ls/%ls", dir, base);
    arg(prog);
    for (int i = 1; i < argc; i++) arg(argv[i]);
    line[used] = 0;
    /* what the checks say to the program and its stand-in library through the environment */
    if (!GetEnvironmentVariableW(L"WSLENV", env, 2048)) env[0] = 0;
    if (env[0]) wcscat(env, L":");
    wcscat(env, L"FAKE_SAY:FAKE_WAIT_MS:FAKE_EYES_OFF:MEDIATOROS_BUSY_NAME");
    SetEnvironmentVariableW(L"WSLENV", env);
    memset(&si, 0, sizeof(si));
    si.cb = sizeof(si);
    if (!CreateProcessW(NULL, line, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) {
        fprintf(stderr, "relay: wsl.exe could not be started (%lu)\n", (unsigned long)GetLastError());
        return 127;
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    GetExitCodeProcess(pi.hProcess, &rc);
    CloseHandle(pi.hProcess), CloseHandle(pi.hThread);
    return (int)rc;
}
