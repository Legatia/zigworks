/* Pictures: from the files a person has to the rows a model takes.
 *
 * A model that reads pictures has a part of its own that looks at them (see
 * an_llama_eyes in mediatoros/backend.h) and makes rows of numbers of each.
 * Here are the lists and folders pictures are given in, one row for a whole
 * picture, for the layer that sorts (mediatoros/sort.h), and the rows of all
 * pictures of a file of questions and answers, for training (train.h). */
#ifndef MEDIATOROS_PICTURES_H
#define MEDIATOROS_PICTURES_H

#include "mediatoros/backend.h"
#include "mediatoros/sort.h"

#include <stddef.h>
#include <stdint.h>

#define AN_PICTURE_BYTES ((size_t)64 << 20) /* a file of a picture is no larger */
#define AN_PICTURES_MOST 100000             /* pictures in a list or a folder */
#define AN_PICTURE_ENDINGS ".jpg, .jpeg, .png, .bmp or .gif"

/* What a file holds: *len bytes, to be freed. NULL with a message if it
 * cannot be read, is empty, or holds more than most bytes. */
unsigned char *an_read_whole(const char *path, size_t most, size_t *len, char *err, size_t errlen);

/* Where a file is that another file names: where it says, if that starts at
 * the root, and else beside the file that names it. Returns 0, or -1 if it
 * does not fit. */
int an_path_beside(const char *namer, const char *name, char *out, size_t outlen);

/* Which file it is, whatever it is called: a number made of every byte of
 * it, and how many there are, as one word. Returns 0, or -1 with a message. */
int an_file_mark(const char *path, char *out, size_t outlen, char *err, size_t errlen);

/* What a folder holds, in the order of the alphabet, without what starts
 * with a dot: its folders if folders is 1, and else its files. Returns how
 * many, with *names to be freed by an_names_free; or -1 with a message. */
int an_folder_list(const char *dir, int folders, char ***names, char *err, size_t errlen);
void an_names_free(char **names, int n);

/* Pictures, and of what kind each is, if that is said. */
typedef struct {
    char **file; /* where each is */
    int *kind;   /* which of names, or -1 if it is not said */
    int *line;   /* the line of the list it is in, from 1; 0 for one from a folder */
    int n;
    char names[AN_SORT_MOST][AN_SORT_NAME];
    int kinds;
    int left_out; /* files in the folders that do not end as a picture does */
} an_picture_list;

/* From a file with a line for each, {"picture": "FILE", "kind": "NAME"};
 * a FILE that does not start at the root is beside the list. Or from a
 * folder that has a folder for each kind, named as the kind, with the
 * pictures in it. With kinds_needed, a picture whose kind is not said is
 * refused; without, the list may leave "kind" out, and the folder may hold
 * the pictures itself. Return 0, or -1 with a message. */
int an_picture_list_read(const char *path, int kinds_needed, an_picture_list *out, char *err, size_t errlen);
int an_picture_list_folder(const char *dir, int kinds_needed, an_picture_list *out, char *err, size_t errlen);
void an_picture_list_free(an_picture_list *l);

/* One row for a whole picture: the mean of the rows the eyes make of it,
 * an_llama_eyes_width() numbers. Returns 0, or -1 with a message. */
int an_picture_row(an_llama_eyes *e, const char *path, float *row, char *err, size_t errlen);

/* Whether a layer that sorts was made with these eyes: made is what the layer
 * says made its rows, from is what an_file_mark and the name say of the eyes
 * ("MARK NAME"; only the mark counts, a file may be renamed), and the rows of
 * both are as wide. */
int an_eyes_fit(const char *made, const char *from, int layer_width, int width);

/* The pictures that the lines of a file of questions and answers name, each
 * looked at once however often it is named, and their rows in one table, as
 * an_train_rows takes them. eyes may be NULL: then a line that names a
 * picture is refused. looked, if not NULL, is called after each picture. */
typedef struct an_album an_album;
an_album *an_album_new(an_llama_model *words, an_llama_eyes *eyes, const char *namer, void (*looked)(void *user, int pictures), void *user);
void an_album_free(an_album *a);
/* From here on no picture is looked at, and the eyes may be closed: the
 * pictures there are stay, and one that is new is refused. */
void an_album_done_looking(an_album *a);
const float *an_album_rows(const an_album *a, int *n_rows);
int an_album_pictures(const an_album *a);
int an_album_width(const an_album *a); /* numbers in a row; 0 without eyes */

/* The tokens of a conversation, as an_llama_chat makes them, for the model
 * m (any that has the same tokens as the one the album was made with); with
 * a picture, as an_llama_chat_seen makes them, its rows being those of the
 * table. */
int an_album_tokens(an_album *a, void *m, const an_turn *turns, int n, const char *picture, int32_t *out, int8_t *learn, int max, char *err,
                    size_t errlen);
/* The same for the model the album was made with: an an_pairs_chat, whose model is the album. */
int an_album_chat(void *album, const an_turn *turns, int n, const char *picture, int32_t *out, int8_t *learn, int max, char *err, size_t errlen);

#endif
