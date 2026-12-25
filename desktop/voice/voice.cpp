// The engine that writes down what a person says, with no company: transcribe.cpp with the model Moonshine, on one thread.
// The page hands it the model's bytes and the sound's samples; it opens no file. `build.sh` makes it.
#include "transcribe.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>

#define OUT(name) extern "C" __attribute__((export_name(name)))

static transcribe_model *model;
static transcribe_session *session;
static void *file;
static size_t length;
static std::string said;

// Moonshine leaves words out of a sound of more than about half a minute, so a longer one is cut where it is most quiet.
static const int RATE = 16000, STEP = RATE / 10, GAP = 3 * STEP, LEAST = 8 * RATE, MOST = 16 * RATE;
// It makes words up for a sound with nothing in it: one whose loudest tenth of a second is below this is not heard.
static const float QUIET = 0.0015f;

static float loud(const float *pcm, int n) {
  float sum = 0;
  for (int i = 0; i < n; i++) sum += pcm[i] * pcm[i];
  return sqrtf(sum / n);
}

static bool quiet(const float *pcm, int n) {
  for (int at = 0; at + STEP <= n; at += STEP) if (loud(pcm + at, STEP) >= QUIET) return false;
  return true;
}

// How many of the `n` samples that are left go into the next part.
static int part(const float *pcm, int n) {
  if (n <= MOST) return n;
  int best = LEAST;
  float least = INFINITY;
  for (int at = LEAST; at + GAP <= MOST; at += STEP) {
    float one = loud(pcm + at, GAP);
    if (one < least) { least = one; best = at + GAP / 2; }
  }
  return best;
}

// What the engine opens in place of any file: see shim.h.
extern "C" FILE *voice_model(void) { return fmemopen(file, length, "rb"); }

OUT("room") void *room(size_t n) { return malloc(n); }

// Reads the model, `n` bytes that `room` gave, which are then free. Says whether it did.
OUT("load") int load(void *bytes, size_t n) {
  file = bytes; length = n;
  if (transcribe_init_backends_default() != TRANSCRIBE_OK) return 0;
  transcribe_model_load_params how;
  transcribe_model_load_params_init(&how);
  how.backend = TRANSCRIBE_BACKEND_CPU; how.no_mmap = true;
  transcribe_session_params with;
  transcribe_session_params_init(&with);
  with.n_threads = 1;
  int ok = transcribe_model_load_file("model", &how, &model) == TRANSCRIBE_OK && transcribe_session_init(model, &with, &session) == TRANSCRIBE_OK;
  free(bytes);
  return ok;
}

// The words in `n` samples, 16,000 a second, as UTF-8 that ends in a zero, or null where the engine failed.
OUT("hear") const char *hear(const float *pcm, int n) {
  said.clear();
  for (int at = 0, size; at < n; at += size) {
    size = part(pcm + at, n - at);
    if (quiet(pcm + at, size)) continue;
    transcribe_run_params run;
    transcribe_run_params_init(&run);
    transcribe_status how = transcribe_run(session, pcm + at, size, &run);
    // Where it stopped before the end, as at a word that comes again and again, it has the words until then.
    if (how != TRANSCRIBE_OK && how != TRANSCRIBE_ERR_OUTPUT_TRUNCATED && how != TRANSCRIBE_ERR_OUTPUT_REPETITION) return nullptr;
    const char *words = transcribe_full_text(session);
    if (*words && !said.empty()) said += ' ';
    said += words;
  }
  return said.c_str();
}

// What the build leaves out: models in the form of whisper.cpp; and the end of a thread, of which there is one.
namespace transcribe {
#define NO_MODEL(kind) namespace kind { \
  transcribe_status load_from_bin_header(const char *, transcribe_model **) { return TRANSCRIBE_ERR_NOT_IMPLEMENTED; } \
  transcribe_status load_from_bin_weights(const transcribe_model_load_params *, transcribe_model *) { return TRANSCRIBE_ERR_NOT_IMPLEMENTED; } }
NO_MODEL(whisper)
NO_MODEL(silero_vad)
}
extern "C" int __cxa_thread_atexit(void (*)(void *), void *, void *) { return 0; }
