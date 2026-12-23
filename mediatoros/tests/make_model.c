/* make_model FILE [TOKENS [KIND [WINDOW [plain]]]]: writes the tiny model of
 * tiny_model.h, with its numbers stored as 4 bits each and room for pieces of
 * 512 tokens, for the checks of the command. TOKENS is how many tokens it
 * knows; KIND what it says it is instead of qwen3, and is built as, where it
 * is a kind the engine knows; with a WINDOW above 0 it has four blocks, and
 * every other one looks back only so many tokens; below 0 it has eight, and
 * does not say which look back, which means all but the sixth; with "plain"
 * the same numbers are stored as 32-bit floats.
 *
 * llama.cpp loads these files too, so they also serve to hold the engine
 * against it: see HANDOFF.md. */
#include "tiny_model.h"

int main(int argc, char **argv)
{
    model m = {AN_GGUF_Q4_0, NULL, NULL, NULL, NULL, NULL, 512, 0, 0, 0, 0, 0, 0, NULL, 0, 0, NULL, 0};
    if (argc < 2) return 2;
    m.vocab = argc > 2 ? atoi(argv[2]) : 257;
    if (argc > 3) m.arch = argv[3];
    if (argc > 4 && atoi(argv[4]) != 0) m.window = atoi(argv[4]), m.layers = m.window > 0 ? SOME_LAYERS : MOST_LAYERS;
    if (argc > 5 && strcmp(argv[5], "plain") == 0) m.type = AN_GGUF_F32;
    if (m.arch && strcmp(m.arch, "smollm3") == 0) m.layers = SOME_LAYERS; /* or no block of it would be without places */
    (void)rnd, (void)tiny_window;
    return m.vocab < 2 || write_model(argv[1], &m) != 0;
}
