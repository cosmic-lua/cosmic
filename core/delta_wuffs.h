/* The C of core/delta.wuffs: do not edit it;
 * [`bin/wuffs-parsers`] writes it again.
 * wuffs-c 0.4.0-alpha.13
 * sha256 074c94ac92c3fa48ef1059df30a9816e8b337b17212a6dd9e0242cbf794d4c1b */

#pragma clang system_header
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)

#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__DELTA

#ifndef WUFFS_INCLUDE_GUARD__DELTA
#define WUFFS_INCLUDE_GUARD__DELTA

#if defined(WUFFS_IMPLEMENTATION) && !defined(WUFFS_CONFIG__MODULES)
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__DELTA
#define WUFFS_NONMONOLITHIC
#endif

#include "wuffs.h"

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING ABOVE.

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__DELTA) || defined(WUFFS_NONMONOLITHIC)

// ---------------- Status Codes

extern const char wuffs_delta__error__base_size_mismatch[];
extern const char wuffs_delta__error__result_too_large[];
extern const char wuffs_delta__error__copy_runs_past_its_end[];
extern const char wuffs_delta__error__insert_runs_past_its_end[];
extern const char wuffs_delta__error__copies_past_its_base[];
extern const char wuffs_delta__error__holds_a_reserved_opcode[];
extern const char wuffs_delta__error__result_larger_than_it_says[];
extern const char wuffs_delta__error__result_size_mismatch[];

// ---------------- Public Consts

// ---------------- Struct Declarations

typedef struct wuffs_delta__applier__struct wuffs_delta__applier;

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
  wuffs_delta__applier__initialize(
      wuffs_delta__applier* self,
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options);

  size_t
  sizeof__wuffs_delta__applier(void);

  // ---------------- Allocs

  // These functions allocate and initialize Wuffs structs. They return NULL if
  // memory allocation fails. If they return non-NULL, there is no need to call
  // wuffs_foo__bar__initialize, but the caller is responsible for eventually
  // calling free on the returned pointer. That pointer is effectively a C++
  // std::unique_ptr<T, wuffs_unique_ptr_deleter>.

  wuffs_delta__applier*
  wuffs_delta__applier__alloc(void);

  // ---------------- Upcasts

  // ---------------- Public Function Prototypes

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_delta__applier__result_size(
      const wuffs_delta__applier* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_delta__applier__start(
      wuffs_delta__applier* self,
      wuffs_base__slice_u8 a_delta,
      uint64_t a_base_size,
      uint64_t a_most);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_delta__applier__apply(
      wuffs_delta__applier* self,
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_old,
      wuffs_base__slice_u8 a_delta);

#ifdef __cplusplus
}  // extern "C"
#endif

// ---------------- Struct Definitions

// These structs' fields, and the sizeof them, are private implementation
// details that aren't guaranteed to be stable across Wuffs versions.
//
// See https://en.wikipedia.org/wiki/Opaque_pointer#C

#if defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

struct wuffs_delta__applier__struct {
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

    uint64_t f_f_at;
    uint64_t f_f_result_size;
  } private_impl;

#ifdef __cplusplus
#if defined(WUFFS_BASE__HAVE_UNIQUE_PTR)
  using unique_ptr = std::unique_ptr<wuffs_delta__applier, wuffs_unique_ptr_deleter>;

  // On failure, the alloc_etc functions return nullptr. They don't throw.

  static inline unique_ptr
  alloc() {
    return unique_ptr(wuffs_delta__applier__alloc());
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
  wuffs_delta__applier__struct() = delete;
  wuffs_delta__applier__struct(const wuffs_delta__applier__struct&) = delete;
  wuffs_delta__applier__struct& operator=(
      const wuffs_delta__applier__struct&) = delete;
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
    return wuffs_delta__applier__initialize(
        this, sizeof_star_self, wuffs_version, options);
  }

  inline uint64_t
  result_size() const {
    return wuffs_delta__applier__result_size(this);
  }

  inline wuffs_base__status
  start(
      wuffs_base__slice_u8 a_delta,
      uint64_t a_base_size,
      uint64_t a_most) {
    return wuffs_delta__applier__start(this, a_delta, a_base_size, a_most);
  }

  inline wuffs_base__status
  apply(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_old,
      wuffs_base__slice_u8 a_delta) {
    return wuffs_delta__applier__apply(this, a_dst, a_old, a_delta);
  }

#endif  // __cplusplus
};  // struct wuffs_delta__applier__struct

#endif  // defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__DELTA) || defined(WUFFS_NONMONOLITHIC)

// ‼ WUFFS C HEADER ENDS HERE.
#ifdef WUFFS_IMPLEMENTATION

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__DELTA)

// ---------------- Status Codes Implementations

const char wuffs_delta__error__base_size_mismatch[] = "#delta: base size mismatch";
const char wuffs_delta__error__result_too_large[] = "#delta: result too large";
const char wuffs_delta__error__copy_runs_past_its_end[] = "#delta: copy runs past its end";
const char wuffs_delta__error__insert_runs_past_its_end[] = "#delta: insert runs past its end";
const char wuffs_delta__error__copies_past_its_base[] = "#delta: copies past its base";
const char wuffs_delta__error__holds_a_reserved_opcode[] = "#delta: holds a reserved opcode";
const char wuffs_delta__error__result_larger_than_it_says[] = "#delta: result larger than it says";
const char wuffs_delta__error__result_size_mismatch[] = "#delta: result size mismatch";

// ---------------- Private Consts

// ---------------- Private Initializer Prototypes

// ---------------- Private Function Prototypes

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_delta__applier__size (
    wuffs_delta__applier* self,
    wuffs_base__slice_u8 a_delta);

// ---------------- VTables

// ---------------- Initializer Implementations

wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
wuffs_delta__applier__initialize (
    wuffs_delta__applier* self,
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

wuffs_delta__applier*
wuffs_delta__applier__alloc (void) {
  wuffs_delta__applier* x =
      (wuffs_delta__applier*)(calloc(1, sizeof(wuffs_delta__applier)));
  if (!x) {
    return NULL;
  }
  if (wuffs_delta__applier__initialize(
      x, sizeof(wuffs_delta__applier), WUFFS_VERSION, WUFFS_INITIALIZE__ALREADY_ZEROED).repr) {
    free(x);
    return NULL;
  }
  return x;
}

size_t
sizeof__wuffs_delta__applier (void) {
  return sizeof(wuffs_delta__applier);
}

// ---------------- Function Implementations

// -------- func delta.applier.result_size

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_delta__applier__result_size (
    const wuffs_delta__applier* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_result_size;
}

// -------- func delta.applier.size

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_delta__applier__size (
    wuffs_delta__applier* self,
    wuffs_base__slice_u8 a_delta) {
  uint64_t v_value = 0;
  uint32_t v_shift = 0;
  uint8_t v_c = 0;

  while (true) {
    if (self->private_impl.f_f_at >= ((uint64_t)(a_delta.len))) {
      return 18446744073709551615u;
    }
    v_c = a_delta.ptr[self->private_impl.f_f_at];
    self->private_impl.f_f_at += 1u;
    v_value |= ((uint64_t)(((uint64_t)(((uint8_t)(v_c & 127u)))) << v_shift));
    if ((v_c < 128u) || (v_shift > 49u)) {
      break;
    }
    v_shift += 7u;
  }
  return v_value;
}

// -------- func delta.applier.start

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_delta__applier__start (
    wuffs_delta__applier* self,
    wuffs_base__slice_u8 a_delta,
    uint64_t a_base_size,
    uint64_t a_most) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  uint64_t v_size = 0;

  self->private_impl.f_f_at = 0u;
  v_size = wuffs_delta__applier__size(self, a_delta);
  if (v_size != a_base_size) {
    return wuffs_base__make_status(wuffs_delta__error__base_size_mismatch);
  }
  v_size = wuffs_delta__applier__size(self, a_delta);
  if (v_size > a_most) {
    return wuffs_base__make_status(wuffs_delta__error__result_too_large);
  }
  self->private_impl.f_f_result_size = v_size;
  return wuffs_base__make_status(NULL);
}

// -------- func delta.applier.apply

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_delta__applier__apply (
    wuffs_delta__applier* self,
    wuffs_base__slice_u8 a_dst,
    wuffs_base__slice_u8 a_old,
    wuffs_base__slice_u8 a_delta) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  wuffs_base__slice_u8 v_d = {0};
  wuffs_base__slice_u8 v_s = {0};
  wuffs_base__slice_u8 v_to = {0};
  wuffs_base__slice_u8 v_from = {0};
  uint32_t v_op = 0;
  uint32_t v_bit = 0;
  uint64_t v_offset = 0;
  uint64_t v_size = 0;

  v_d = a_dst;
  if (self->private_impl.f_f_at <= ((uint64_t)(a_delta.len))) {
    v_s = wuffs_base__slice_u8__subslice_i(a_delta, self->private_impl.f_f_at);
  }
  while (((uint64_t)(v_s.len)) >= 1u) {
    v_op = ((uint32_t)(v_s.ptr[0u]));
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    if (v_op >= 128u) {
      v_offset = 0u;
      v_size = 0u;
      v_bit = 0u;
      while (v_bit < 7u) {
        if (((v_op >> v_bit) & 1u) != 0u) {
          if (((uint64_t)(v_s.len)) < 1u) {
            return wuffs_base__make_status(wuffs_delta__error__copy_runs_past_its_end);
          }
          if (v_bit < 4u) {
            v_offset |= (((uint64_t)(v_s.ptr[0u])) << (8u * v_bit));
          } else {
            v_size |= (((uint64_t)(v_s.ptr[0u])) << (8u * (v_bit - 4u)));
          }
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
        }
        v_bit += 1u;
      }
      if (v_size == 0u) {
        v_size = 65536u;
      }
      if (v_offset > ((uint64_t)(a_old.len))) {
        return wuffs_base__make_status(wuffs_delta__error__copies_past_its_base);
      }
      v_from = wuffs_base__slice_u8__subslice_i(a_old, v_offset);
      if (v_size > ((uint64_t)(v_from.len))) {
        return wuffs_base__make_status(wuffs_delta__error__copies_past_its_base);
      }
      v_from = wuffs_base__slice_u8__subslice_j(v_from, v_size);
    } else if (v_op != 0u) {
      v_size = ((uint64_t)(v_op));
      if (v_size > ((uint64_t)(v_s.len))) {
        return wuffs_base__make_status(wuffs_delta__error__insert_runs_past_its_end);
      }
      v_from = wuffs_base__slice_u8__subslice_j(v_s, v_size);
      v_s = wuffs_base__slice_u8__subslice_i(v_s, v_size);
    } else {
      return wuffs_base__make_status(wuffs_delta__error__holds_a_reserved_opcode);
    }
    if (v_size > ((uint64_t)(v_d.len))) {
      return wuffs_base__make_status(wuffs_delta__error__result_larger_than_it_says);
    }
    v_to = v_d;
    v_d = wuffs_base__slice_u8__subslice_i(v_d, v_size);
    wuffs_private_impl__slice_u8__copy_from_slice(v_to, v_from);
  }
  if (((uint64_t)(v_d.len)) > 0u) {
    return wuffs_base__make_status(wuffs_delta__error__result_size_mismatch);
  }
  return wuffs_base__make_status(NULL);
}

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__DELTA)

#endif  // WUFFS_IMPLEMENTATION

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING BELOW.

#endif  // WUFFS_INCLUDE_GUARD__DELTA

#pragma clang attribute pop
