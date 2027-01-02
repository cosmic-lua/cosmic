/* The kernels the vector functions, a corpus and a block score floats and
 * halves with. They are inline, as a call is a measurable share of the
 * scoring of a short vector. */

#ifndef COSMIC_VECTOR_KERNELS_H
#define COSMIC_VECTOR_KERNELS_H

#include <float.h>
#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* The functions are DETERMINISTIC and may back an expression index, so a
 * result must not depend on whether the compiler fused a*b+c into one
 * rounding. */
#pragma STDC FP_CONTRACT OFF

/* Whether every number of a vector is finite. It reads them all, with no
 * branch, so the compiler can check several at once: `nearest` asks it of
 * each centroid. */
static inline bool all_finite (const float *v, size_t n) {
  unsigned bad = 0;
  for (size_t i = 0; i < n; i++) bad |= !isfinite(v[i]);
  return bad == 0;
}

/* The kernels keep eight running sums, so the compiler can hold them in
 * vector registers without being allowed to reorder a float sum itself. */
#define LANES 8

/* For the steps between a scan's loop and its kernels, which run on every
 * row: the calls are a measurable share of a scan of short vectors. */
#define INLINE __attribute__((always_inline)) inline

static inline float sum_lanes (const float *s) {
  return ((s[0] + s[1]) + (s[2] + s[3])) + ((s[4] + s[5]) + (s[6] + s[7]));
}

static inline float dot (const float *a, const float *b, size_t n) {
  float s[LANES] = {0};
  size_t i = 0;
  for (; i + LANES <= n; i += LANES) {
    for (size_t k = 0; k < LANES; k++) s[k] += a[i + k] * b[i + k];
  }
  float total = sum_lanes(s);
  for (; i < n; i++) total += a[i] * b[i];
  return total;
}

static inline float squared_l2 (const float *a, const float *b, size_t n) {
  float s[LANES] = {0};
  size_t i = 0;
  for (; i + LANES <= n; i += LANES) {
    for (size_t k = 0; k < LANES; k++) {
      float d = a[i + k] - b[i + k];
      s[k] += d * d;
    }
  }
  float total = sum_lanes(s);
  for (; i < n; i++) {
    float d = a[i] - b[i];
    total += d * d;
  }
  return total;
}

static inline float l1 (const float *a, const float *b, size_t n) {
  float s[LANES] = {0};
  size_t i = 0;
  for (; i + LANES <= n; i += LANES) {
    for (size_t k = 0; k < LANES; k++) s[k] += fabsf(a[i + k] - b[i + k]);
  }
  float total = sum_lanes(s);
  for (; i < n; i++) total += fabsf(a[i] - b[i]);
  return total;
}

static inline void cosine_parts (const float *a, const float *b, size_t n,
                                 float *ab, float *aa, float *bb) {
  float sab[LANES] = {0}, saa[LANES] = {0}, sbb[LANES] = {0};
  size_t i = 0;
  for (; i + LANES <= n; i += LANES) {
    for (size_t k = 0; k < LANES; k++) {
      sab[k] += a[i + k] * b[i + k];
      saa[k] += a[i + k] * a[i + k];
      sbb[k] += b[i + k] * b[i + k];
    }
  }
  *ab = sum_lanes(sab);
  *aa = sum_lanes(saa);
  *bb = sum_lanes(sbb);
  for (; i < n; i++) {
    *ab += a[i] * b[i];
    *aa += a[i] * a[i];
    *bb += b[i] * b[i];
  }
}

/* The corpus's stored forms. A half is widened to a float in a register
 * and summed in the same eight lanes as above; the widening is exact, so
 * the sums are those of the floats the halves stand for. The lanes are
 * written as vectors: the loops above, with a half read in each, are
 * vectorized as eight scalar chains and shuffled into place.
 *
 * `half` is clang's `__fp16`, not `_Float16`, which clang refuses for
 * WebAssembly: it only stores a half, and any arithmetic on one is on the
 * float it widens to, which is all that is done here. */
typedef float lanes_f __attribute__((vector_size(LANES * sizeof(float))));
typedef __fp16 half;
typedef half lanes_h __attribute__((vector_size(LANES * sizeof(half))));

static inline float sum_vector (lanes_f v) {
  float s[LANES];
  memcpy(s, &v, sizeof s);
  return sum_lanes(s);
}

static inline lanes_f load_f (const float *p) {
  lanes_f v;
  memcpy(&v, p, sizeof v);
  return v;
}

/* TODO: once clang converts a vector of halves to floats for WebAssembly,
 * drop its branch: `__builtin_convertvector` widens them there as 16-bit
 * integers. Its loop is not for the other targets: for x86_64, clang breaks
 * it up into pairs in `cosmic_vector_stored_length`. */
static inline lanes_f load_h (const half *p) {
#if defined(__wasm__)
  float wide[LANES];
  for (size_t k = 0; k < LANES; k++) wide[k] = (float)p[k];
  return load_f(wide);
#else
  lanes_h h;
  memcpy(&h, p, sizeof h);
  return __builtin_convertvector(h, lanes_f);
#endif
}

static inline float dot_f16 (const half *a, const float *b, size_t n) {
  lanes_f s = {0};
  size_t i = 0;
  for (; i + LANES <= n; i += LANES) s += load_h(a + i) * load_f(b + i);
  float total = sum_vector(s);
  for (; i < n; i++) total += (float)a[i] * b[i];
  return total;
}

static inline float squared_l2_f16 (const half *a, const float *b, size_t n) {
  lanes_f s = {0};
  size_t i = 0;
  for (; i + LANES <= n; i += LANES) {
    lanes_f d = load_h(a + i) - load_f(b + i);
    s += d * d;
  }
  float total = sum_vector(s);
  for (; i < n; i++) {
    float d = (float)a[i] - b[i];
    total += d * d;
  }
  return total;
}

/* The same sums in double, for the vectors whose float sums leave the
 * range of a float: the squares of numbers past 1.8e19, or the products
 * and differences of numbers near FLT_MAX, are infinity (or, with their
 * signs mixed, not a number) in float, but ordinary doubles. They are
 * tried only after the float sums fail, so a scan of ordinary vectors
 * pays nothing for them; cold, so that they stay out of the way of a
 * scan's loop. */
__attribute__((cold, noinline, unused))
static double dot_wide (const float *a, const float *b, size_t n) {
  double total = 0.0;
  for (size_t i = 0; i < n; i++) total += (double)a[i] * (double)b[i];
  return total;
}

__attribute__((cold, noinline, unused))
static double squared_l2_wide (const float *a, const float *b, size_t n) {
  double total = 0.0;
  for (size_t i = 0; i < n; i++) {
    double d = (double)a[i] - (double)b[i];
    total += d * d;
  }
  return total;
}

__attribute__((cold, noinline, unused))
static double dot_f16_wide (const half *a, const float *b, size_t n) {
  double total = 0.0;
  for (size_t i = 0; i < n; i++) total += (double)(float)a[i] * (double)b[i];
  return total;
}

__attribute__((cold, noinline, unused))
static double squared_l2_f16_wide (const half *a, const float *b, size_t n) {
  double total = 0.0;
  for (size_t i = 0; i < n; i++) {
    double d = (double)(float)a[i] - (double)b[i];
    total += d * d;
  }
  return total;
}

/* Whether a corpus kernel's float sum is one to redo in double: it
 * overflowed (or, from infinities of mixed signs, is not a number), or
 * it is a subnormal, where products like 1e-30 * 1e-20 lost their
 * digits. A sum of exactly 0 is kept, unlike the SQL functions': it is
 * what an orthogonal or sparse row sums to, and redoing those measured
 * 3 to 130 times slower a scan of one-hot rows. It is wrong only where
 * every product underflowed, by at most 1e-45 a dimension, which a
 * cosine redoes (see `row_key` in vector.c). Three comparisons of the sum, which
 * scans of dense and of one-hot rows did not measure (within 4%, the
 * noise of the VM measured on, on every storage and metric). */
static inline bool lost (float sum) {
  float size = fabsf(sum);
  return !(size >= FLT_MIN && size <= FLT_MAX) && size != 0.0f;
}

/* Whether a cosine's float dot product of 0 may be products that all
 * underflowed and, divided by short lengths, not 0: where 1 over the
 * product of the lengths is past 1e30, the lost 1e-45s a dimension could
 * reach 1e-12. */
static inline bool short_zero (float product, float mine, float theirs) {
  return product == 0.0f && (double)mine * (double)theirs >= 1e30;
}

static inline double l1_wide (const float *a, const float *b, size_t n) {
  double total = 0.0;
  for (size_t i = 0; i < n; i++) total += fabs((double)a[i] - (double)b[i]);
  return total;
}

static inline int popcount64 (uint64_t x) {
  return __builtin_popcountll(x);
}

#endif
