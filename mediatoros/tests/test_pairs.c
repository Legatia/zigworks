/* Reading questions and answers, with a chat format that writes down what it
 * was given. */
#include "../src/pairs.h"
#include "t.h"

#include <stdlib.h>

static char g_seen[4096]; /* the turns of all lines, one after the other */
static char g_err[400];

/* As many tokens as the texts have letters, the assistant's are to be learned. */
static int fake_chat(void *model, const an_turn *turns, int n, const char *picture, int32_t *out, int8_t *learn, int max, char *err, size_t errlen)
{
    int used = 0;
    if (picture && !model) snprintf(g_seen + strlen(g_seen), sizeof(g_seen) - strlen(g_seen), "[picture:%.60s]", picture);
    for (int i = 0; i < n; i++) {
        size_t at = model ? 0 : strlen(g_seen); /* only the last one, if there are many */
        snprintf(g_seen + at, sizeof(g_seen) - at, "[%s:%.60s]", turns[i].role, turns[i].text);
        for (const char *c = turns[i].text; *c; c++) {
            if (used == max || *c == '!') {
                an_strlcpy(err, "the format broke", errlen);
                return -1;
            }
            out[used] = (unsigned char)*c;
            learn[used++] = strcmp(turns[i].role, "assistant") == 0;
        }
    }
    if (!model) strcat(g_seen, "\n");
    if (model) ++*(int *)model;
    return used;
}

static int reads(const char *text, an_pairs *p)
{
    g_seen[0] = g_err[0] = '\0';
    return an_pairs_read(text, strlen(text), 256, fake_chat, NULL, p, g_err, sizeof(g_err));
}

static int refused(const char *text, const char *why)
{
    an_pairs p;
    int rc = reads(text, &p), ok = rc != 0 && strstr(g_err, why) && !p.tokens && !p.n;
    if (!ok) fprintf(stderr, "%s\n  wanted \"%s\", got \"%s\"\n", text, why, rc ? g_err : "no error");
    if (rc == 0) an_pairs_free(&p);
    return ok;
}

int main(void)
{
    an_pairs p;
    static const char *const GOOD =
        "\xEF\xBB\xBF{\"question\": \"Who?\", \"answer\": \"Me \\u00e9.\"}\r\n"
        "\n"
        "  \t\n"
        " {\"answer\": \"b\", \"system\": \"Be short.\", \"question\": \"a\\nc\"} \n"
        "{\"messages\": [{\"role\": \"user\", \"content\": \"1\"}, {\"content\": \"2\", \"role\": \"assistant\"}]}\n"
        "{\"messages\": [{\"role\": \"system\", \"content\": \"s\"}, {\"role\": \"user\", \"content\": \"1\"}, {\"role\": \"assistant\", \"content\": \"2\"},"
        " {\"role\": \"user\", \"content\": \"3\"}, {\"role\": \"assistant\", \"content\": \"4\"}]}";
    CHECK(reads(GOOD, &p) == 0);
    if (g_err[0]) fprintf(stderr, "%s\n", g_err);
    CHECK(strcmp(g_seen, "[user:Who?][assistant:Me \xC3\xA9.]\n"
                         "[system:Be short.][user:a\nc][assistant:b]\n"
                         "[user:1][assistant:2]\n"
                         "[system:s][user:1][assistant:2][user:3][assistant:4]\n") == 0);
    CHECK(p.n == 4 && p.start[0] == 0 && p.start[1] == 10 && p.start[2] == 23 && p.start[3] == 25 && p.start[4] == 30);
    CHECK(p.tokens[0] == 'W' && p.learn[3] == 0 && p.learn[4] == 1 && p.tokens[10] == 'B' && p.learn[21] == 0 && p.learn[22] == 1);
    CHECK(p.number[0] == 1 && p.number[1] == 4 && p.number[2] == 5 && p.number[3] == 6);
    /* the lines can be found again */
    for (int i = 0; i < 4; i++) {
        an_turn turns[AN_PAIR_TURNS];
        an_jdoc *doc = NULL;
        int n = an_pairs_line(GOOD + p.line[i], (size_t)p.len[i], turns, &doc, g_err, sizeof(g_err));
        CHECK(n == (i == 1 ? 3 : i == 3 ? 5 : 2) && doc);
        if (i == 1) CHECK(strcmp(turns[0].text, "Be short.") == 0 && strcmp(turns[2].role, "assistant") == 0);
        an_jdoc_free(doc);
    }
    an_pairs_free(&p);
    CHECK(!p.tokens && !p.start && p.n == 0);

    /* a line may name a picture, in either form, and whoever makes the tokens is told */
    static const char *const SEEN =
        "{\"picture\": \"cat \\u00e9.jpg\", \"question\": \"What?\", \"answer\": \"A cat.\"}\n"
        "{\"question\": \"Who?\", \"answer\": \"Me.\"}\n"
        "{\"messages\": [{\"role\": \"user\", \"content\": \"1\"}, {\"content\": \"2\", \"role\": \"assistant\"}], \"picture\": \"b/c.png\"}\n";
    CHECK(reads(SEEN, &p) == 0);
    CHECK(strcmp(g_seen, "[picture:cat \xC3\xA9.jpg][user:What?][assistant:A cat.]\n"
                         "[user:Who?][assistant:Me.]\n"
                         "[picture:b/c.png][user:1][assistant:2]\n") == 0);
    for (int i = 0; p.n == 3 && i < 3; i++) {
        an_turn turns[AN_PAIR_TURNS];
        an_jdoc *doc = NULL;
        CHECK(an_pairs_line(SEEN + p.line[i], (size_t)p.len[i], turns, &doc, g_err, sizeof(g_err)) == 2);
        const char *picture = an_pairs_picture(doc);
        CHECK(i == 1 ? picture == NULL : picture && strcmp(picture, i ? "b/c.png" : "cat \xC3\xA9.jpg") == 0);
        an_jdoc_free(doc);
    }
    an_pairs_free(&p);
    CHECK(an_pairs_picture(NULL) == NULL);

    /* a text as it stands: what is given and what is wanted, and nothing beside them */
    static const char PLAIN[] = "{\"prompt\": \"<|s|>one\\n\", \"completion\": \"two<|e|>\"}\n{\"completion\": \"b\", \"prompt\": \"a\"}\n";
    CHECK(reads(PLAIN, &p) == 0);
    CHECK(strcmp(g_seen, "[given:<|s|>one\n][wanted:two<|e|>]\n[given:a][wanted:b]\n") == 0);
    an_pairs_free(&p);
    CHECK(refused("{\"prompt\": \"a\"}", "line 1: \"completion\" has to be a text that is not empty"));
    CHECK(refused("{\"completion\": \"a\"}", "line 1: \"prompt\" has to be a text that is not empty"));
    CHECK(refused("{\"prompt\": \"a\", \"completion\": \"\"}", "\"completion\" has to be a text that is not empty"));
    CHECK(refused("{\"prompt\": 5, \"completion\": \"b\"}", "\"prompt\" has to be a text that is not empty"));
    CHECK(refused("{\"prompt\": \"a\", \"completion\": \"b\", \"picture\": \"c.png\"}", "picture"));
    CHECK(refused("{\"prompt\": \"a\", \"completion\": \"b\", \"answer\": \"c\"}", "answer"));
    CHECK(refused("{\"question\": \"a\", \"answer\": \"b\", \"completion\": \"c\"}", "question"));
    CHECK(refused("{\"prompt\": \"a\", \"completion\": \"b\", \"system\": \"c\"}", "system"));
    CHECK(refused("{\"picture\": \"\", \"question\": \"a\", \"answer\": \"b\"}", "line 1: \"picture\" has to be the name of a file"));
    CHECK(refused("{\"picture\": 7, \"question\": \"a\", \"answer\": \"b\"}", "\"picture\" has to be the name of a file"));
    CHECK(refused("{\"picture\": [\"a.png\"], \"messages\": [{\"role\": \"user\", \"content\": \"1\"}, {\"role\": \"assistant\", \"content\": \"1\"}]}",
                  "\"picture\" has to be the name of a file"));
    CHECK(refused("{\"picture\": \"a\", \"picture\": \"b\", \"question\": \"a\", \"answer\": \"b\"}", "\"picture\" is there twice"));
    CHECK(refused("{\"pictures\": \"a\", \"question\": \"a\", \"answer\": \"b\"}", "\"pictures\" is not known here; known are question answer system picture"));

    /* nothing is left out without a word, and the line is named */
    CHECK(refused("", "no pairs"));
    CHECK(refused("\n\n", "no pairs"));
    CHECK(refused("Who?\tMe.", "line 1: "));
    CHECK(refused("{\"question\": \"a\", \"answer\": \"b\"}\n\n{\"question\": \"a\"}", "line 3: \"answer\" has to be a text"));
    CHECK(refused("{\"question\": \"a\", \"answer\": \"\"}", "\"answer\" has to be a text that is not empty"));
    CHECK(refused("{\"question\": 5, \"answer\": \"b\"}", "\"question\" has to be a text"));
    CHECK(refused("{\"question\": \"a\", \"answer\": \"b\\u0000c\"}", "line 1: \\u0000 is not supported")); /* the rest would be lost */
    CHECK(refused("{\"question\": \"a\", \"answer\": \"b\", \"system\": null}", "\"system\" has to be a text"));
    CHECK(refused("{\"question\": \"a\", \"anwser\": \"b\"}", "\"anwser\" is not known here; known are question answer system"));
    CHECK(refused("{\"question\": \"a\", \"answer\": \"b\", \"question answer\": \"c\"}", "is not known here"));
    CHECK(refused("{\"question\": \"a\", \"answer\": \"b\", \"\": \"c\"}", "is not known here"));
    CHECK(refused("{\"question\": \"a\", \"answer\": \"b\", \"answer\": \"c\"}", "\"answer\" is there twice")); /* which of them? */
    CHECK(refused("[\"a\", \"b\"]", "a line has to be"));
    CHECK(refused("{\"messages\": []}", "a list of 2 to 64"));
    CHECK(refused("{\"messages\": \"a\"}", "a list of 2 to 64"));
    CHECK(refused("{\"messages\": [1, 2]}", "a message has to be"));
    CHECK(refused("{\"messages\": [{\"role\": \"user\", \"content\": \"1\"}, {\"role\": \"assistant\"}]}", "without \"content\""));
    CHECK(refused("{\"messages\": [{\"role\": \"user\", \"content\": \"1\"}, {\"role\": \"assistant\", \"content\": \"1\", \"name\": \"x\"}]}", "\"name\" is not known"));
    CHECK(refused("{\"messages\": [{\"role\": \"user\", \"content\": \"1\"}, {\"role\": \"user\", \"content\": \"1\"}]}", "in turn"));
    CHECK(refused("{\"messages\": [{\"role\": \"assistant\", \"content\": \"1\"}, {\"role\": \"user\", \"content\": \"1\"}]}", "in turn"));
    CHECK(refused("{\"messages\": [{\"role\": \"user\", \"content\": \"1\"}, {\"role\": \"system\", \"content\": \"1\"}]}", "in turn"));
    CHECK(refused("{\"messages\": [{\"role\": \"tool\", \"content\": \"1\"}, {\"role\": \"assistant\", \"content\": \"1\"}]}", "in turn"));
    CHECK(refused("{\"messages\": [{\"role\": \"system\", \"content\": \"1\"}, {\"role\": \"user\", \"content\": \"1\"}]}", "the last message"));
    CHECK(refused("{\"messages\": [{\"role\": \"user\", \"content\": \"1\"}, {\"role\": \"assistant\", \"content\": \"1\"}], \"id\": 4}", "\"id\" is not known"));
    CHECK(refused("{\"question\": \"a\", \"answer\": \"b\"}\n{\"question\": \"a!\", \"answer\": \"b\"}", "line 2: the format broke"));

    /* one token too many, and how to help it */
    static char big[70000];
    for (int n = 256; n <= 257; n++) {
        int at = snprintf(big, sizeof(big), "{\"question\": \"");
        memset(big + at, 'q', (size_t)n - 1);
        strcpy(big + at + n - 1, "\", \"answer\": \"b\"}");
        if (n == 256) {
            CHECK(reads(big, &p) == 0 && p.n == 1 && p.start[1] == 256);
            an_pairs_free(&p);
        } else CHECK(refused(big, "this pair has 257 tokens, and a step takes 256; --ctx 512 would do"));
    }

    /* many: all there, and the room for them grows */
    enum { MANY = 3000 };
    static char many[MANY * 60];
    size_t at = 0;
    int calls = 0;
    for (int i = 0; i < MANY; i++) at += (size_t)sprintf(many + at, "{\"question\": \"%d?\", \"answer\": \"%d\"}\n", i, i * 7);
    CHECK(an_pairs_read(many, at, 256, fake_chat, &calls, &p, g_err, sizeof(g_err)) == 0 && p.n == MANY && calls == MANY);
    int wrong = 0;
    for (int i = 0; i < p.n; i++) {
        char want[30];
        int n = sprintf(want, "%d?%d", i, i * 7);
        wrong += p.start[i + 1] - p.start[i] != n || p.number[i] != i + 1;
        for (int j = 0; j < n; j++) wrong += p.tokens[p.start[i] + j] != want[j] || p.learn[p.start[i] + j] != (j > (int)(strchr(want, '?') - want));
    }
    CHECK(wrong == 0);
    an_pairs_free(&p);
    return t_report("pairs");
}
