/* Internal: the one compute kernel shared by the reference backend and the
 * microbenchmark, so the benchmark measures exactly what the backend runs. */
#ifndef MEDIATOROS_KERNEL_H
#define MEDIATOROS_KERNEL_H

/* Y[n x out] = X[n x in] * W + b, with W stored transposed as Wt[in x out]
 * (row k holds the weights leaving input k). The loop order reads each row
 * of Wt once per call and reuses it across the n tokens. */
void an_linear_f32(float *Y, const float *X, const float *Wt, const float *b, int n, int in, int out);

#endif
