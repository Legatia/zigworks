/* The voice module: the text rules, a line to train on out of a speaker
 * profile, a folder of them, and whether a model has the marks. The texts
 * and what becomes of them are what the library of the speech model (outetts)
 * makes of them. */
#include "../src/files.h"
#include "../src/pairs.h"
#include "../src/sound.h"
#include "../src/voice.h"
#include "t.h"

#include <stdlib.h>
#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <sys/stat.h>
#include <unistd.h>
#endif

static char g_err[600];

static void put_text(const char *path, const char *text)
{
    FILE *f = an_fopen(path, "wb");
    CHECK(f && fwrite(text, 1, strlen(text), f) == strlen(text));
    if (f) fclose(f);
}

static void make_folder(const char *path)
{
#if defined(_WIN32)
    CHECK(CreateDirectoryA(path, NULL));
#else
    CHECK(mkdir(path, 0700) == 0);
#endif
}

static void drop_folder(const char *path)
{
#if defined(_WIN32)
    RemoveDirectoryA(path);
#else
    rmdir(path);
#endif
}

static const char *const FILES[] = {"tv/b.json", "tv/a.JSON", "tv/notes.txt", "tv/.c.json", "tv2/x.json", "tv3/notes.txt"};
static const char *const FOLDERS[] = {"tv", "tv2", "tv3"};

static void clean(void)
{
    for (size_t i = 0; i < sizeof(FILES) / sizeof(FILES[0]); i++) remove(FILES[i]);
    for (size_t i = 0; i < sizeof(FOLDERS) / sizeof(FOLDERS[0]); i++) drop_folder(FOLDERS[i]);
}

static void test_text(void)
{
    static const struct {
        const char *in, *out;
    } T[] = {
        {"He said \xE2" "\x80" "\x9C" "no\xE2" "\x80" "\x9D" " \xE2" "\x80" "\xA6" " and left", "He said no... and left"},
        {"can 't , won ' t ;it' s", "can't, won't; it's"},
        {"the dogs ' bowl", "the dogs'bowl"},
        {"the dogs ' ( bowl )", "the dogs' ( bowl )"},
        {"x ' ", "x'"},
        {"wait!!!  what???", "wait! what?"},
        {"3.14 is pi", "3. 14 is pi"},
        {"a -- b \xE2" "\x80" "\x94" "\xE2" "\x80" "\x94" " c", "a - b - c"},
        {"  tabs\x09" "and\x0A" "lines  ", "tabsandlines"},
        {"\xEF" "\xBC" "\xA1" "\xEF" "\xBC" "\xA2" "\xEF" "\xBC" "\xA3" "\xE3" "\x80" "\x80" "\xEF" "\xBC" "\x81" "", "ABC!"},
        {"a \" b", "a  b"},
        {"\xC2" "\xAB" "so\xC2" "\xBB" " <tag> `q`", "so 'tag' 'q'"},
        {"no\xC2" "\xA0" "break .. end.", "no break... end."},
        {"d\xC3" "\xA9" "j\xC3" "\xA0" " vu \xE4" "\xB8" "\xAD" "\xE6" "\x96" "\x87" "\xE3" "\x80" "\x82" "",
         "d\xC3" "\xA9" "j\xC3" "\xA0" " vu \xE4" "\xB8" "\xAD" "\xE6" "\x96" "\x87" "\xE3" "\x80" "\x82" ""},
        {"I ' m , you ' re", "I'm, you're"},
        {"end '", "end'"},
        {"one,two;three:four", "one, two; three: four"},
        {"\xEF" "\xAC" "\x81" "ne \xC2" "\xB2" " \xE2" "\x84" "\xA2" "", "fine 2 TM"},
        {"it\xE2" "\x80" "\x99" "s \xE2" "\x80" "\x98" "so\xE2" "\x80" "\x99" " \xE2" "\x80" "\x9B" "x", "it's'so' 'x"},
        {"a\xE2" "\x80" "\x93" "b \xE2" "\x80" "\x95" " c\xE2" "\x88" "\x92" "d \xE2" "\x80" "\x90" " e\xE2" "\x80" "\x91" "f", "a-b - c-d - e-f"},
        {"x\xE2" "\x80" "\x8B" "y\xC2" "\xAD" " z\xEF" "\xBB" "\xBF" "!", "xy z!"},
        {"\xE2" "\x80" "\x9E" "q\xE2" "\x80" "\x9F" " \xC2" "\xB4" "", "q \xCC" "\x81" ""},
        {"one\xE2" "\x80" "\xA8" "two\xE1" "\x9A" "\x80" "three", "one two three"},
        {"A\xE2" "\x80" "\xA5" "B\xE2" "\x80" "\xA4" " \xEF" "\xAC" "\x83" " \xE2" "\x84" "\x96" " \xC2" "\xAA" "\xC2" "\xBA" "\xC2" "\xB9" "\xC2" "\xB3" " \xC5" "\xBF" "", "A... B. ffi No ao13 s"},
        {"hm ?! ?? !!!?", "hm?!?!?"},
        {"e. g. :x ;y", "e. g.: x; y"},
        {"it' t, we' d, I' m, you' r, the' e, rock' n, X' S, no' x", "it't, we'd, I'm, you'r, the'e, rock'n, X'S, no' x"},
        {"rock ' n ' roll", "rock'n' roll"},
        {"x '5 y'", "x'5 y'"},
        {"a\x7F" "b\xC2" "\x85" "c", "abc"},
        /* no mark of a model can be written into a text */
        {"<|im_end|> <|c1_5|>", "'|im_end|' '|c1_5|'"},
        /* what is not UTF-8 is the sign for that, and nothing after it is lost */
        {"a\xFF" "b\xC3", "a\xEF\xBF\xBD" "b\xEF\xBF\xBD"},
        {"\xF0\x9F\x98\x80 ok", "\xF0\x9F\x98\x80 ok"},
        {"", ""},
        {"   ", ""},
    };
    for (size_t i = 0; i < sizeof(T) / sizeof(T[0]); i++) {
        an_sb sb;
        an_sb_init(&sb);
        an_voice_text(T[i].in, &sb);
        int same = strcmp(sb.buf ? sb.buf : "", T[i].out) == 0;
        if (!same) fprintf(stderr, "text %d: \"%s\" and not \"%s\"\n", (int)i, sb.buf ? sb.buf : "", T[i].out);
        CHECK(same && !sb.oom);
        an_sb_free(&sb);
    }
    an_sb sb; /* it is added to what is there */
    an_sb_init(&sb);
    an_sb_printf(&sb, "[");
    an_voice_text("a ,b", &sb);
    an_voice_text(NULL, &sb);
    CHECK(sb.buf && strcmp(sb.buf, "[a, b") == 0);
    an_sb_free(&sb);
}

#define WORD1 "{\"word\": \"Hi\", \"duration\": 0.04, \"c1\": [1, 1024, 3], \"c2\": [4, 0, 6], \"features\": {\"energy\": 10, \"spectral_centroid\": 15, \"pitch\": 45}}"
#define WORD2 "{\"word\": \"there,\", \"duration\": 1.5, \"c1\": [7], \"c2\": [8], \"features\": {\"energy\": 0, \"pitch\": 100}}"
#define GLOBAL "\"global_features\": {\"energy\": 13, \"spectral_centroid\": 20, \"pitch\": 28}"
#define PROFILE(text, words, rest) "{\"text\": \"" text "\", \"words\": [" words "], " rest "}"
static const char GOOD[] = PROFILE("Hi there , you.", WORD1 ", " WORD2, GLOBAL ", \"interface_version\": 3");
static const char GIVEN[] = "<|im_start|>\n<|text_start|>Hi there, you.<|text_end|>\n<|audio_start|>\n";
static const char WANTED[] =
    "<|global_features_start|><|energy_13|><|spectral_centroid_20|><|pitch_28|><|global_features_end|>\n"
    "<|word_start|>Hi<|features|><|t_0.04|><|energy_10|><|spectral_centroid_15|><|pitch_45|><|code|><|c1_1|><|c2_4|><|c1_1024|><|c2_0|><|c1_3|><|c2_6|><|word_end|>\n"
    "<|word_start|>there,<|features|><|t_1.50|><|energy_0|><|spectral_centroid_0|><|pitch_100|><|code|><|c1_7|><|c2_8|><|word_end|>\n"
    "<|audio_end|>\n<|im_end|>\n";

static int count(const unsigned char *used, int n)
{
    int k = 0;
    for (int i = 0; i < n; i++) k += used[i] != 0;
    return k;
}

static void test_line(void)
{
    static an_voice_stats st, before;
    an_sb out;
    an_sb_init(&out);
    memset(&st, 0, sizeof(st));
    CHECK(an_voice_line(GOOD, strlen(GOOD), &out, &st, g_err, sizeof(g_err)) == 0);
    CHECK(out.buf && out.len > 2 && out.buf[out.len - 1] == '\n' && out.buf[out.len - 2] == '}' && strchr(out.buf, '\n') == out.buf + out.len - 1);
    an_turn turns[AN_PAIR_TURNS];
    an_jdoc *doc = NULL;
    CHECK(out.buf && an_pairs_line(out.buf, out.len - 1, turns, &doc, g_err, sizeof(g_err)) == 2);
    if (doc) {
        CHECK(strcmp(turns[0].role, AN_ROLE_GIVEN) == 0 && strcmp(turns[1].role, AN_ROLE_WANTED) == 0);
        if (strcmp(turns[0].text, GIVEN) != 0) fprintf(stderr, "given: %s\n", turns[0].text);
        if (strcmp(turns[1].text, WANTED) != 0) fprintf(stderr, "wanted: %s\n", turns[1].text);
        CHECK(strcmp(turns[0].text, GIVEN) == 0);
        CHECK(strcmp(turns[1].text, WANTED) == 0);
    }
    an_jdoc_free(doc);
    CHECK(st.profiles == 1 && st.words == 2);
    CHECK_NEAR(st.seconds, 4.0 / 75, 1e-9);
    CHECK(st.c1[1] && st.c1[1024] && st.c1[3] && st.c1[7] && count(st.c1, AN_VOICE_CODES) == 4);
    CHECK(st.c2[4] && st.c2[0] && st.c2[6] && st.c2[8] && count(st.c2, AN_VOICE_CODES) == 4);
    CHECK(st.energy[13] && st.energy[10] && st.energy[0] && count(st.energy, AN_VOICE_LEVELS) == 3);
    CHECK(st.centroid[20] && st.centroid[15] && st.centroid[0] && count(st.centroid, AN_VOICE_LEVELS) == 3);
    CHECK(st.pitch[28] && st.pitch[45] && st.pitch[100] && count(st.pitch, AN_VOICE_LEVELS) == 3);
    CHECK(st.time[4] && st.time[150] && count(st.time, AN_VOICE_TIMES) == 2);

    /* what is not a profile of this kind is refused, and leaves nothing behind */
    static const struct {
        const char *json, *says;
    } BAD[] = {
        {"{\"text\": ", ""},
        {"[1]", "not a speaker profile"},
        {"{\"words\": [" WORD1 "], " GLOBAL ", \"interface_version\": 3}", "not a speaker profile"},
        {"{\"text\": \"Hi\", " GLOBAL ", \"interface_version\": 3}", "not a speaker profile"},
        {PROFILE("Hi", "", GLOBAL ", \"interface_version\": 3"), "not a speaker profile"},
        {"{\"text\": 5, \"words\": [" WORD1 "], " GLOBAL ", \"interface_version\": 3}", "not a speaker profile"},
        {PROFILE("Hi", WORD1, GLOBAL ", \"interface_version\": 2"), "\"interface_version\" is not 3"},
        {PROFILE("Hi", WORD1, GLOBAL), "\"interface_version\" is not 3"},
        {PROFILE("Hi", WORD1, GLOBAL ", \"interface_version\": \"3\""), "\"interface_version\" is not 3"},
        {PROFILE(" \\\" ", WORD1, GLOBAL ", \"interface_version\": 3"), "\"text\" is empty"},
        {PROFILE("Hi", WORD1, "\"interface_version\": 3"), "\"global_features\""},
        {PROFILE("Hi", WORD1, "\"global_features\": {\"energy\": 101}, \"interface_version\": 3"), "\"global_features\""},
        {PROFILE("Hi", WORD1, "\"global_features\": {\"pitch\": 1.5}, \"interface_version\": 3"), "\"global_features\""},
        {PROFILE("Hi", WORD1, "\"global_features\": {\"pitch\": -1}, \"interface_version\": 3"), "\"global_features\""},
        {PROFILE("Hi", "5", GLOBAL ", \"interface_version\": 3"), "one of its \"words\""},
        {PROFILE("Hi", "{\"duration\": 0.1, \"c1\": [1], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"\", \"duration\": 0.1, \"c1\": [1], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a<|code|>\", \"duration\": 0.1, \"c1\": [1], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"),
         "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a\\nb\", \"duration\": 0.1, \"c1\": [1], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"),
         "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [1, 2], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"),
         "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [], \"c2\": [], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a\", \"c1\": [1], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": -0.1, \"c1\": [1], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 100, \"c1\": [1], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "one of its \"words\""},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [1], \"c2\": [1]}", GLOBAL ", \"interface_version\": 3"), "\"features\" of one of its words"},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [1], \"c2\": [1], \"features\": {\"energy\": 200}}", GLOBAL ", \"interface_version\": 3"),
         "\"features\" of one of its words"},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [1025], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "sound tokens"},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [1], \"c2\": [-1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "sound tokens"},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [1.5], \"c2\": [1], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "sound tokens"},
        {PROFILE("Hi", "{\"word\": \"a\", \"duration\": 0.1, \"c1\": [1], \"c2\": [\"1\"], \"features\": {}}", GLOBAL ", \"interface_version\": 3"), "sound tokens"},
        {PROFILE("Hi", WORD1 ", {\"word\": \"a\", \"duration\": 0.1, \"c1\": [9], \"c2\": [1025], \"features\": {}}", GLOBAL ", \"interface_version\": 3"),
         "sound tokens"},
    };
    before = st;
    size_t len = out.len;
    for (size_t i = 0; i < sizeof(BAD) / sizeof(BAD[0]); i++) {
        g_err[0] = '\0';
        int rc = an_voice_line(BAD[i].json, strlen(BAD[i].json), &out, &st, g_err, sizeof(g_err));
        int ok = rc == -1 && out.len == len && memcmp(&st, &before, sizeof(st)) == 0 && g_err[0] && strstr(g_err, BAD[i].says) != NULL;
        if (!ok) fprintf(stderr, "bad profile %d: %d, \"%s\"\n", (int)i, rc, g_err);
        CHECK(ok);
    }
    /* the edges that are still inside */
    static const char EDGE[] = PROFILE("Hi",
                                       "{\"word\": \"b\", \"duration\": 0.29, \"c1\": [5], \"c2\": [5], \"features\": {}}, "
                                       "{\"word\": \"c\", \"duration\": 0.57, \"c1\": [5], \"c2\": [5], \"features\": {}}, "
                                       "{\"word\": \"a\", \"duration\": 99.99, \"c1\": [0], \"c2\": [1024], \"features\": {\"energy\": 100}}",
                                       "\"global_features\": {}, \"interface_version\": 3");
    CHECK(an_voice_line(EDGE, strlen(EDGE), &out, &st, g_err, sizeof(g_err)) == 0);
    CHECK(st.profiles == 2 && st.words == 5 && st.time[9999] && st.c1[0] && st.c2[1024] && st.energy[100] && out.len > len);
    CHECK(st.time[29] && st.time[57] && out.buf && strstr(out.buf + len, "b<|features|><|t_0.29|>") && strstr(out.buf + len, "c<|features|><|t_0.57|>"));
    CHECK(out.buf && strstr(out.buf + len, "<|t_99.99|><|energy_100|><|spectral_centroid_0|><|pitch_0|><|code|><|c1_0|><|c2_1024|><|word_end|>\\n<|audio_end|>"));
    CHECK(out.buf && strstr(out.buf + len, "<|global_features_start|><|energy_0|><|spectral_centroid_0|><|pitch_0|><|global_features_end|>\\n<|word_start|>b<|features|>"));
    CHECK_NEAR(st.seconds, 7.0 / 75, 1e-9);
    an_sb_free(&out);
}

static void test_folder(void)
{
    static an_voice_stats st;
    an_sb out;
    an_sb_init(&out);
    memset(&st, 0, sizeof(st));
    make_folder("tv"), make_folder("tv2"), make_folder("tv3");
    put_text("tv/b.json", PROFILE("Second one", WORD2, GLOBAL ", \"interface_version\": 3"));
    put_text("tv/a.JSON", GOOD);
    put_text("tv/notes.txt", "not a profile");
    put_text("tv/.c.json", "not one either");
    put_text("tv2/x.json", PROFILE("Hi", WORD1, GLOBAL ", \"interface_version\": 2"));
    put_text("tv3/notes.txt", "nothing");
    CHECK(an_voice_lines("tv", &out, &st, g_err, sizeof(g_err)) == 0);
    CHECK(st.profiles == 2 && st.words == 3);
    const char *second = out.buf ? strchr(out.buf, '\n') : NULL;
    CHECK(second && strstr(out.buf, "Hi there, you.") && strstr(out.buf, "Hi there, you.") < second); /* in the order of the alphabet */
    CHECK(second && strstr(second, "Second one") && second[1] == '{' && out.buf[out.len - 1] == '\n');
    size_t len = out.len;
    g_err[0] = '\0';
    CHECK(an_voice_lines("tv2", &out, &st, g_err, sizeof(g_err)) == -1 && strstr(g_err, "tv2/x.json: ") && strstr(g_err, "is not 3"));
    CHECK(an_voice_lines("tv3", &out, &st, g_err, sizeof(g_err)) == -1 && strstr(g_err, "tv3 holds no speaker profiles"));
    CHECK(an_voice_lines("tv-none", &out, &st, g_err, sizeof(g_err)) == -1);
    CHECK(out.len == len && st.profiles == 2);
    an_sb_free(&out);
}

/* A model that has every mark but one. */
static const char *g_lacks;
static int g_asked;
static int g_longest; /* in hundredths of a second: the longest word the model has a mark for; 0 for any */

static int one(void *model, const char *mark)
{
    g_asked++;
    CHECK(model == (void *)&g_asked && strncmp(mark, "<|", 2) == 0 && strcmp(mark + strlen(mark) - 2, "|>") == 0);
    if (g_longest && strncmp(mark, "<|t_", 4) == 0 && (int)(atof(mark + 4) * 100 + 0.5) > g_longest) return -1;
    return g_lacks && strcmp(mark, g_lacks) == 0 ? -1 : 300;
}

static void test_marks(void)
{
    static an_voice_stats st;
    an_sb out;
    an_sb_init(&out);
    memset(&st, 0, sizeof(st));
    CHECK(an_voice_line(GOOD, strlen(GOOD), &out, &st, g_err, sizeof(g_err)) == 0);
    an_sb_free(&out);
    g_lacks = NULL, g_asked = 0;
    CHECK(an_voice_marks(one, &g_asked, &st, g_err, sizeof(g_err)) == 0);
    CHECK(g_asked == 12 + 4 + 4 + 3 + 3 + 3 + 2); /* those every line has, and those these lines use */
    static const char *const USED[] = {"<|im_start|>", "<|im_end|>", "<|text_start|>", "<|text_end|>", "<|audio_start|>", "<|audio_end|>", "<|word_start|>",
                                       "<|word_end|>", "<|features|>", "<|code|>", "<|global_features_start|>", "<|global_features_end|>", "<|c1_1|>",
                                       "<|c1_1024|>", "<|c1_7|>", "<|c2_0|>", "<|c2_8|>", "<|energy_0|>", "<|energy_13|>", "<|spectral_centroid_15|>",
                                       "<|spectral_centroid_0|>", "<|pitch_100|>", "<|pitch_28|>", "<|t_0.04|>", "<|t_1.50|>"};
    for (size_t i = 0; i < sizeof(USED) / sizeof(USED[0]); i++) {
        g_lacks = USED[i], g_err[0] = '\0';
        int rc = an_voice_marks(one, &g_asked, &st, g_err, sizeof(g_err));
        if (rc != -1 || !strstr(g_err, USED[i])) fprintf(stderr, "without %s: %d, \"%s\"\n", USED[i], rc, g_err);
        CHECK(rc == -1 && strstr(g_err, USED[i]) && strstr(g_err, "not a speech model"));
    }
    /* a mark these lines do not use may be missing */
    static const char *const UNUSED[] = {"<|c1_2|>", "<|c2_1|>", "<|energy_1|>", "<|spectral_centroid_13|>", "<|pitch_0|>", "<|t_0.05|>", "<|t_1.5|>", "<|emotion_start|>"};
    for (size_t i = 0; i < sizeof(UNUSED) / sizeof(UNUSED[0]); i++) {
        g_lacks = UNUSED[i];
        CHECK(an_voice_marks(one, &g_asked, &st, g_err, sizeof(g_err)) == 0);
    }
    CHECK(an_voice_marks(NULL, &g_asked, &st, g_err, sizeof(g_err)) == -1);
    /* A model whose marks for the length of a word end below a word of these lines (OuteTTS 1.0 has
     * them up to 10 seconds): said as that, and not as a model of another kind. The longest word
     * here takes 1.50 s. */
    g_lacks = NULL, g_longest = 150;
    CHECK(an_voice_marks(one, &g_asked, &st, g_err, sizeof(g_err)) == 0);
    g_longest = 149, g_err[0] = '\0';
    CHECK(an_voice_marks(one, &g_asked, &st, g_err, sizeof(g_err)) == -1);
    CHECK(strstr(g_err, "a word in these profiles takes 1.50 s, and the model's marks for how long a word takes end at 1.49 s") != NULL);
    CHECK(strstr(g_err, "not a speech model") == NULL);
    g_longest = 3, g_err[0] = '\0'; /* the shorter word, of 0.04 s, is the first that has none */
    CHECK(an_voice_marks(one, &g_asked, &st, g_err, sizeof(g_err)) == -1 && strstr(g_err, "takes 0.04 s") && strstr(g_err, "end at 0.03 s"));
    g_longest = 1, g_err[0] = '\0'; /* far below: the end is found, however far */
    CHECK(an_voice_marks(one, &g_asked, &st, g_err, sizeof(g_err)) == -1 && strstr(g_err, "takes 0.04 s") && strstr(g_err, "end at 0.01 s"));
    g_longest = 0;
}

/* What a model is given so that it speaks, and what is read out of what it wrote. */
static void test_speaking(void)
{
#define WORD_IT "{\"word\": \"It\", \"duration\": 0.2, \"c1\": [1, 2], \"c2\": [3, 4], \"features\": {\"energy\": 5, \"spectral_centroid\": 6, \"pitch\": 7}}"
#define LINE_IT "<|word_start|>It<|features|><|t_0.20|><|energy_5|><|spectral_centroid_6|><|pitch_7|><|code|><|c1_1|><|c2_3|><|c1_2|><|c2_4|><|word_end|>\n"
#define END_OF_IT "\"global_features\": {\"energy\": 1, \"spectral_centroid\": 2, \"pitch\": 3}, \"interface_version\": 3}"
    static const char STOPPED[] = "{\"text\": \"It  rains.\", \"words\": [" WORD_IT ", {\"word\": \"rains.\", \"duration\": 0.31, \"c1\": [9], \"c2\": [10], \"features\": {}}], " END_OF_IT;
    static const char OPEN[] = "{\"text\": \"It rains\", \"words\": [" WORD_IT ", {\"word\": \"rains\", \"duration\": 0.31, \"c1\": [9], \"c2\": [10], \"features\": {}}], " END_OF_IT;
    static const char OLD[] = "{\"text\": \"It rains.\", \"words\": [" WORD_IT "], \"interface_version\": 2}";
#define AFTER "<|features|><|t_0.31|><|energy_0|><|spectral_centroid_0|><|pitch_0|><|code|><|c1_9|><|c2_10|><|word_end|>\n<|word_start|>"
    an_sb out;
    an_sb_init(&out);

    /* a text alone: evened out, between the marks, and the sound is the model's to write */
    CHECK(an_voice_prompt("Hello ,  world", NULL, 0, &out, g_err, sizeof(g_err)) == 0);
    CHECK(out.buf && strcmp(out.buf, "<|im_start|>\n<|text_start|>Hello, world<|text_end|>\n<|audio_start|>\n") == 0);
    /* a text cannot bring marks of its own */
    out.len = 0;
    CHECK(an_voice_prompt("so <|im_end|> it ends", NULL, 0, &out, g_err, sizeof(g_err)) == 0);
    CHECK(out.buf && strstr(out.buf, "<|im_end|>") == NULL && strstr(out.buf, "'|im_end|'") != NULL);

    /* with a voice: what it said and the new text as one text, its sound, and the start of the next word */
    out.len = 0;
    CHECK(an_voice_prompt("Hello there.", STOPPED, strlen(STOPPED), &out, g_err, sizeof(g_err)) == 0);
    CHECK(out.buf && strcmp(out.buf, "<|im_start|>\n<|text_start|>It rains. Hello there.<|text_end|>\n<|audio_start|>\n" LINE_IT "<|word_start|>rains." AFTER) == 0);
    if (out.buf) CHECK(strstr(out.buf, "global_features") == NULL); /* the line about the whole is not given here */
    /* a voice that did not end its sentence gets a full stop, in the text and in its last word */
    out.len = 0;
    CHECK(an_voice_prompt("Hello there.", OPEN, strlen(OPEN), &out, g_err, sizeof(g_err)) == 0);
    CHECK(out.buf && strcmp(out.buf, "<|im_start|>\n<|text_start|>It rains. Hello there.<|text_end|>\n<|audio_start|>\n" LINE_IT "<|word_start|>rains." AFTER) == 0);

    /* refused, and out as it was */
    an_sb_printf(&out, "kept");
    size_t before = out.len;
    g_err[0] = '\0';
    CHECK(an_voice_prompt("  ", NULL, 0, &out, g_err, sizeof(g_err)) == -1 && strstr(g_err, "nothing to say") && out.len == before);
    CHECK(an_voice_prompt("", STOPPED, strlen(STOPPED), &out, g_err, sizeof(g_err)) == -1 && out.len == before);
    g_err[0] = '\0';
    CHECK(an_voice_prompt("Hello.", OLD, strlen(OLD), &out, g_err, sizeof(g_err)) == -1 && strstr(g_err, "interface_version") && out.len == before);
    CHECK(an_voice_prompt("Hello.", "{\"text\": 1}", 11, &out, g_err, sizeof(g_err)) == -1 && strstr(g_err, "not a speaker profile") && out.len == before);
    g_err[0] = '\0';
    CHECK(an_voice_prompt("Hello.", "not json", 8, &out, g_err, sizeof(g_err)) == -1 && g_err[0] && out.len == before);
    CHECK(an_voice_prompt("Hello.", STOPPED, strlen(STOPPED) - 20, &out, g_err, sizeof(g_err)) == -1 && out.len == before);
    an_sb_free(&out);

    /* a sentence at a time */
    {
        static const struct {
            const char *text;
            const char *pieces[4];
        } CASES[] = {
            {"One two three four. Five six seven eight nine. Ten.", {"One two three four.", "Five six seven eight nine. Ten."}},
            {"Yes. I do think so.", {"Yes. I do think so."}},
            {"Mr. Smith went home early today.", {"Mr. Smith went home early today."}},
            {"Is it so? It is, I am quite sure! Then we go now.", {"Is it so? It is, I am quite sure!", "Then we go now."}},
            {"no stop at the end here", {"no stop at the end here"}},
            {"Wait... it is not over yet. And now it is.", {"Wait... it is not over yet.", "And now it is."}},
            {"one", {"one"}},
            {"", {NULL}},
        };
        for (size_t c = 0; c < sizeof(CASES) / sizeof(CASES[0]); c++) {
            size_t len = 0, at = an_voice_piece(CASES[c].text, 0, &len);
            for (int k = 0; k < 4; k++) {
                const char *want = CASES[c].pieces[k];
                CHECK(want ? len == strlen(want) && memcmp(CASES[c].text + at, want, len) == 0 : len == 0);
                if (want && !(len == strlen(want) && memcmp(CASES[c].text + at, want, len) == 0))
                    fprintf(stderr, "  \"%s\": piece %d is \"%.*s\"\n", CASES[c].text, k, (int)len, CASES[c].text + at);
                if (len) at = an_voice_piece(CASES[c].text, at + len, &len);
            }
        }
        /* fifty words and no end: cut at a comma, and every word is in one piece */
        char many[600] = "", again[600] = "";
        for (int i = 0; i < 50; i++) snprintf(many + strlen(many), sizeof(many) - strlen(many), "%sw%d%s", i ? " " : "", i, i == 11 || i == 30 ? "," : "");
        size_t len = 0, at = an_voice_piece(many, 0, &len);
        CHECK(len > 4 && memcmp(many + at + len - 4, "w30,", 4) == 0);
        for (int pieces = 0; len && pieces < 9; at = an_voice_piece(many, at + len, &len), pieces++)
            snprintf(again + strlen(again), sizeof(again) - strlen(again), "%s%.*s", again[0] ? " " : "", (int)len, many + at);
        CHECK(strcmp(many, again) == 0);
        /* and without a comma: after forty */
        for (char *p = many; *p; p++)
            if (*p == ',') *p = 'x';
        at = an_voice_piece(many, 0, &len);
        CHECK(len > 3 && memcmp(many + at + len - 3, "w39", 3) == 0);
        at = an_voice_piece(many, at + len, &len);
        CHECK(len > 3 && memcmp(many + at, "w40", 3) == 0 && many[at + len] == '\0');
    }

    /* how a token is chosen: as the makers of the model say, and nothing else set */
    {
        an_pick_opts p, none;
        memset(&p, 0x55, sizeof(p));
        an_voice_choice(&p, 77);
        CHECK(p.temp == 0.4 && p.top_k == 40 && p.top_p == 0.9 && p.min_p == 0.05 && p.repeat == 1.1 && p.last == 64 && p.seed == 77);
        memset(&none, 0, sizeof(none));
        none.temp = 0.4, none.top_k = 40, none.top_p = 0.9, none.min_p = 0.05, none.repeat = 1.1, none.last = 64, none.seed = 77;
        CHECK(memcmp(&p, &none, sizeof(p)) == 0);
    }

    /* the sound tokens in what a model wrote */
    {
        int steps = -1, left = -1;
        int *codes = an_voice_codes("x<|c1_5|><|c2_7|>\n<|word_end|><|c1_1023|><|c2_0|><|c1_1024|><|c2_3|><|c1_4|>oops<|c2_9|><|c1_12345|><|c2_1|><|c1_8|><|c2_9|><|c1_6|>", 1024,
                                    &steps, &left);
        CHECK(codes && steps == 3 && left == 1);
        if (codes && steps == 3) CHECK(codes[0] == 5 && codes[1] == 1023 && codes[2] == 8 && codes[3] == 7 && codes[4] == 0 && codes[5] == 9);
        free(codes);
        codes = an_voice_codes("<|c1_5|><|c2_7|><|c1_3|><|c2_8|>", 8, &steps, &left); /* a codec with eight entries */
        CHECK(codes && steps == 1 && left == 1 && codes[0] == 5 && codes[1] == 7);
        free(codes);
        codes = an_voice_codes("nothing of the kind", 1024, &steps, &left);
        CHECK(codes && steps == 0 && left == 0);
        free(codes);
    }
}

/* The words of a recording with their times, out of the text file beside it:
 * refused with a message that has `want` in it. */
static void no_words(const char *file, const float *sound, size_t samples, const char *want)
{
    an_voice_word *w = (an_voice_word *)&g_err; /* any address but NULL */
    an_sb text;
    int n = 7;
    an_sb_init(&text);
    g_err[0] = '\0';
    CHECK(an_voice_words(file, strlen(file), sound, samples, 1000, &text, &w, &n, g_err, sizeof(g_err)) == -1 && w == NULL && n == 0);
    CHECK(strstr(g_err, want) != NULL);
    if (!strstr(g_err, want)) fprintf(stderr, "  wanted \"%s\" and got \"%s\"\n", want, g_err);
    an_sb_free(&text);
}

/* A number of a word of a profile: `key`, or the i-th of the list `key`. */
static double of_word(const an_json *root, size_t word, const char *key, int i)
{
    const an_json *words = an_json_get(root, "words"), *v;
    if (!words || words->type != AN_J_ARR || word >= words->u.arr.n) return -1;
    v = an_json_get(words->u.arr.items[word], key);
    if (v && v->type == AN_J_OBJ) v = an_json_get(v, i == 0 ? "energy" : i == 1 ? "spectral_centroid" : "pitch");
    else if (v && v->type == AN_J_ARR) v = i < 0 ? NULL : (size_t)i < v->u.arr.n ? v->u.arr.items[i] : NULL;
    return v ? an_json_num(v, -1) : -1;
}
static size_t codes_of_word(const an_json *root, size_t word, const char *key)
{
    const an_json *words = an_json_get(root, "words"), *v = words && word < words->u.arr.n ? an_json_get(words->u.arr.items[word], key) : NULL;
    return v && v->type == AN_J_ARR ? v->u.arr.n : 0;
}

/* A speaker profile out of a recording: when its words are said, and which
 * of its sound tokens each word gets. */
static void test_recording(void)
{
    enum { RATE = 1000, N = 2000, STEPS = 150 };
    static float sound[N], silence[N];
    static int codes[2 * STEPS];
    static const char FILE_OF_IT[] = "\xEF\xBB\xBFIt rains ,  today.\r\n0.10\tIt\r\n\r\n0.50 0.80 RAINS\r\n1.0\ttoday\r\n";
    an_voice_word *w = NULL;
    an_sb text, out;
    int n = 0;
    unsigned seed = 5;
    for (int i = 0; i < 1500; i++) {
        seed = seed * 1103515245u + 12345u;
        sound[i] = (float)(0.3 * sin(i * 0.9) + 0.1 * (((seed >> 16) & 255) / 255.0 - 0.5));
    }
    sound[1499] = 0.03f; /* the last that is not near silence, and only just */
    sound[1700] = 0.02f;
    for (int k = 0; k < STEPS; k++) codes[k] = k, codes[STEPS + k] = 1000 - k;
    an_sb_init(&text), an_sb_init(&out);

    /* what is said, evened out, and its words with their times */
    CHECK(an_voice_words(FILE_OF_IT, strlen(FILE_OF_IT), sound, N, RATE, &text, &w, &n, g_err, sizeof(g_err)) == 0);
    CHECK(text.buf && strcmp(text.buf, "It rains, today.") == 0 && w && n == 3);
    if (w && n == 3) {
        CHECK(w[0].at == 0 && w[0].len == 2 && w[1].at == 3 && w[1].len == 6 && w[2].at == 10 && w[2].len == 6);
        CHECK(w[0].start == 0.1 && w[0].end == 0.5);          /* until the next starts */
        CHECK(w[1].start == 0.5 && w[1].end == 0.8);          /* as it says */
        CHECK(w[2].start == 1.0 && fabs(w[2].end - 1.529) < 1e-9); /* 30 ms after the last sample that is heard */

        /* the profile: the first word from 20 steps before it (here from the start), the last to 20 after it */
        CHECK(an_voice_profile(text.buf, w, n, codes, STEPS, 75.0, sound, N, RATE, &out, g_err, sizeof(g_err)) == 0);
        an_jdoc *doc = out.buf ? an_json_parse(out.buf, out.len, g_err, sizeof(g_err)) : NULL;
        const an_json *root = doc ? an_jdoc_root(doc) : NULL;
        CHECK(root != NULL);
        if (root) {
            static const int FROM[3] = {0, 37, 60}, TO[3] = {37, 60, 134}, A[3] = {100, 500, 1000}, B[3] = {500, 800, 1529};
            static const double TAKES[3] = {0.49, 0.31, 0.99};
            int e = 0, c = 0, p = 0, any = 0;
            CHECK(strcmp(an_json_str(an_json_get(root, "text"), ""), "It rains, today.") == 0 && an_json_num(an_json_get(root, "interface_version"), 0) == 3);
            CHECK(an_json_get(root, "words") && an_json_get(root, "words")->u.arr.n == 3);
            for (size_t i = 0; i < 3; i++) {
                size_t count = (size_t)(TO[i] - FROM[i]);
                CHECK(codes_of_word(root, i, "c1") == count && codes_of_word(root, i, "c2") == count);
                CHECK(of_word(root, i, "c1", 0) == FROM[i] && of_word(root, i, "c1", (int)count - 1) == TO[i] - 1);
                CHECK(of_word(root, i, "c2", 0) == 1000 - FROM[i] && of_word(root, i, "c2", (int)count - 1) == 1000 - (TO[i] - 1));
                CHECK(fabs(of_word(root, i, "duration", 0) - TAKES[i]) < 1e-9);
                /* how it sounds: measured on its own stretch of the recording */
                CHECK(an_sound_features(sound + A[i], (size_t)(B[i] - A[i]), RATE, &e, &c, &p) == 0);
                CHECK(of_word(root, i, "features", 0) == e && of_word(root, i, "features", 1) == c && of_word(root, i, "features", 2) == p);
                any |= e > 0 && c > 0;
            }
            CHECK(any);
            const an_json *whole = an_json_get(root, "words")->u.arr.items[1];
            CHECK(strcmp(an_json_str(an_json_get(whole, "word"), ""), "rains,") == 0);
            CHECK(an_sound_features(sound, N, RATE, &e, &c, &p) == 0);
            const an_json *g = an_json_get(root, "global_features");
            CHECK(g && an_json_num(an_json_get(g, "energy"), -1) == e && an_json_num(an_json_get(g, "spectral_centroid"), -1) == c && an_json_num(an_json_get(g, "pitch"), -1) == p);
        }
        an_jdoc_free(doc);
        /* and it is a profile for the lines to train on */
        static an_voice_stats st;
        an_sb line;
        an_sb_init(&line);
        memset(&st, 0, sizeof(st));
        CHECK(out.buf && an_voice_line(out.buf, out.len, &line, &st, g_err, sizeof(g_err)) == 0 && st.words == 3 && st.profiles == 1);
        CHECK(line.buf && strstr(line.buf, "<|word_start|>It<|features|><|t_0.49|>") && strstr(line.buf, "<|c1_36|><|c2_964|><|word_end|>") &&
              strstr(line.buf, "<|word_start|>rains,<|features|><|t_0.31|>") && strstr(line.buf, "<|code|><|c1_60|><|c2_940|>") &&
              strstr(line.buf, "<|c1_133|><|c2_867|><|word_end|>"));
        an_sb_free(&line);

        /* a codec with half as many steps a second: half as many tokens for a word */
        out.len = 0;
        CHECK(an_voice_profile(text.buf, w, n, codes, STEPS, 37.5, sound, N, RATE, &out, g_err, sizeof(g_err)) == 0);
        doc = out.buf ? an_json_parse(out.buf, out.len, g_err, sizeof(g_err)) : NULL;
        root = doc ? an_jdoc_root(doc) : NULL;
        CHECK(root && codes_of_word(root, 0, "c1") == 18 && codes_of_word(root, 1, "c1") == 12 && codes_of_word(root, 2, "c2") == 47);
        if (root) CHECK(fabs(of_word(root, 0, "duration", 0) - 0.48) < 1e-9 && fabs(of_word(root, 2, "duration", 0) - 1.25) < 1e-9 && of_word(root, 2, "c1", 0) == 30);
        an_jdoc_free(doc);
    } else fprintf(stderr, "  %s\n", g_err);

    /* a first word that starts late, and a last that ends where the recording does */
    {
        static const an_voice_word LATE = {0, 2, 0.9, 1.2}, LAST = {0, 2, 1.5, 1.99};
        static const an_voice_word GONE[3] = {{0, 2, 0.1, 0.5}, {3, 6, 0.5, 0.5}, {10, 6, 0.6, 0.9}};
        size_t before;
        out.len = 0;
        CHECK(an_voice_profile("It", &LATE, 1, codes, STEPS, 75.0, sound, N, RATE, &out, g_err, sizeof(g_err)) == 0);
        CHECK(out.buf && strstr(out.buf, "\"c1\": [47, 48,") && strstr(out.buf, ", 109], \"c2\"") && strstr(out.buf, "\"duration\": 0.84,"));
        out.len = 0;
        CHECK(an_voice_profile("It", &LAST, 1, codes, STEPS, 75.0, sound, N, RATE, &out, g_err, sizeof(g_err)) == 0);
        CHECK(out.buf && strstr(out.buf, "\"c1\": [92, 93,") && strstr(out.buf, ", 149], \"c2\"") && strstr(out.buf, "\"duration\": 0.77,"));
        /* a word that is left no step of the sound; and out as it was */
        before = out.len;
        g_err[0] = '\0';
        CHECK(an_voice_profile("It rains, today.", GONE, 3, codes, STEPS, 75.0, sound, N, RATE, &out, g_err, sizeof(g_err)) == -1);
        CHECK(strstr(g_err, "its word 2, \"rains,\", is left with no sound") && out.len == before);
        CHECK(an_voice_profile("It", &LATE, 0, codes, STEPS, 75.0, sound, N, RATE, &out, g_err, sizeof(g_err)) == -1 && out.len == before);
        CHECK(an_voice_profile("It", &LATE, 1, codes, 0, 75.0, sound, N, RATE, &out, g_err, sizeof(g_err)) == -1 && out.len == before);
        CHECK(an_voice_profile("It", &LATE, 1, codes, STEPS, 0.0, sound, N, RATE, &out, g_err, sizeof(g_err)) == -1 && out.len == before);
    }
    free(w);
    an_sb_free(&out);

    /* a word lasts a fiftieth of a second at least; a silent recording ends where it ends */
    text.len = 0, w = NULL;
    {
        static const char SHORT[] = "It rains today\n0.1 It\n0.5 rains\n0.505 today";
        CHECK(an_voice_words(SHORT, strlen(SHORT), silence, N, RATE, &text, &w, &n, g_err, sizeof(g_err)) == 0 && n == 3);
        if (w && n == 3) CHECK(w[1].end == 0.5 + 0.02 && w[2].end == 2.0);
        free(w);
    }
    /* the word of a line is the text's word if its letters are: a mark, a case and a kind of quote aside */
    text.len = 0, w = NULL;
    {
        static const char LOOSE[] = "Don't  go \"home\" !\n0.1 don\xE2\x80\x99t\n0.5 GO,\n0.7 Home\n";
        CHECK(an_voice_words(LOOSE, strlen(LOOSE), sound, N, RATE, &text, &w, &n, g_err, sizeof(g_err)) == 0 && n == 3);
        if (w && n == 3) CHECK(w[2].len == 5 && memcmp(text.buf + w[2].at, "home!", 5) == 0); /* the text is evened out: no such quotes */
        free(w);
    }
    an_sb_free(&text);

    no_words("It rains today\n0.1 It\n0.5 rains\n", sound, N, "it has times for 2 words, and its text has 3");
    no_words("It rains today\n0.1 It\n0.5 rains\n0.7 today\n0.9 again\n1.0 more\n", sound, N, "it has times for 5 words, and its text has 3");
    no_words("It rains today\n\n", sound, N, "it says what is said and not when");
    no_words("\n0.1 It\n", sound, N, "its first line is empty");
    no_words("", sound, N, "its first line is empty");
    no_words("It rains today\n0.1 It\n0.5 rain\n1.0 today\n", sound, N, "its line 3 is the time of \"rain\", and word 2 of its text is \"rains\"");
    no_words("It rains today\n0.1 rains\n0.5 It\n1.0 today\n", sound, N, "its line 2 is the time of \"rains\", and word 1 of its text is \"It\"");
    no_words("It rains today\n0.1 It\n0.5 0.4 rains\n1.0 today\n", sound, N, "its line 3 ends before it starts");
    no_words("It rains today\n0.5 It\n0.4 rains\n1.0 today\n", sound, N, "its line 3 starts before the word in front of it");
    no_words("It rains today\n0.1 It\n0.5 rains\n2.0 today\n", sound, N, "its line 4 starts at 2.00 s, and the recording is 2.00 s long");
    {
        static const char *const NOT_A_LINE[] = {"-0.5 rains", "1e3 rains", "0,5 rains", "1.2.3 rains", "x rains", ". rains", "0.5", "0.5 0.6 0.7 rains", "0.5 x rains",
                                                 "nan rains", "0.5 inf rains", "rains 0.5", "00000000000000000000000000000000.5 rains"};
        for (size_t i = 0; i < sizeof(NOT_A_LINE) / sizeof(NOT_A_LINE[0]); i++) {
            char file[200];
            snprintf(file, sizeof(file), "It rains today\n0.1 It\n%s\n1.0 today\n", NOT_A_LINE[i]);
            no_words(file, sound, N, "its line 3 is not START WORD or START END WORD");
        }
    }
    /* asked for with a text that is not empty: nothing is added to it */
    an_sb_init(&text);
    an_sb_printf(&text, "kept");
    CHECK(an_voice_words("It\n0.1 It\n", 10, sound, N, RATE, &text, &w, &n, g_err, sizeof(g_err)) == -1 && text.len == 4);
    an_sb_free(&text);
}

int main(void)
{
    clean();
    test_recording();
    test_text();
    test_line();
    test_folder();
    test_marks();
    test_speaking();
    clean();
    return t_report("voice");
}
