/* A voice for a speech model that is a language model: OuteTTS 1.0.
 *
 * Such a model writes speech as it writes text: a recording is a row of
 * sound tokens, two for each 75th of a second, and the model learns to go on
 * from a text to the tokens of someone saying it. Training it is therefore
 * the training this program has. What is here makes the texts to train on
 * out of "speaker profiles", the files the model's own library (outetts)
 * writes for a recording: what was said, and for every word its sound tokens.
 * It also makes such a profile of a recording, as that library does, given
 * the recording's sound tokens (dac.h) and when each word is said.
 *
 * Speaking is the other way round: the model is given a text, writes sound
 * tokens, and the sound codec of the model (dac.h) makes sound of them. What
 * is here for that is the text to give the model, and reading the tokens out
 * of what it wrote. */
#ifndef MEDIATOROS_VOICE_H
#define MEDIATOROS_VOICE_H

#include "mediatoros/json.h"
#include "mediatoros/pick.h"

#include <stddef.h>

#define AN_VOICE_VERSION 3    /* "interface_version" of the profiles this reads */
#define AN_VOICE_CODES 1025   /* sound tokens of each of the two kinds: 0 to 1024 */
#define AN_VOICE_LEVELS 101   /* how loud, how bright, how high: 0 to 100 */
#define AN_VOICE_TIMES 10000  /* hundredths of a second a word may take */
#define AN_VOICE_PER_SECOND 75

/* A text evened out as the library does before a model sees it: one kind of
 * quote, dash and dots, single spaces, a space after a comma and none before
 * it. Without two things the library also does: mending text that was read
 * in the wrong character set, and the general evening out of letters of the
 * same meaning (NFKC), of which only spaces and full-width letters are done. */
void an_voice_text(const char *text, an_sb *out);

/* What the profiles read so far hold, and which marks their lines use. */
typedef struct {
    int profiles, words;
    double seconds; /* of speech */
    unsigned char c1[AN_VOICE_CODES], c2[AN_VOICE_CODES];
    unsigned char energy[AN_VOICE_LEVELS], centroid[AN_VOICE_LEVELS], pitch[AN_VOICE_LEVELS];
    unsigned char time[AN_VOICE_TIMES];
} an_voice_stats;

/* Adds to out the line to train on that a profile gives, as pairs.h reads
 * it: {"prompt": the text, "completion": its sound}, and a line break.
 * Returns 0, or -1 with a message and out as it was. */
int an_voice_line(const char *json, size_t len, an_sb *out, an_voice_stats *st, char *err, size_t errlen);

/* The same for every file that ends in .json in a folder, in the order of the alphabet. */
int an_voice_lines(const char *dir, an_sb *out, an_voice_stats *st, char *err, size_t errlen);

/* A word of a recording: where it stands in the text, and from when to when
 * it is said, in seconds. */
typedef struct {
    size_t at, len;
    double start, end;
} an_voice_word;

/* What goes with a recording, out of the text file beside it. Its first line
 * is what is said. Each further line is a word of that and when it is said,
 * in seconds: START WORD, or START END WORD, with tabs or spaces between. A
 * word with no end lasts until the next starts, and the last until the sound
 * ends, which is taken to be 30 ms after its last sample louder than 0.02.
 *
 * Adds the text, evened out, to `text`, which has to be empty, and sets
 * *words (to be freed) and *n. The words are those of the text; the WORD of
 * a line only has to be the same letters, so that times that slipped a line
 * are noticed. Returns 0, or -1 with a message. */
int an_voice_words(const char *file, size_t len, const float *sound, size_t samples, long rate, an_sb *text, an_voice_word **words, int *n, char *err,
                   size_t errlen);

/* Adds to out the speaker profile of a recording, as JSON: what an_voice_line
 * reads, and what the model's library would write. codes are the sound
 * tokens of the levelled recording, all of the first kind and then all of
 * the second (dac.h), per_second steps of them for a second of sound (75 for
 * OuteTTS); sound is the recording as it was. Each word gets the tokens from
 * where the word before it ended to its own end, the first from 20 steps
 * before its start and the last to 20 steps after its end. Returns 0, or -1
 * with a message and out as it was. */
int an_voice_profile(const char *text, const an_voice_word *words, int n, const int *codes, int steps, double per_second, const float *sound, size_t samples,
                     long rate, an_sb *out, char *err, size_t errlen);

/* Whether a model has every mark those lines use, each as one token: one()
 * gives the token of a mark, or -1. A model that has not is not one for
 * these profiles, and would be trained on the letters of the marks. Returns
 * 0, or -1 with a message that names the first it lacks. */
int an_voice_marks(int (*one)(void *model, const char *mark), void *model, const an_voice_stats *st, char *err, size_t errlen);

/* What a speech model is given to go on from, so that it writes the sound of
 * text: a text for a model's "given" role, added to out. With a profile (the
 * JSON of one), what that voice said and its sound stand in front, and the
 * model goes on in that voice with no training: that is how its library
 * gives it a voice. Returns 0, or -1 with a message and out as it was. */
int an_voice_prompt(const char *text, const char *profile, size_t profile_len, an_sb *out, char *err, size_t errlen);

/* How a token is chosen when the model speaks: the settings its makers give.
 * A speech model that takes the likeliest token every time repeats itself. */
void an_voice_choice(an_pick_opts *p, uint64_t seed);

/* A text is said a sentence at a time: the piece of an evened-out text
 * (an_voice_text) that starts at or after from. Returns where it starts and
 * sets *len, 0 at the end; the next is asked for at its end. A sentence of
 * fewer than four words stays with its neighbour, and one of more than forty
 * is cut at a comma, or after forty. */
size_t an_voice_piece(const char *text, size_t from, size_t *len);

/* The sound tokens in what a model wrote: every <|c1_A|> with the <|c2_B|>
 * after it, in order. Returns the A of all steps and then the B, to be
 * freed, and sets *steps. A pair with a number of `most` or more is left out
 * and counted in *left_out: the model has a mark for one more number than its
 * codec has entries. NULL when out of memory. */
int *an_voice_codes(const char *written, int most, int *steps, int *left_out);

#endif
