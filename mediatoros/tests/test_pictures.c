/* Pictures: files, lists and folders of them, and with a stand-in library
 * (fake_llama.c) the rows they become.
 * Usage: test_pictures LIBRARY */
#include "../src/files.h"
#include "../src/pictures.h"
#include "mediatoros/json.h"
#include "t.h"

#include <stdlib.h>
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <sys/stat.h>
#include <unistd.h>
#endif

static char g_err[1500];

static void put(const char *path, const char *bytes, size_t n)
{
    FILE *f = an_fopen(path, "wb");
    CHECK(f && fwrite(bytes, 1, n, f) == n);
    if (f) fclose(f);
}

static void put_text(const char *path, const char *text) { put(path, text, strlen(text)); }

static void make_folder(const char *path)
{
#if defined(_WIN32)
    wchar_t w[300];
    CHECK(MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 300) && CreateDirectoryW(w, NULL));
#else
    CHECK(mkdir(path, 0700) == 0);
#endif
}

static void drop_folder(const char *path)
{
#if defined(_WIN32)
    wchar_t w[300];
    if (MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 300)) RemoveDirectoryW(w);
#else
    rmdir(path);
#endif
}

/* What the tests make, so that it can be taken away before and after. */
static const char *const FILES[] = {
    "tp/cats/a.png", "tp/cats/b.JPG",  "tp/cats/notes.txt", "tp/cats/.hidden.png", "tp/dogs/c.gif", "tp/dogs/d.jpeg", "tp/dogs/e.bmp",
    "tp/loose.png",  "tp/list.txt",    "tp/empty/x.txt",    "tp/caf\xC3\xA9/f.png", "tp/pairs.txt",  "tp/big.bin",     "tp/none.bin",
    "tp/eyes.mm",    "tp/model.gguf",  "tp/p1.png",         "tp/p2.png",           "tp/bad.png",    "tp/flat/g.png",  "tp/flat/h.txt",
};
static const char *const FOLDERS[] = {"tp/cats", "tp/dogs", "tp/empty", "tp/caf\xC3\xA9", "tp/flat", "tp/bare", "tp"};

static void clean(void)
{
    for (size_t i = 0; i < sizeof(FILES) / sizeof(FILES[0]); i++) an_remove(FILES[i]);
    for (size_t i = 0; i < sizeof(FOLDERS) / sizeof(FOLDERS[0]); i++) drop_folder(FOLDERS[i]);
}

static int says(int rc, const char *why)
{
    int ok = rc != 0 && strstr(g_err, why) != NULL;
    if (!ok) fprintf(stderr, "  wanted \"%s\", got %s\"%s\"\n", why, rc ? "" : "no error and ", g_err);
    g_err[0] = '\0';
    return ok;
}

static void files(void)
{
    size_t len = 7;
    static char big[200001];
    for (size_t i = 0; i < sizeof(big); i++) big[i] = (char)(i * 7 + i / 251);
    put("tp/big.bin", big, sizeof(big));
    put("tp/none.bin", "", 0);
    /* all of it, up to the last byte that is allowed and not one more */
    unsigned char *b = an_read_whole("tp/big.bin", sizeof(big), &len, g_err, sizeof(g_err));
    CHECK(b && len == sizeof(big) && memcmp(b, big, sizeof(big)) == 0);
    free(b);
    b = an_read_whole("tp/big.bin", 64u << 20, &len, g_err, sizeof(g_err));
    CHECK(b && len == sizeof(big) && memcmp(b, big, sizeof(big)) == 0);
    free(b);
    b = an_read_whole("tp/big.bin", sizeof(big) - 1, &len, g_err, sizeof(g_err));
    CHECK(!b && len == 0 && says(1, "tp/big.bin is larger than 0 MB"));
    CHECK(!an_read_whole("tp/big.bin", 65536, &len, g_err, sizeof(g_err)) && says(1, "is larger than"));
    CHECK(!an_read_whole("tp/big.bin", 65535, &len, g_err, sizeof(g_err)) && says(1, "is larger than"));
    CHECK(!an_read_whole("tp/none.bin", 100, &len, g_err, sizeof(g_err)) && says(1, "tp/none.bin is empty"));
    CHECK(!an_read_whole("tp/missing.bin", 100, &len, g_err, sizeof(g_err)) && says(1, "cannot read tp/missing.bin"));
    CHECK(!an_read_whole(NULL, 100, &len, g_err, sizeof(g_err)) && says(1, "cannot read"));

    /* beside the file that names it, unless it says where from the root */
    char out[64];
    CHECK(an_path_beside("a/b/list.txt", "c.png", out, sizeof(out)) == 0 && strcmp(out, "a/b/c.png") == 0);
    CHECK(an_path_beside("list.txt", "c.png", out, sizeof(out)) == 0 && strcmp(out, "c.png") == 0);
    CHECK(an_path_beside("", "x/c.png", out, sizeof(out)) == 0 && strcmp(out, "x/c.png") == 0);
    CHECK(an_path_beside("a/list.txt", "../c.png", out, sizeof(out)) == 0 && strcmp(out, "a/../c.png") == 0);
    CHECK(an_path_beside("a/list.txt", "/x/c.png", out, sizeof(out)) == 0 && strcmp(out, "/x/c.png") == 0);
#if defined(_WIN32)
    CHECK(an_path_beside("a\\b\\list.txt", "c.png", out, sizeof(out)) == 0 && strcmp(out, "a\\b\\c.png") == 0);
    CHECK(an_path_beside("a/list.txt", "D:\\x\\c.png", out, sizeof(out)) == 0 && strcmp(out, "D:\\x\\c.png") == 0);
    CHECK(an_path_beside("a/list.txt", "\\x\\c.png", out, sizeof(out)) == 0 && strcmp(out, "\\x\\c.png") == 0);
#else
    CHECK(an_path_beside("a\\b", "c.png", out, sizeof(out)) == 0 && strcmp(out, "c.png") == 0); /* a name may hold that there */
#endif
    CHECK(an_path_beside("a/list.txt", "", out, sizeof(out)) == -1 && an_path_beside(NULL, "c", out, sizeof(out)) == -1);
    CHECK(an_path_beside("a/b/list.txt", "c.png", out, 10) == 0 && an_path_beside("a/b/list.txt", "c.png", out, 9) == -1);

    /* which file it is: by what is in it, not by its name */
    char one[64], two[64];
    put_text("tp/p1.png", "a");
    put_text("tp/p2.png", "a");
    CHECK(an_file_mark("tp/p1.png", one, sizeof(one), g_err, sizeof(g_err)) == 0 && strcmp(one, "af63dc4c8601ec8c-1") == 0);
    CHECK(an_file_mark("tp/p2.png", two, sizeof(two), g_err, sizeof(g_err)) == 0 && strcmp(one, two) == 0);
    put_text("tp/p2.png", "b");
    CHECK(an_file_mark("tp/p2.png", two, sizeof(two), g_err, sizeof(g_err)) == 0 && strcmp(one, two) != 0 && strcmp(two + 16, "-1") == 0);
    put_text("tp/p2.png", "foobar");
    CHECK(an_file_mark("tp/p2.png", two, sizeof(two), g_err, sizeof(g_err)) == 0 && strcmp(two, "85944171f73967e8-6") == 0);
    CHECK(an_file_mark("tp/big.bin", one, sizeof(one), g_err, sizeof(g_err)) == 0 && strcmp(one + 16, "-200001") == 0);
    big[70000] ^= 1; /* past the first piece that is read */
    put("tp/big.bin", big, sizeof(big));
    CHECK(an_file_mark("tp/big.bin", two, sizeof(two), g_err, sizeof(g_err)) == 0 && strcmp(one, two) != 0);
    CHECK(says(an_file_mark("tp/none.bin", two, sizeof(two), g_err, sizeof(g_err)), "is empty"));
    CHECK(says(an_file_mark("tp/missing.bin", two, sizeof(two), g_err, sizeof(g_err)), "cannot read"));
    CHECK(says(an_file_mark("tp/p1.png", two, 10, g_err, sizeof(g_err)), "no room"));
}

static void folders(void)
{
    char **names = NULL;
    an_picture_list l;
    static const char *const MAKE[] = {"tp/cats/a.png", "tp/cats/b.JPG",  "tp/cats/notes.txt",     "tp/cats/.hidden.png", "tp/dogs/c.gif",
                                       "tp/dogs/d.jpeg", "tp/dogs/e.bmp", "tp/caf\xC3\xA9/f.png", "tp/loose.png"};
    make_folder("tp/cats"), make_folder("tp/dogs"), make_folder("tp/caf\xC3\xA9");
    for (size_t i = 0; i < sizeof(MAKE) / sizeof(MAKE[0]); i++) put_text(MAKE[i], "PICx");

    /* in the order of the alphabet, whatever order the system has them in */
    int n = an_folder_list("tp", 1, &names, g_err, sizeof(g_err));
    CHECK(n == 3 && strcmp(names[0], "caf\xC3\xA9") == 0 && strcmp(names[1], "cats") == 0 && strcmp(names[2], "dogs") == 0);
    an_names_free(names, n);
    n = an_folder_list("tp/cats", 0, &names, g_err, sizeof(g_err));
    CHECK(n == 3 && strcmp(names[0], "a.png") == 0 && strcmp(names[1], "b.JPG") == 0 && strcmp(names[2], "notes.txt") == 0);
    an_names_free(names, n);
    n = an_folder_list("tp/cats/", 1, &names, g_err, sizeof(g_err)); /* with a stroke at its end, and nothing of that kind in it */
    CHECK(n == 0 && names == NULL);
    CHECK(says(an_folder_list("tp/nowhere", 0, &names, g_err, sizeof(g_err)), "tp/nowhere is no folder that can be opened") && names == NULL);
    CHECK(says(an_folder_list("tp/loose.png", 0, &names, g_err, sizeof(g_err)), "is no folder"));
    CHECK(says(an_folder_list("", 0, &names, g_err, sizeof(g_err)), "a folder is needed"));

    /* a folder for each kind */
    CHECK(an_picture_list_folder("tp", 1, &l, g_err, sizeof(g_err)) == 0);
    CHECK(l.n == 6 && l.kinds == 3 && l.left_out == 1);
    if (l.n == 6 && l.kinds == 3) {
        CHECK(strcmp(l.names[0], "caf\xC3\xA9") == 0 && strcmp(l.names[1], "cats") == 0 && strcmp(l.names[2], "dogs") == 0);
        CHECK(strcmp(l.file[0], "tp/caf\xC3\xA9/f.png") == 0 && l.kind[0] == 0 && l.line[0] == 0);
        CHECK(strcmp(l.file[1], "tp/cats/a.png") == 0 && strcmp(l.file[2], "tp/cats/b.JPG") == 0 && l.kind[1] == 1 && l.kind[2] == 1);
        CHECK(strcmp(l.file[3], "tp/dogs/c.gif") == 0 && strcmp(l.file[5], "tp/dogs/e.bmp") == 0 && l.kind[3] == 2 && l.kind[5] == 2);
    }
    an_picture_list_free(&l);
    CHECK(l.file == NULL && l.n == 0);
    /* where kinds need not be said, the pictures that lie in it are taken too: loose.png, and p1.png and p2.png from before */
    CHECK(an_picture_list_folder("tp", 0, &l, g_err, sizeof(g_err)) == 0 && l.n == 9 && l.kinds == 3 && l.left_out == 3);
    if (l.n == 9) CHECK(strcmp(l.file[6], "tp/loose.png") == 0 && l.kind[6] == -1 && strcmp(l.file[8], "tp/p2.png") == 0 && l.kind[8] == -1);
    an_picture_list_free(&l);
    make_folder("tp/flat");
    put_text("tp/flat/g.png", "PICg"), put_text("tp/flat/h.txt", "no picture");
    CHECK(an_picture_list_folder("tp/flat", 0, &l, g_err, sizeof(g_err)) == 0 && l.n == 1 && l.kinds == 0 && l.left_out == 1 && l.kind[0] == -1);
    an_picture_list_free(&l);
    CHECK(says(an_picture_list_folder("tp/flat", 1, &l, g_err, sizeof(g_err)), "tp/flat has no folders: it takes one for each kind") && l.n == 0);
    make_folder("tp/bare");
    CHECK(says(an_picture_list_folder("tp/bare", 0, &l, g_err, sizeof(g_err)), "tp/bare holds no pictures"));
    drop_folder("tp/bare");
    /* a kind without a picture is a mistake, not a kind */
    make_folder("tp/empty");
    put_text("tp/empty/x.txt", "nothing");
    CHECK(says(an_picture_list_folder("tp", 1, &l, g_err, sizeof(g_err)), "the folder tp/empty holds no pictures (files that end in .jpg") && l.n == 0);
    an_remove("tp/empty/x.txt");
    drop_folder("tp/empty");
    CHECK(says(an_picture_list_folder("tp/nowhere", 1, &l, g_err, sizeof(g_err)), "is no folder that can be opened"));
}

static int list_refused(const char *text, int kinds_needed, const char *why)
{
    an_picture_list l;
    put_text("tp/list.txt", text);
    int rc = an_picture_list_read("tp/list.txt", kinds_needed, &l, g_err, sizeof(g_err));
    int ok = l.n == 0 && l.file == NULL;
    if (rc == 0) an_picture_list_free(&l);
    return says(rc, why) && ok;
}

static void lists(void)
{
    an_picture_list l;
    put_text("tp/list.txt", "\xEF\xBB\xBF{\"picture\": \"cats/a.png\", \"kind\": \"cat\"}\r\n"
                            "\n"
                            "  {\"kind\": \"dog \\u00e9\", \"picture\": \"dogs/c.gif\"}\n"
                            "{\"picture\": \"" ROOT "/far/x.png\", \"kind\": \"cat\"}");
    CHECK(an_picture_list_read("tp/list.txt", 1, &l, g_err, sizeof(g_err)) == 0);
    CHECK(l.n == 3 && l.kinds == 2 && l.left_out == 0);
    if (l.n == 3 && l.kinds == 2) {
        CHECK(strcmp(l.names[0], "cat") == 0 && strcmp(l.names[1], "dog \xC3\xA9") == 0);
        CHECK(strcmp(l.file[0], "tp/cats/a.png") == 0 && strcmp(l.file[1], "tp/dogs/c.gif") == 0 && strcmp(l.file[2], ROOT "/far/x.png") == 0);
        CHECK(l.kind[0] == 0 && l.kind[1] == 1 && l.kind[2] == 0 && l.line[0] == 1 && l.line[1] == 3 && l.line[2] == 4);
    }
    an_picture_list_free(&l);
    /* to be told, the kind need not be said */
    put_text("tp/list.txt", "{\"picture\": \"a.png\"}\n{\"picture\": \"b.png\", \"kind\": \"cat\"}\n");
    CHECK(an_picture_list_read("tp/list.txt", 0, &l, g_err, sizeof(g_err)) == 0 && l.n == 2 && l.kinds == 1 && l.kind[0] == -1 && l.kind[1] == 0);
    an_picture_list_free(&l);

    /* what is not understood is refused, and the line is named */
    CHECK(list_refused("{\"picture\": \"a.png\"}\n", 1, "tp/list.txt: line 1: a line has to be {\"picture\": \"FILE\", \"kind\": \"NAME\"}"));
    CHECK(list_refused("{\"picture\": \"a.png\", \"kind\": \"c\"}\n\n{\"kind\": \"c\"}\n", 1, "line 3: a line has to be"));
    CHECK(list_refused("{\"kind\": \"c\"}\n", 0, "line 1: a line has to be {\"picture\": \"FILE\"}, and may say \"kind\""));
    CHECK(list_refused("{\"picture\": \"\", \"kind\": \"c\"}", 1, "a line has to be"));
    CHECK(list_refused("{\"picture\": 5, \"kind\": \"c\"}", 1, "a line has to be"));
    CHECK(list_refused("{\"picture\": \"a.png\", \"kind\": 5}", 0, "a line has to be"));
    CHECK(list_refused("[\"a.png\", \"c\"]", 1, "a line has to be"));
    CHECK(list_refused("a.png\tcat", 1, "line 1: "));
    CHECK(list_refused("{\"picture\": \"a.png\", \"kind\": \"\"}", 1, "the name of a kind has 1 to 99 bytes"));
    CHECK(list_refused("{\"picture\": \"a.png\", \"kind\": \"a\\nb\"}", 1, "something in it that is not a letter"));
    CHECK(list_refused("{\"picture\": \"a.png\", \"kind\": \"c\", \"kinds\": \"d\"}", 1, "\"kinds\" is not known here; known are picture kind"));
    CHECK(list_refused("{\"picture\": \"a.png\", \"kind\": \"c\", \"picture\": \"b.png\"}", 1, "\"picture\" is there twice"));
    CHECK(list_refused("\n  \n", 1, "tp/list.txt names no pictures"));
    CHECK(list_refused("{\"picture\": \"a.png\", \"kind\": \"caf\xE9\"}", 1, "is not a text in UTF-8"));
    put("tp/list.txt", "{\"picture\": \"a\0.png\", \"kind\": \"c\"}", 35);
    CHECK(says(an_picture_list_read("tp/list.txt", 1, &l, g_err, sizeof(g_err)), "is not a text in UTF-8"));
    CHECK(says(an_picture_list_read("tp/missing.txt", 1, &l, g_err, sizeof(g_err)), "cannot read tp/missing.txt"));
    /* a name of 99 bytes is one, and 100 are too many; a hundred kinds are fine, and one more is not */
    static char text[30000], name[101];
    memset(name, 'k', 100);
    for (int len = 99; len <= 100; len++) {
        snprintf(text, sizeof(text), "{\"picture\": \"a.png\", \"kind\": \"%.*s\"}", len, name);
        put_text("tp/list.txt", text);
        int rc = an_picture_list_read("tp/list.txt", 1, &l, g_err, sizeof(g_err));
        if (len == 99) CHECK(rc == 0 && l.kinds == 1 && strlen(l.names[0]) == 99);
        else CHECK(says(rc, "the name of a kind has 1 to 99 bytes"));
        if (rc == 0) an_picture_list_free(&l);
    }
    for (int kinds = 100; kinds <= 101; kinds++) {
        int at = 0;
        for (int k = 0; k < kinds; k++) at += snprintf(text + at, sizeof(text) - (size_t)at, "{\"picture\": \"a.png\", \"kind\": \"k%d\"}\n", k);
        put_text("tp/list.txt", text);
        int rc = an_picture_list_read("tp/list.txt", 1, &l, g_err, sizeof(g_err));
        if (kinds == 100) CHECK(rc == 0 && l.kinds == 100 && l.n == 100 && l.kind[99] == 99 && strcmp(l.names[99], "k99") == 0);
        else CHECK(says(rc, "line 101: there are more than 100 kinds"));
        if (rc == 0) an_picture_list_free(&l);
    }
}

/* What the stand-in's eyes make of a byte, in column c: see fake_llama.c. */
static float fake_number(unsigned char b, int c) { return c == 0 ? (float)b / 16.0f : (float)((b * (c + 3)) % 23 - 11) / 8.0f; }

static int g_looked, g_looked_last;
static void looked(void *user, int pictures)
{
    g_looked++;
    g_looked_last = pictures;
    CHECK(user == &g_looked);
}

static void rows(const char *lib)
{
    char err[900] = "";
    an_llama_opts o;
    memset(&o, 0, sizeof(o));
    o.library = lib, o.gguf = "tp/model.gguf";
    put_text("tp/model.gguf", "GGUF....");
    put_text("tp/eyes.mm", "p");
    put_text("tp/p1.png", "PICac");
    put_text("tp/p2.png", "PICxyz");
    put_text("tp/bad.png", "hello");
    an_llama_model *words = an_llama_open_sizes(&o, err, sizeof(err));
    an_llama_eyes *eyes = words ? an_llama_eyes_open(words, "tp/eyes.mm", 2, err, sizeof(err)) : NULL;
    if (!eyes) fprintf(stderr, "%s\n", err);
    CHECK(words && eyes);
    if (!eyes) {
        an_llama_close(words);
        return;
    }
    /* one row for a whole picture: the mean of its rows */
    float row[8];
    CHECK(an_llama_eyes_width(eyes) == 8 && an_picture_row(eyes, "tp/p1.png", row, g_err, sizeof(g_err)) == 0);
    for (int c = 0; c < 8; c++) CHECK(fabs(row[c] - (fake_number('a', c) + fake_number('c', c)) / 2) < 1e-6);
    CHECK(row[0] == 'b' / 16.0f);
    CHECK(an_picture_row(eyes, "tp/p2.png", row, g_err, sizeof(g_err)) == 0 && row[0] == 'y' / 16.0f);
    CHECK(says(an_picture_row(eyes, "tp/bad.png", row, g_err, sizeof(g_err)), "tp/bad.png: it is not a picture this llama.cpp can read"));
    CHECK(says(an_picture_row(eyes, "tp/gone.png", row, g_err, sizeof(g_err)), "cannot read tp/gone.png"));
    CHECK(says(an_picture_row(eyes, "tp/none.bin", row, g_err, sizeof(g_err)), "tp/none.bin is empty"));
    CHECK(says(an_picture_row(NULL, "tp/p1.png", row, g_err, sizeof(g_err)), "are needed"));
    CHECK(an_picture_row(eyes, "tp/p1.png", NULL, g_err, sizeof(g_err)) == -1);

    /* the pictures of a file of questions and answers, which is in tp */
    an_album *a = an_album_new(words, eyes, "tp/pairs.txt", looked, &g_looked);
    an_turn turns[2] = {{"user", "what?"}, {"assistant", "that"}};
    int32_t plain[100], tok[100], tok2[100];
    int8_t learn[100];
    int n_rows = -1;
    CHECK(a && an_album_width(a) == 8 && an_album_pictures(a) == 0 && an_album_rows(a, &n_rows) == NULL && n_rows == 0);
    if (a) {
        /* no picture: as the model's own */
        int n0 = an_llama_chat(words, turns, 2, plain, NULL, 100, err, sizeof(err));
        int n = an_album_chat(a, turns, 2, NULL, tok, learn, 100, g_err, sizeof(g_err));
        CHECK(n0 > 0 && n == n0 && memcmp(tok, plain, (size_t)n * sizeof(int32_t)) == 0 && g_looked == 0);
        /* the second picture's rows come after the first's */
        n = an_album_chat(a, turns, 2, "p1.png", tok, learn, 100, g_err, sizeof(g_err));
        int n2 = an_album_chat(a, turns, 2, "p2.png", tok2, learn, 100, g_err, sizeof(g_err)), at = 0, at2 = 0;
        while (at < n && tok[at] != '[') at++;
        while (at2 < n2 && tok2[at2] != '[') at2++;
        CHECK(n == n0 + 4 && n2 == n0 + 5 && at + 3 < n && at2 + 4 < n2 && g_looked == 2 && g_looked_last == 2);
        if (n == n0 + 4 && n2 == n0 + 5) {
            CHECK(tok[at + 1] == 257 && tok[at + 2] == 258 && tok[at + 3] == ']' && learn[at2 + 1] == 0);
            CHECK(tok2[at2 + 1] == 259 && tok2[at2 + 2] == 260 && tok2[at2 + 3] == 261 && tok2[at2 + 4] == ']');
        }
        const float *table = an_album_rows(a, &n_rows);
        CHECK(table && n_rows == 5 && an_album_pictures(a) == 2);
        static const char BYTES[] = "acxyz";
        for (int r = 0; table && r < 5; r++)
            for (int c = 0; c < 8; c++) CHECK(table[r * 8 + c] == fake_number((unsigned char)BYTES[r], c));
        /* named again, it is not looked at again; nor under the name it has from where the file is */
        n = an_album_chat(a, turns, 2, "p1.png", tok2, learn, 100, g_err, sizeof(g_err));
        CHECK(n == n0 + 4 && memcmp(tok, tok2, (size_t)n * sizeof(int32_t)) == 0 && g_looked == 2 && an_album_pictures(a) == 2);
        (void)an_album_rows(a, &n_rows);
        CHECK(n_rows == 5);
        /* for another model with the same tokens, the same */
        an_llama_model *other = an_llama_open_words(&o, err, sizeof(err));
        CHECK(other && an_album_tokens(a, other, turns, 2, "p1.png", tok2, learn, 100, g_err, sizeof(g_err)) == n &&
              memcmp(tok, tok2, (size_t)n * sizeof(int32_t)) == 0);
        an_llama_close(other);
        /* what cannot be looked at is said with its name, and leaves nothing behind */
        CHECK(says(an_album_chat(a, turns, 2, "bad.png", tok, learn, 100, g_err, sizeof(g_err)) > 0 ? 0 : 1, "tp/bad.png: it is not a picture"));
        CHECK(says(an_album_chat(a, turns, 2, "gone.png", tok, learn, 100, g_err, sizeof(g_err)) > 0 ? 0 : 1, "cannot read tp/gone.png"));
        CHECK(says(an_album_chat(a, turns, 2, "p2.png", tok, learn, n0 + 4, g_err, sizeof(g_err)) > 0 ? 0 : 1, "does not fit"));
        CHECK(an_album_pictures(a) == 2 && g_looked == 2);
        CHECK(says(an_album_tokens(a, NULL, turns, 2, NULL, tok, learn, 100, g_err, sizeof(g_err)) > 0 ? 0 : 1, "a model is needed"));
        /* once the looking is over, what was seen stays, and nothing new is taken */
        an_album_done_looking(a);
        CHECK(an_album_chat(a, turns, 2, "p2.png", tok, learn, 100, g_err, sizeof(g_err)) == n0 + 5 && an_album_width(a) == 8);
        put_text("tp/bad.png", "PICq");
        CHECK(says(an_album_chat(a, turns, 2, "bad.png", tok, learn, 100, g_err, sizeof(g_err)) > 0 ? 0 : 1, "tp/bad.png was not looked at when"));
    }
    an_album_free(a);
    /* without eyes, text only */
    a = an_album_new(words, NULL, "tp/pairs.txt", NULL, NULL);
    CHECK(a && an_album_width(a) == 0 && an_album_chat(a, turns, 2, NULL, tok, learn, 100, g_err, sizeof(g_err)) > 0);
    CHECK(a && says(an_album_chat(a, turns, 2, "p1.png", tok, learn, 100, g_err, sizeof(g_err)) > 0 ? 0 : 1, "it names a picture, which takes the part"));
    an_album_free(a);
    an_llama_eyes_close(eyes);
    /* a model that reads a picture all at once is run by llama.cpp, and not trained here */
    put_text("tp/eyes.mm", "a");
    eyes = an_llama_eyes_open(words, "tp/eyes.mm", 2, err, sizeof(err));
    a = eyes ? an_album_new(words, eyes, "", NULL, NULL) : NULL;
    CHECK(a && says(an_album_chat(a, turns, 2, "tp/p1.png", tok, learn, 100, g_err, sizeof(g_err)) > 0 ? 0 : 1, "tp/p1.png: this model reads a picture all at once"));
    CHECK(a && an_album_pictures(a) == 0);
    CHECK(eyes && an_picture_row(eyes, "tp/p1.png", row, g_err, sizeof(g_err)) == 0 && row[0] == 'b' / 16.0f); /* to sort, it does not matter */
    an_album_free(a);
    an_llama_eyes_close(eyes);
    an_llama_close(words);
    CHECK(an_album_new(NULL, NULL, "x", NULL, NULL) == NULL && an_album_new((an_llama_model *)&o, NULL, NULL, NULL, NULL) == NULL);
    an_album_free(NULL), an_album_done_looking(NULL);
    CHECK(an_album_pictures(NULL) == 0 && an_album_width(NULL) == 0 && an_album_rows(NULL, &n_rows) == NULL && n_rows == 0);
}

static void test_fit(void)
{
    CHECK(an_eyes_fit("00ab-12 eyes.mm", "00ab-12 eyes.mm", 8, 8));
    CHECK(an_eyes_fit("00ab-12 eyes.mm", "00ab-12 renamed.mm", 8, 8)); /* the same file under another name */
    CHECK(an_eyes_fit("00ab-12", "00ab-12 eyes.mm", 8, 8));
    CHECK(!an_eyes_fit("00ab-13 eyes.mm", "00ab-12 eyes.mm", 8, 8));  /* another file under the same name */
    CHECK(!an_eyes_fit("00ab-123 eyes.mm", "00ab-12 eyes.mm", 8, 8)); /* a mark that only begins alike */
    CHECK(!an_eyes_fit("00ab-1 eyes.mm", "00ab-12 eyes.mm", 8, 8));
    CHECK(!an_eyes_fit("00ab-12 eyes.mm", "00ab-12 eyes.mm", 8, 32)); /* rows of another width */
    CHECK(!an_eyes_fit("00ab-12 eyes.mm", "00ab-12 eyes.mm", 32, 8));
    CHECK(!an_eyes_fit("00ab-12 eyes.mm", "00ab-12 eyes.mm", 0, 0));
    CHECK(!an_eyes_fit("", "00ab-12 eyes.mm", 8, 8) && !an_eyes_fit("made up", "00ab-12 eyes.mm", 8, 8));
    CHECK(!an_eyes_fit("", "", 8, 8) && !an_eyes_fit(" x", " x", 8, 8)); /* no mark at all fits nothing */
    CHECK(!an_eyes_fit(NULL, "00ab-12 eyes.mm", 8, 8) && !an_eyes_fit("00ab-12", NULL, 8, 8));
}

int main(int argc, char **argv)
{
    test_fit();
    if (argc < 2) {
        fprintf(stderr, "usage: test_pictures LIBRARY\n");
        return 2;
    }
    clean();
    make_folder("tp");
    files();
    folders();
    lists();
    rows(argv[1]);
    clean();
    return t_report("pictures");
}
