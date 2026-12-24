/* The C of core/chunks.wuffs: do not edit it;
 * [`bin/wuffs-parsers`] writes it again.
 * wuffs-c 0.4.0-alpha.13
 * sha256 e4c221bed4dd2ac039b7e69756f4ecb90c1755bb57308f3053e06c5f1c49f4e8 */

#pragma clang system_header
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)

#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__CHUNKS

#ifndef WUFFS_INCLUDE_GUARD__CHUNKS
#define WUFFS_INCLUDE_GUARD__CHUNKS

#if defined(WUFFS_IMPLEMENTATION) && !defined(WUFFS_CONFIG__MODULES)
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__CHUNKS
#define WUFFS_NONMONOLITHIC
#endif

#include "wuffs.h"

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING ABOVE.

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__CHUNKS) || defined(WUFFS_NONMONOLITHIC)

// ---------------- Status Codes

// ---------------- Public Consts

// ---------------- Struct Declarations

typedef struct wuffs_chunks__joiner__struct wuffs_chunks__joiner;

#ifdef __cplusplus
extern "C" {
#endif

  // ---------------- Public Initializer Prototypes

  // For any given "wuffs_foo__bar* self", "wuffs_foo__bar__initialize(self,
  // etc)" should be called before any other "wuffs_foo__bar__xxx(self, etc)".
  //
  // Pass sizeof(*self) and WUFFS_VERSION for sizeof_star_self and wuffs_version.
  // Pass 0 (or some combination of WUFFS_INITIALIZE__XXX) for options.

  wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
  wuffs_chunks__joiner__initialize(
      wuffs_chunks__joiner* self,
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options);

  size_t
  sizeof__wuffs_chunks__joiner(void);

  // ---------------- Allocs

  // These functions allocate and initialize Wuffs structs. They return NULL if
  // memory allocation fails. If they return non-NULL, there is no need to call
  // wuffs_foo__bar__initialize, but the caller is responsible for eventually
  // calling free on the returned pointer. That pointer is effectively a C++
  // std::unique_ptr<T, wuffs_unique_ptr_deleter>.

  wuffs_chunks__joiner*
  wuffs_chunks__joiner__alloc(void);

  // ---------------- Upcasts

  // ---------------- Public Function Prototypes

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_chunks__joiner__joined(
      const wuffs_chunks__joiner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_chunks__joiner__taken(
      const wuffs_chunks__joiner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_chunks__joiner__measure(
      wuffs_chunks__joiner* self,
      wuffs_base__slice_u8 a_src,
      uint64_t a_most);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_chunks__joiner__join(
      wuffs_chunks__joiner* self,
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src);

#ifdef __cplusplus
}  // extern "C"
#endif

// ---------------- Struct Definitions

// These structs' fields, and the sizeof them, are private implementation
// details that aren't guaranteed to be stable across Wuffs versions.
//
// See https://en.wikipedia.org/wiki/Opaque_pointer#C

#if defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

struct wuffs_chunks__joiner__struct {
  // Do not access the private_impl's or private_data's fields directly. There
  // is no API/ABI compatibility or safety guarantee if you do so. Instead, use
  // the wuffs_foo__bar__baz functions.
  //
  // It is a struct, not a struct*, so that the outermost wuffs_foo__bar struct
  // can be stack allocated when WUFFS_IMPLEMENTATION is defined.

  struct {
    uint32_t magic;
    uint32_t active_coroutine;
    wuffs_base__vtable null_vtable;

    uint32_t f_f_size;
    uint64_t f_f_line;
    uint64_t f_f_joined;
    uint64_t f_f_taken;
  } private_impl;

#ifdef __cplusplus
#if defined(WUFFS_BASE__HAVE_UNIQUE_PTR)
  using unique_ptr = std::unique_ptr<wuffs_chunks__joiner, wuffs_unique_ptr_deleter>;

  // On failure, the alloc_etc functions return nullptr. They don't throw.

  static inline unique_ptr
  alloc() {
    return unique_ptr(wuffs_chunks__joiner__alloc());
  }
#endif  // defined(WUFFS_BASE__HAVE_UNIQUE_PTR)

#if defined(WUFFS_BASE__HAVE_EQ_DELETE) && !defined(WUFFS_IMPLEMENTATION)
  // Disallow constructing or copying an object via standard C++ mechanisms,
  // e.g. the "new" operator, as this struct is intentionally opaque. Its total
  // size and field layout is not part of the public, stable, memory-safe API.
  // Use malloc or memcpy and the sizeof__wuffs_foo__bar function instead, and
  // call wuffs_foo__bar__baz methods (which all take a "this"-like pointer as
  // their first argument) rather than tweaking bar.private_impl.qux fields.
  //
  // In C, we can just leave wuffs_foo__bar as an incomplete type (unless
  // WUFFS_IMPLEMENTATION is #define'd). In C++, we define a complete type in
  // order to provide convenience methods. These forward on "this", so that you
  // can write "bar->baz(etc)" instead of "wuffs_foo__bar__baz(bar, etc)".
  wuffs_chunks__joiner__struct() = delete;
  wuffs_chunks__joiner__struct(const wuffs_chunks__joiner__struct&) = delete;
  wuffs_chunks__joiner__struct& operator=(
      const wuffs_chunks__joiner__struct&) = delete;
#endif  // defined(WUFFS_BASE__HAVE_EQ_DELETE) && !defined(WUFFS_IMPLEMENTATION)

#if !defined(WUFFS_IMPLEMENTATION)
  // As above, the size of the struct is not part of the public API, and unless
  // WUFFS_IMPLEMENTATION is #define'd, this struct type T should be heap
  // allocated, not stack allocated. Its size is not intended to be known at
  // compile time, but it is unfortunately divulged as a side effect of
  // defining C++ convenience methods. Use "sizeof__T()", calling the function,
  // instead of "sizeof T", invoking the operator. To make the two values
  // different, so that passing the latter will be rejected by the initialize
  // function, we add an arbitrary amount of dead weight.
  uint8_t dead_weight[123000000];  // 123 MB.
#endif  // !defined(WUFFS_IMPLEMENTATION)

  inline wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
  initialize(
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options) {
    return wuffs_chunks__joiner__initialize(
        this, sizeof_star_self, wuffs_version, options);
  }

  inline uint64_t
  joined() const {
    return wuffs_chunks__joiner__joined(this);
  }

  inline uint64_t
  taken() const {
    return wuffs_chunks__joiner__taken(this);
  }

  inline wuffs_base__empty_struct
  measure(
      wuffs_base__slice_u8 a_src,
      uint64_t a_most) {
    return wuffs_chunks__joiner__measure(this, a_src, a_most);
  }

  inline wuffs_base__empty_struct
  join(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src) {
    return wuffs_chunks__joiner__join(this, a_dst, a_src);
  }

#endif  // __cplusplus
};  // struct wuffs_chunks__joiner__struct

#endif  // defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__CHUNKS) || defined(WUFFS_NONMONOLITHIC)

// ‼ WUFFS C HEADER ENDS HERE.
#ifdef WUFFS_IMPLEMENTATION

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__CHUNKS)

// ---------------- Status Codes Implementations

// ---------------- Private Consts

// ---------------- Private Initializer Prototypes

// ---------------- Private Function Prototypes

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__empty_struct
wuffs_chunks__joiner__next (
    wuffs_chunks__joiner* self,
    wuffs_base__slice_u8 a_src);

// ---------------- VTables

// ---------------- Initializer Implementations

wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
wuffs_chunks__joiner__initialize (
    wuffs_chunks__joiner* self,
    size_t sizeof_star_self,
    uint64_t wuffs_version,
    uint32_t options){
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (sizeof(*self) != sizeof_star_self) {
    return wuffs_base__make_status(wuffs_base__error__bad_sizeof_receiver);
  }
  if (((wuffs_version >> 32) != WUFFS_VERSION_MAJOR) ||
      (((wuffs_version >> 16) & 0xFFFF) > WUFFS_VERSION_MINOR)) {
    return wuffs_base__make_status(wuffs_base__error__bad_wuffs_version);
  }

  if ((options & WUFFS_INITIALIZE__ALREADY_ZEROED) != 0) {
    // The whole point of this if-check is to detect an uninitialized *self.
    // We disable the warning on GCC. Clang-5.0 does not have this warning.
#if !defined(__clang__) && defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wmaybe-uninitialized"
#endif
    if (self->private_impl.magic != 0) {
      return wuffs_base__make_status(wuffs_base__error__initialize_falsely_claimed_already_zeroed);
    }
#if !defined(__clang__) && defined(__GNUC__)
#pragma GCC diagnostic pop
#endif
  } else {
    if ((options & WUFFS_INITIALIZE__LEAVE_INTERNAL_BUFFERS_UNINITIALIZED) == 0) {
      memset(self, 0, sizeof(*self));
      options |= WUFFS_INITIALIZE__ALREADY_ZEROED;
    } else {
      memset(&(self->private_impl), 0, sizeof(self->private_impl));
    }
  }

  self->private_impl.magic = WUFFS_BASE__MAGIC;
  return wuffs_base__make_status(NULL);
}

wuffs_chunks__joiner*
wuffs_chunks__joiner__alloc (void) {
  wuffs_chunks__joiner* x =
      (wuffs_chunks__joiner*)(calloc(1, sizeof(wuffs_chunks__joiner)));
  if (!x) {
    return NULL;
  }
  if (wuffs_chunks__joiner__initialize(
      x, sizeof(wuffs_chunks__joiner), WUFFS_VERSION, WUFFS_INITIALIZE__ALREADY_ZEROED).repr) {
    free(x);
    return NULL;
  }
  return x;
}

size_t
sizeof__wuffs_chunks__joiner (void) {
  return sizeof(wuffs_chunks__joiner);
}

// ---------------- Function Implementations

// -------- func chunks.joiner.joined

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_chunks__joiner__joined (
    const wuffs_chunks__joiner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_joined;
}

// -------- func chunks.joiner.taken

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_chunks__joiner__taken (
    const wuffs_chunks__joiner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_taken;
}

// -------- func chunks.joiner.next

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__empty_struct
wuffs_chunks__joiner__next (
    wuffs_chunks__joiner* self,
    wuffs_base__slice_u8 a_src) {
  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  uint32_t v_size = 0;
  uint64_t v_digits = 0;
  uint64_t v_n = 0;

  self->private_impl.f_f_size = 0u;
  self->private_impl.f_f_line = 0u;
  v_s = a_src;
  while ((v_digits < 7u) && (((uint64_t)(v_s.len)) >= 1u)) {
    v_c = v_s.ptr[0u];
    if ((v_c >= 48u) && (v_c <= 57u)) {
      v_c = ((uint8_t)(v_c & 15u));
    } else if ((((uint8_t)(v_c | 32u)) >= 97u) && (((uint8_t)(v_c | 32u)) <= 102u)) {
      v_c = ((uint8_t)(((uint8_t)(v_c & 7u)) + 9u));
    } else {
      break;
    }
    v_size = (((v_size << 4u) | ((uint32_t)(v_c))) & 268435455u);
    if (v_size == 0u) {
      return wuffs_base__make_empty_struct();
    }
    v_digits += 1u;
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  if ((v_size == 0u) || (((uint64_t)(v_s.len)) < 2u)) {
    return wuffs_base__make_empty_struct();
  }
  if ((v_s.ptr[0u] != 13u) || (v_s.ptr[1u] != 10u)) {
    return wuffs_base__make_empty_struct();
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
  v_n = ((uint64_t)(v_size));
  if (v_n > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_empty_struct();
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  if (((uint64_t)(v_s.len)) < 2u) {
    return wuffs_base__make_empty_struct();
  }
  if ((v_s.ptr[0u] != 13u) || (v_s.ptr[1u] != 10u)) {
    return wuffs_base__make_empty_struct();
  }
  self->private_impl.f_f_size = v_size;
  self->private_impl.f_f_line = (v_digits + 2u);
  return wuffs_base__make_empty_struct();
}

// -------- func chunks.joiner.measure

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_chunks__joiner__measure (
    wuffs_chunks__joiner* self,
    wuffs_base__slice_u8 a_src,
    uint64_t a_most) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }

  wuffs_base__slice_u8 v_s = {0};
  uint64_t v_n = 0;
  uint64_t v_size = 0;

  self->private_impl.f_f_joined = 0u;
  self->private_impl.f_f_taken = 0u;
  v_s = a_src;
  while (true) {
    wuffs_chunks__joiner__next(self, v_s);
    v_size = ((uint64_t)(self->private_impl.f_f_size));
    if ((v_size == 0u) || (self->private_impl.f_f_joined > a_most)) {
      break;
    }
    if (v_size > ((uint64_t)(a_most - self->private_impl.f_f_joined))) {
      break;
    }
    v_n = ((self->private_impl.f_f_line + v_size) + 2u);
    if (v_n > ((uint64_t)(v_s.len))) {
      break;
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
    self->private_impl.f_f_joined += v_size;
    self->private_impl.f_f_taken += v_n;
  }
  return wuffs_base__make_empty_struct();
}

// -------- func chunks.joiner.join

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_chunks__joiner__join (
    wuffs_chunks__joiner* self,
    wuffs_base__slice_u8 a_dst,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }

  wuffs_base__slice_u8 v_s = {0};
  wuffs_base__slice_u8 v_d = {0};
  uint64_t v_n = 0;
  uint64_t v_size = 0;

  v_s = a_src;
  v_d = a_dst;
  while (true) {
    wuffs_chunks__joiner__next(self, v_s);
    v_size = ((uint64_t)(self->private_impl.f_f_size));
    v_n = self->private_impl.f_f_line;
    if ((v_size == 0u) || (v_n > ((uint64_t)(v_s.len)))) {
      break;
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
    if ((v_size > ((uint64_t)(v_s.len))) || (v_size > ((uint64_t)(v_d.len)))) {
      break;
    }
    wuffs_private_impl__slice_u8__copy_from_slice(v_d, wuffs_base__slice_u8__subslice_j(v_s, v_size));
    if (v_size > ((uint64_t)(v_d.len))) {
      break;
    }
    v_d = wuffs_base__slice_u8__subslice_i(v_d, v_size);
    v_n = (v_size + 2u);
    if (v_n > ((uint64_t)(v_s.len))) {
      break;
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  }
  return wuffs_base__make_empty_struct();
}

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__CHUNKS)

#endif  // WUFFS_IMPLEMENTATION

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING BELOW.

#endif  // WUFFS_INCLUDE_GUARD__CHUNKS

#pragma clang attribute pop
