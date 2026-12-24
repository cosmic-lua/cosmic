/* The cipher of a page's private files (core/wasm/host.mjs), for a host that
 * has the bytes of a file and must seal them with no wait: the browser's own
 * ciphers answer later. The host fills the box and calls one of the two. */

#include "compat.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include <openssl/aead.h>

/* As host.mjs lays it out: the key, a nonce used once, the words the seal
 * is bound to, then up to a block and its tag, sealed or opened in place. */
struct cosmic_wasm_box {
  uint8_t key[32];
  uint8_t nonce[24];
  uint8_t bound[25];
  uint8_t data[4096 + 16];
};
extern struct cosmic_wasm_box cosmic_wasm_sealed;
struct cosmic_wasm_box cosmic_wasm_sealed;

static bool sealed (bool open, size_t length) {
  struct cosmic_wasm_box *box = &cosmic_wasm_sealed;
  const EVP_AEAD *cipher = EVP_aead_xchacha20_poly1305();
  EVP_AEAD_CTX context;
  size_t made = 0;
  if (length > sizeof box->data ||
      !EVP_AEAD_CTX_init(&context, cipher, box->key, sizeof box->key, EVP_AEAD_DEFAULT_TAG_LENGTH, NULL))
    return false;
  int done = open ? EVP_AEAD_CTX_open(&context, box->data, &made, sizeof box->data, box->nonce, sizeof box->nonce,
                                      box->data, length, box->bound, sizeof box->bound)
                  : EVP_AEAD_CTX_seal(&context, box->data, &made, sizeof box->data, box->nonce, sizeof box->nonce,
                                      box->data, length, box->bound, sizeof box->bound);
  EVP_AEAD_CTX_cleanup(&context);
  return done == 1;
}

/* Seals `length` bytes, at most a block, which gain a tag of 16; and opens
 * as many with their tag: whether it could. */
int cosmic_wasm_seal (size_t length);
int cosmic_wasm_seal (size_t length) { return sealed(false, length); }
int cosmic_wasm_open (size_t length);
int cosmic_wasm_open (size_t length) { return sealed(true, length); }
