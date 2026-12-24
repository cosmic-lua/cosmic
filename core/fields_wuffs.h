/* The C of core/fields.wuffs: do not edit it;
 * [`bin/wuffs-parsers`] writes it again.
 * wuffs-c 0.4.0-alpha.13
 * sha256 aad0ae1c7474f821aa495f0dd61247b5400b5feb007314450c138d879e5386a7 */

#pragma clang system_header
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)

#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__FIELDS

#ifndef WUFFS_INCLUDE_GUARD__FIELDS
#define WUFFS_INCLUDE_GUARD__FIELDS

#if defined(WUFFS_IMPLEMENTATION) && !defined(WUFFS_CONFIG__MODULES)
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__FIELDS
#define WUFFS_NONMONOLITHIC
#endif

#include "wuffs.h"

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING ABOVE.

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__FIELDS) || defined(WUFFS_NONMONOLITHIC)

// ---------------- Status Codes

// ---------------- Public Consts

// ---------------- Struct Declarations

typedef struct wuffs_fields__reader__struct wuffs_fields__reader;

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
  wuffs_fields__reader__initialize(
      wuffs_fields__reader* self,
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options);

  size_t
  sizeof__wuffs_fields__reader(void);

  // ---------------- Allocs

  // These functions allocate and initialize Wuffs structs. They return NULL if
  // memory allocation fails. If they return non-NULL, there is no need to call
  // wuffs_foo__bar__initialize, but the caller is responsible for eventually
  // calling free on the returned pointer. That pointer is effectively a C++
  // std::unique_ptr<T, wuffs_unique_ptr_deleter>.

  wuffs_fields__reader*
  wuffs_fields__reader__alloc(void);

  // ---------------- Upcasts

  // ---------------- Public Function Prototypes

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_fields__reader__line(
      const wuffs_fields__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_fields__reader__name(
      const wuffs_fields__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_fields__reader__end(
      const wuffs_fields__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_fields__reader__value(
      const wuffs_fields__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_fields__reader__read(
      wuffs_fields__reader* self,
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

struct wuffs_fields__reader__struct {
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

    uint64_t f_f_line;
    uint64_t f_f_name;
    uint64_t f_f_end;
    uint64_t f_f_value;
  } private_impl;

#ifdef __cplusplus
#if defined(WUFFS_BASE__HAVE_UNIQUE_PTR)
  using unique_ptr = std::unique_ptr<wuffs_fields__reader, wuffs_unique_ptr_deleter>;

  // On failure, the alloc_etc functions return nullptr. They don't throw.

  static inline unique_ptr
  alloc() {
    return unique_ptr(wuffs_fields__reader__alloc());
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
  wuffs_fields__reader__struct() = delete;
  wuffs_fields__reader__struct(const wuffs_fields__reader__struct&) = delete;
  wuffs_fields__reader__struct& operator=(
      const wuffs_fields__reader__struct&) = delete;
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
    return wuffs_fields__reader__initialize(
        this, sizeof_star_self, wuffs_version, options);
  }

  inline uint64_t
  line() const {
    return wuffs_fields__reader__line(this);
  }

  inline uint64_t
  name() const {
    return wuffs_fields__reader__name(this);
  }

  inline uint64_t
  end() const {
    return wuffs_fields__reader__end(this);
  }

  inline uint64_t
  value() const {
    return wuffs_fields__reader__value(this);
  }

  inline wuffs_base__empty_struct
  read(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src) {
    return wuffs_fields__reader__read(this, a_dst, a_src);
  }

#endif  // __cplusplus
};  // struct wuffs_fields__reader__struct

#endif  // defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__FIELDS) || defined(WUFFS_NONMONOLITHIC)

// ‼ WUFFS C HEADER ENDS HERE.
#ifdef WUFFS_IMPLEMENTATION

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__FIELDS)

// ---------------- Status Codes Implementations

// ---------------- Private Consts

static const uint8_t
WUFFS_FIELDS__LOWER[256] WUFFS_BASE__POTENTIALLY_UNUSED = {
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 33u, 0u, 35u, 36u, 37u, 38u, 39u,
  0u, 0u, 42u, 43u, 0u, 45u, 46u, 0u,
  48u, 49u, 50u, 51u, 52u, 53u, 54u, 55u,
  56u, 57u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 97u, 98u, 99u, 100u, 101u, 102u, 103u,
  104u, 105u, 106u, 107u, 108u, 109u, 110u, 111u,
  112u, 113u, 114u, 115u, 116u, 117u, 118u, 119u,
  120u, 121u, 122u, 0u, 0u, 0u, 94u, 95u,
  96u, 97u, 98u, 99u, 100u, 101u, 102u, 103u,
  104u, 105u, 106u, 107u, 108u, 109u, 110u, 111u,
  112u, 113u, 114u, 115u, 116u, 117u, 118u, 119u,
  120u, 121u, 122u, 0u, 124u, 0u, 126u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
};

// ---------------- Private Initializer Prototypes

// ---------------- Private Function Prototypes

// ---------------- VTables

// ---------------- Initializer Implementations

wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
wuffs_fields__reader__initialize (
    wuffs_fields__reader* self,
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

wuffs_fields__reader*
wuffs_fields__reader__alloc (void) {
  wuffs_fields__reader* x =
      (wuffs_fields__reader*)(calloc(1, sizeof(wuffs_fields__reader)));
  if (!x) {
    return NULL;
  }
  if (wuffs_fields__reader__initialize(
      x, sizeof(wuffs_fields__reader), WUFFS_VERSION, WUFFS_INITIALIZE__ALREADY_ZEROED).repr) {
    free(x);
    return NULL;
  }
  return x;
}

size_t
sizeof__wuffs_fields__reader (void) {
  return sizeof(wuffs_fields__reader);
}

// ---------------- Function Implementations

// -------- func fields.reader.line

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_fields__reader__line (
    const wuffs_fields__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_line;
}

// -------- func fields.reader.name

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_fields__reader__name (
    const wuffs_fields__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_name;
}

// -------- func fields.reader.end

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_fields__reader__end (
    const wuffs_fields__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_end;
}

// -------- func fields.reader.value

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_fields__reader__value (
    const wuffs_fields__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_value;
}

// -------- func fields.reader.read

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_fields__reader__read (
    wuffs_fields__reader* self,
    wuffs_base__slice_u8 a_dst,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }

  uint8_t v_c = 0;
  uint64_t v_name = 0;
  uint64_t v_at = 0;
  uint64_t v_start = 0;
  uint64_t v_end = 0;
  wuffs_base__slice_u8 v_s = {0};

  self->private_impl.f_f_line = 0u;
  self->private_impl.f_f_name = 0u;
  self->private_impl.f_f_end = 0u;
  self->private_impl.f_f_value = 0u;
  while (true) {
    if ((v_name >= 256u) || (v_name >= ((uint64_t)(a_dst.len))) || (v_name >= ((uint64_t)(a_src.len)))) {
      break;
    }
    v_c = WUFFS_FIELDS__LOWER[a_src.ptr[v_name]];
    if (v_c == 0u) {
      break;
    }
    a_dst.ptr[v_name] = v_c;
    v_name += 1u;
  }
  if ((v_name == 0u) || (v_name >= ((uint64_t)(a_src.len)))) {
    return wuffs_base__make_empty_struct();
  }
  if (a_src.ptr[v_name] != 58u) {
    return wuffs_base__make_empty_struct();
  }
  v_at = (v_name + 1u);
  while (v_at < ((uint64_t)(a_src.len))) {
    if ((a_src.ptr[v_at] != 32u) && (a_src.ptr[v_at] != 9u)) {
      break;
    }
    v_at += 1u;
  }
  v_start = v_at;
  v_end = v_at;
  while (true) {
    if (v_at >= ((uint64_t)(a_src.len))) {
      return wuffs_base__make_empty_struct();
    }
    v_c = a_src.ptr[v_at];
    v_at += 1u;
    if (v_c > 32u) {
      if (v_c == 127u) {
        return wuffs_base__make_empty_struct();
      }
      v_end = v_at;
    } else if ((v_c != 32u) && (v_c != 9u)) {
      break;
    }
  }
  if ((v_c != 13u) || (v_at >= ((uint64_t)(a_src.len)))) {
    return wuffs_base__make_empty_struct();
  }
  if (a_src.ptr[v_at] != 10u) {
    return wuffs_base__make_empty_struct();
  }
  v_at += 1u;
  if (v_at > ((uint64_t)(a_src.len))) {
    return wuffs_base__make_empty_struct();
  }
  v_s = wuffs_base__slice_u8__subslice_j(a_src, v_at);
  if (v_end > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_empty_struct();
  }
  self->private_impl.f_f_line = ((uint64_t)(v_s.len));
  v_s = wuffs_base__slice_u8__subslice_j(v_s, v_end);
  if (v_start > ((uint64_t)(v_s.len))) {
    self->private_impl.f_f_line = 0u;
    return wuffs_base__make_empty_struct();
  }
  self->private_impl.f_f_end = ((uint64_t)(v_s.len));
  self->private_impl.f_f_value = ((uint64_t)(wuffs_base__slice_u8__subslice_i(v_s, v_start).len));
  self->private_impl.f_f_name = v_name;
  return wuffs_base__make_empty_struct();
}

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__FIELDS)

#endif  // WUFFS_IMPLEMENTATION

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING BELOW.

#endif  // WUFFS_INCLUDE_GUARD__FIELDS

#pragma clang attribute pop
