/* Seals the image of a machine by XChaCha20-Poly1305, as core/sealed_vfs.c
 * seals a database. Only the two primitives are AWS-LC's, so that an app links
 * no whole library of it for this.
 *
 * Each image has a random salt, by which its own key is made from the app's.
 * Each piece of it is then sealed by its number, so that none passes for
 * another one, or for one of an older image. */

#include "inside.h"

#include <string.h>

#include <openssl/chacha.h>
#include <openssl/poly1305.h>

/* hchacha20 is in no public header of AWS-LC (crypto/chacha/internal.h). */
void CRYPTO_hchacha20 (uint8_t out[32], const uint8_t key[32], const uint8_t nonce[16]);

void host_seal_key (uint8_t own[SEAL_KEY], const uint8_t key[SEAL_KEY], const uint8_t salt[SEAL_SALT]) { CRYPTO_hchacha20(own, key, salt); }

static void nonce_of (uint8_t nonce[12], uint64_t number) {
  memset(nonce, 0, 12);
  memcpy(nonce + 4, &number, sizeof number);
}

/* Writes the tag of the `size` sealed bytes at `data`, as RFC 8439 has it with
 * no other data. */
static void tags (uint8_t tag[SEAL_TAG], const uint8_t own[SEAL_KEY], const uint8_t nonce[12], const uint8_t *data, size_t size) {
  static const uint8_t none[32];
  uint8_t once[32];
  poly1305_state state;
  uint64_t sizes[2] = { 0, size };
  CRYPTO_chacha_20(once, none, sizeof once, own, nonce, 0);
  CRYPTO_poly1305_init(&state, once);
  CRYPTO_poly1305_update(&state, data, size);
  CRYPTO_poly1305_update(&state, none, (16 - size % 16) % 16);
  CRYPTO_poly1305_update(&state, (const uint8_t *)sizes, sizeof sizes);
  CRYPTO_poly1305_finish(&state, tag);
}

void host_seal (const uint8_t own[SEAL_KEY], uint64_t number, uint8_t *to, const void *from, size_t size) {
  uint8_t nonce[12];
  nonce_of(nonce, number);
  CRYPTO_chacha_20(to, from, size, own, nonce, 1);
  tags(to + size, own, nonce, to, size);
}

static bool whole (const uint8_t own[SEAL_KEY], const uint8_t nonce[12], const uint8_t *from, size_t size, const uint8_t was[SEAL_TAG]) {
  uint8_t tag[SEAL_TAG], differs = 0;
  tags(tag, own, nonce, from, size);
  for (size_t i = 0; i < SEAL_TAG; i++) differs |= tag[i] ^ was[i];
  return differs == 0;
}

bool host_sealed (const uint8_t own[SEAL_KEY], uint64_t number, const uint8_t *from, size_t size) {
  uint8_t nonce[12];
  nonce_of(nonce, number);
  return whole(own, nonce, from, size, from + size);
}

bool host_unseal (const uint8_t own[SEAL_KEY], uint64_t number, void *to, const uint8_t *from, size_t size) {
  uint8_t nonce[12], tag[SEAL_TAG];
  nonce_of(nonce, number);
  /* `from` is the file, which may change between two reads. */
  memcpy(to, from, size);
  memcpy(tag, from + size, sizeof tag);
  if (!whole(own, nonce, to, size, tag)) return false;
  CRYPTO_chacha_20(to, to, size, own, nonce, 1);
  return true;
}
