/* Internal: MediatorOS's own engine for fine-tuning a model that makes video,
 * of the Wan family (github.com/Wan-Video): it reads the model's weights
 * itself and does the arithmetic of a training step itself, on the processor.
 * What it learns is an adapter (LoRA), written as a safetensors file under
 * the names that ComfyUI, stable-diffusion.cpp and diffusers read.
 *
 * It is built after wan/modules/model.py of Wan 2.1, the kind that is given a
 * text and nothing else ("T2V"): a clip, as the picture coder gives it, is
 * cut into places of one frame by two by two numbers; the places look at each
 * other and at the text through a row of blocks; and the model answers, for
 * every number of the clip, which way it leads from the clean clip to noise.
 * A file with a part this engine does not know is refused, as one made for a
 * picture to start from is, rather than trained with the wrong arithmetic,
 * which learns nothing and says nothing.
 *
 * Weights are taken as the file stores them, with 32 or 16 bits to a number.
 *
 * The tests hold it against the same arithmetic written the long way from
 * the same reading of that source, which shows the engine does what was read.
 * That it was read right was seen on 2026-12-25 on a real model, Wan 2.1 T2V
 * 1.3B: shown the same clip of noise with the same text, this engine and
 * stable-diffusion.cpp answer alike to between 0.02 and 0.12 percent of the
 * answer's size (scripts/video/against-sdcpp.py does it; HANDOFF.md has the
 * numbers and what the rest of the gap is). On 2026-12-31 the same was seen
 * on Wan 2.2 TI2V 5B, given a text and no picture: 0.02 to 0.22 percent. No
 * test repeats that: it needs the models, which are 2.8 and 10 GB.
 *
 * The coder that makes a clip's numbers out of pictures, and the reader that
 * makes rows out of a text, are not its business: both come from whoever
 * calls it. */
#ifndef MEDIATOROS_WAN_H
#define MEDIATOROS_WAN_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    const char *weights; /* the model: a safetensors file */
    const char *out;     /* where the adapter is written; NULL when nothing is to be kept */
    /* An adapter this engine wrote, to go on from: its numbers are read, and
     * from the file beside it, FROM.optimizer, what the optimizer remembered
     * and how many steps it had taken. Where that file is not there the
     * optimizer begins anew. NULL: an adapter that begins as no change. It
     * has to be of this rank and for the same blocks; how much it counts
     * may differ, and then its numbers are read so that it does the same. */
    const char *from;
    /* The largest clip a step will be given, in the coder's numbers: frames,
     * and rows and columns, both even. A clip of another shape may be given
     * as long as it has no more places. */
    int frames, height, width;
    int text;      /* rows of text the model was made with; 0 = 512, as every Wan has */
    int heads;     /* 0 = one for every 128 numbers of its width, as every Wan has */
    int threads;   /* 0 = one for every two the system shows */
    int rank;      /* of the adapter, 1 to 256 */
    double alpha;  /* the adapter counts alpha / rank; 0 = as much as the rank, so once */
    int blocks;    /* only this many of the last blocks learn; 0 = all */
    uint32_t seed;
    /* What every block makes of a clip is kept for the way back, as long as
     * that takes no more megabytes than this (0 = 8192); beyond it only what
     * came into each block is kept and the rest is made again, which costs
     * about half a pass more. */
    size_t keep;
} an_wan_opts;

/* What a step learns from. */
typedef struct {
    const float *clean; /* [channels][frames][height][width], evened out as the coder's maker says */
    const float *noise; /* the same shape, from a bell curve */
    int frames, height, width;
    const float *text; /* [rows][an_wan_text_width()], as the text reader gives them */
    int rows;          /* no more than the model was made with; the rest count as zeros, as Wan has it */
    double t;          /* how much of what the model is shown is noise, 0 to 1 */
} an_wan_sample;

typedef struct an_wan an_wan;

/* Returns NULL with a message in err. */
an_wan *an_wan_open(const an_wan_opts *o, char *err, size_t errlen);
void an_wan_close(an_wan *w);

int an_wan_channels(const an_wan *w);   /* numbers the coder makes of a spot */
int an_wan_text_width(const an_wan *w); /* numbers in a row of text */
int an_wan_blocks(const an_wan *w);

/* What the model answers when it is shown `seen` at `time` (0 to 1000) with
 * this text, adapter included: out is the shape of seen. Returns 0 or -1. */
int an_wan_answer(an_wan *w, const float *seen, int frames, int height, int width, const float *text, int rows, double time, float *out);

/* How far the answer is from the right one, noise minus clean, when the model
 * is shown (1 - t) clean + t noise at time 1000 t: the mean of the squares. */
int an_wan_loss(an_wan *w, const an_wan_sample *s, double *loss);
/* One step of learning from it; loss is what it was before the step. */
int an_wan_step(an_wan *w, const an_wan_sample *s, double rate, double *loss);
/* Writes the adapter, whole or not at all, and beside it, as OUT.optimizer,
 * what the optimizer remembers, marked as made for this adapter: a file of
 * twice the adapter's size that only `from` reads. */
int an_wan_save(an_wan *w);
/* Steps of learning taken, those of the run it goes on from included. */
long an_wan_steps(const an_wan *w);
/* 0 when the adapter began as no change; 1 when it goes on from an adapter
 * alone, with an optimizer that begins anew; 2 when with what the optimizer
 * remembered as well. */
int an_wan_went_on(const an_wan *w);
/* After a -1: what went wrong. */
const char *an_wan_why(const an_wan *w);

/* For tests. The numbers that learn, in one row: for each block that learns,
 * for each of its ten matrices (among the places q, k, v, o; towards the text
 * q, k, v, o; the middle's first and second), A as [rank][in] and then B as
 * [rank][out]. And for the same row, how much the loss on this sample grows
 * when each of them does. */
float *an_wan_numbers(an_wan *w, size_t *n);
const float *an_wan_slope(an_wan *w, const an_wan_sample *s, double *loss);
/* Whether it keeps only what came into each block. */
int an_wan_remakes(const an_wan *w);

#endif
