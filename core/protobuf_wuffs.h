/* The C of core/protobuf.wuffs: do not edit it;
 * [`bin/wuffs-parsers`] writes it again.
 * wuffs-c 0.4.0-alpha.13
 * sha256 523dd130f695976a6adea5c818f516163a330ec7dd5370364301a903ff268347 */

#pragma clang system_header
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)

#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__PROTOBUF

#ifndef WUFFS_INCLUDE_GUARD__PROTOBUF
#define WUFFS_INCLUDE_GUARD__PROTOBUF

#if defined(WUFFS_IMPLEMENTATION) && !defined(WUFFS_CONFIG__MODULES)
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__PROTOBUF
#define WUFFS_NONMONOLITHIC
#endif

#include "wuffs.h"

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING ABOVE.

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__PROTOBUF) || defined(WUFFS_NONMONOLITHIC)

// ---------------- Status Codes

extern const char wuffs_protobuf__error__a_varint_holds_more_than_64_bits[];
extern const char wuffs_protobuf__error__the_bytes_end_inside_a_varint[];
extern const char wuffs_protobuf__error__a_field_number_above_536870911[];
extern const char wuffs_protobuf__error__a_field_number_of_0[];
extern const char wuffs_protobuf__error__the_bytes_end_inside_a_fixed_number[];
extern const char wuffs_protobuf__error__a_length_passes_the_end_of_the_bytes[];
extern const char wuffs_protobuf__error__a_group[];
extern const char wuffs_protobuf__error__no_wire_type[];

// ---------------- Public Consts

// ---------------- Struct Declarations

typedef struct wuffs_protobuf__reader__struct wuffs_protobuf__reader;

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
  wuffs_protobuf__reader__initialize(
      wuffs_protobuf__reader* self,
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options);

  size_t
  sizeof__wuffs_protobuf__reader(void);

  // ---------------- Allocs

  // These functions allocate and initialize Wuffs structs. They return NULL if
  // memory allocation fails. If they return non-NULL, there is no need to call
  // wuffs_foo__bar__initialize, but the caller is responsible for eventually
  // calling free on the returned pointer. That pointer is effectively a C++
  // std::unique_ptr<T, wuffs_unique_ptr_deleter>.

  wuffs_protobuf__reader*
  wuffs_protobuf__reader__alloc(void);

  // ---------------- Upcasts

  // ---------------- Public Function Prototypes

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_protobuf__reader__at(
      const wuffs_protobuf__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_protobuf__reader__number(
      const wuffs_protobuf__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_protobuf__reader__wire(
      const wuffs_protobuf__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_protobuf__reader__value(
      const wuffs_protobuf__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_protobuf__reader__length(
      const wuffs_protobuf__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_protobuf__reader__varint(
      wuffs_protobuf__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_protobuf__reader__fixed32(
      wuffs_protobuf__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_protobuf__reader__fixed64(
      wuffs_protobuf__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_protobuf__reader__key(
      wuffs_protobuf__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_protobuf__reader__field(
      wuffs_protobuf__reader* self,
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

struct wuffs_protobuf__reader__struct {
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
    uint32_t f_f_number;
    uint32_t f_f_wire;
    uint64_t f_f_value;
    uint64_t f_f_length;
  } private_impl;

#ifdef __cplusplus
#if defined(WUFFS_BASE__HAVE_UNIQUE_PTR)
  using unique_ptr = std::unique_ptr<wuffs_protobuf__reader, wuffs_unique_ptr_deleter>;

  // On failure, the alloc_etc functions return nullptr. They don't throw.

  static inline unique_ptr
  alloc() {
    return unique_ptr(wuffs_protobuf__reader__alloc());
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
  wuffs_protobuf__reader__struct() = delete;
  wuffs_protobuf__reader__struct(const wuffs_protobuf__reader__struct&) = delete;
  wuffs_protobuf__reader__struct& operator=(
      const wuffs_protobuf__reader__struct&) = delete;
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
    return wuffs_protobuf__reader__initialize(
        this, sizeof_star_self, wuffs_version, options);
  }

  inline uint64_t
  at() const {
    return wuffs_protobuf__reader__at(this);
  }

  inline uint32_t
  number() const {
    return wuffs_protobuf__reader__number(this);
  }

  inline uint32_t
  wire() const {
    return wuffs_protobuf__reader__wire(this);
  }

  inline uint64_t
  value() const {
    return wuffs_protobuf__reader__value(this);
  }

  inline uint64_t
  length() const {
    return wuffs_protobuf__reader__length(this);
  }

  inline wuffs_base__status
  varint(
      wuffs_base__slice_u8 a_src) {
    return wuffs_protobuf__reader__varint(this, a_src);
  }

  inline wuffs_base__status
  fixed32(
      wuffs_base__slice_u8 a_src) {
    return wuffs_protobuf__reader__fixed32(this, a_src);
  }

  inline wuffs_base__status
  fixed64(
      wuffs_base__slice_u8 a_src) {
    return wuffs_protobuf__reader__fixed64(this, a_src);
  }

  inline wuffs_base__status
  key(
      wuffs_base__slice_u8 a_src) {
    return wuffs_protobuf__reader__key(this, a_src);
  }

  inline wuffs_base__status
  field(
      wuffs_base__slice_u8 a_src) {
    return wuffs_protobuf__reader__field(this, a_src);
  }

#endif  // __cplusplus
};  // struct wuffs_protobuf__reader__struct

#endif  // defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__PROTOBUF) || defined(WUFFS_NONMONOLITHIC)

// ‼ WUFFS C HEADER ENDS HERE.
#ifdef WUFFS_IMPLEMENTATION

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__PROTOBUF)

// ---------------- Status Codes Implementations

const char wuffs_protobuf__error__a_varint_holds_more_than_64_bits[] = "#protobuf: a varint holds more than 64 bits";
const char wuffs_protobuf__error__the_bytes_end_inside_a_varint[] = "#protobuf: the bytes end inside a varint";
const char wuffs_protobuf__error__a_field_number_above_536870911[] = "#protobuf: a field number above 536870911";
const char wuffs_protobuf__error__a_field_number_of_0[] = "#protobuf: a field number of 0";
const char wuffs_protobuf__error__the_bytes_end_inside_a_fixed_number[] = "#protobuf: the bytes end inside a fixed number";
const char wuffs_protobuf__error__a_length_passes_the_end_of_the_bytes[] = "#protobuf: a length passes the end of the bytes";
const char wuffs_protobuf__error__a_group[] = "#protobuf: a group";
const char wuffs_protobuf__error__no_wire_type[] = "#protobuf: no wire type";

// ---------------- Private Consts

// ---------------- Private Initializer Prototypes

// ---------------- Private Function Prototypes

// ---------------- VTables

// ---------------- Initializer Implementations

wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
wuffs_protobuf__reader__initialize (
    wuffs_protobuf__reader* self,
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

wuffs_protobuf__reader*
wuffs_protobuf__reader__alloc (void) {
  wuffs_protobuf__reader* x =
      (wuffs_protobuf__reader*)(calloc(1, sizeof(wuffs_protobuf__reader)));
  if (!x) {
    return NULL;
  }
  if (wuffs_protobuf__reader__initialize(
      x, sizeof(wuffs_protobuf__reader), WUFFS_VERSION, WUFFS_INITIALIZE__ALREADY_ZEROED).repr) {
    free(x);
    return NULL;
  }
  return x;
}

size_t
sizeof__wuffs_protobuf__reader (void) {
  return sizeof(wuffs_protobuf__reader);
}

// ---------------- Function Implementations

// -------- func protobuf.reader.at

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_protobuf__reader__at (
    const wuffs_protobuf__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_at;
}

// -------- func protobuf.reader.number

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_protobuf__reader__number (
    const wuffs_protobuf__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_number;
}

// -------- func protobuf.reader.wire

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_protobuf__reader__wire (
    const wuffs_protobuf__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_wire;
}

// -------- func protobuf.reader.value

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_protobuf__reader__value (
    const wuffs_protobuf__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_value;
}

// -------- func protobuf.reader.length

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_protobuf__reader__length (
    const wuffs_protobuf__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_length;
}

// -------- func protobuf.reader.varint

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_protobuf__reader__varint (
    wuffs_protobuf__reader* self,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  uint64_t v_at = 0;
  uint64_t v_bits = 0;
  uint32_t v_shift = 0;
  uint8_t v_c = 0;

  v_at = self->private_impl.f_f_at;
  while (true) {
    if (v_at >= ((uint64_t)(a_src.len))) {
      return wuffs_base__make_status(wuffs_protobuf__error__the_bytes_end_inside_a_varint);
    }
    v_c = a_src.ptr[v_at];
    v_at += 1u;
    if ((v_shift > 56u) && (v_c > 1u)) {
      return wuffs_base__make_status(wuffs_protobuf__error__a_varint_holds_more_than_64_bits);
    }
    v_bits |= ((uint64_t)(((uint64_t)(((uint8_t)(v_c & 127u)))) << v_shift));
    if ((v_c < 128u) || (v_shift > 56u)) {
      break;
    }
    v_shift += 7u;
  }
  self->private_impl.f_f_at = v_at;
  self->private_impl.f_f_value = v_bits;
  return wuffs_base__make_status(NULL);
}

// -------- func protobuf.reader.fixed32

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_protobuf__reader__fixed32 (
    wuffs_protobuf__reader* self,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  wuffs_base__slice_u8 v_rest = {0};

  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  if (((uint64_t)(v_rest.len)) < 4u) {
    return wuffs_base__make_status(wuffs_protobuf__error__the_bytes_end_inside_a_fixed_number);
  }
  self->private_impl.f_f_value = ((uint64_t)(wuffs_base__peek_u32le__no_bounds_check(v_rest.ptr)));
  self->private_impl.f_f_at += 4u;
  return wuffs_base__make_status(NULL);
}

// -------- func protobuf.reader.fixed64

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_protobuf__reader__fixed64 (
    wuffs_protobuf__reader* self,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  wuffs_base__slice_u8 v_rest = {0};

  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  if (((uint64_t)(v_rest.len)) < 8u) {
    return wuffs_base__make_status(wuffs_protobuf__error__the_bytes_end_inside_a_fixed_number);
  }
  self->private_impl.f_f_value = wuffs_base__peek_u64le__no_bounds_check(v_rest.ptr);
  self->private_impl.f_f_at += 8u;
  return wuffs_base__make_status(NULL);
}

// -------- func protobuf.reader.key

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_protobuf__reader__key (
    wuffs_protobuf__reader* self,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  wuffs_base__status v_status = wuffs_base__make_status(NULL);
  uint64_t v_number = 0;

  v_status = wuffs_protobuf__reader__varint(self, a_src);
  if ( ! wuffs_base__status__is_ok(&v_status)) {
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  }
  v_number = (self->private_impl.f_f_value >> 3u);
  if (v_number > 536870911u) {
    return wuffs_base__make_status(wuffs_protobuf__error__a_field_number_above_536870911);
  }
  if (v_number == 0u) {
    return wuffs_base__make_status(wuffs_protobuf__error__a_field_number_of_0);
  }
  self->private_impl.f_f_number = ((uint32_t)((v_number & 536870911u)));
  self->private_impl.f_f_wire = ((uint32_t)((self->private_impl.f_f_value & 7u)));
  return wuffs_base__make_status(NULL);
}

// -------- func protobuf.reader.field

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_protobuf__reader__field (
    wuffs_protobuf__reader* self,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  wuffs_base__status v_status = wuffs_base__make_status(NULL);
  wuffs_base__slice_u8 v_rest = {0};
  uint64_t v_length = 0;

  self->private_impl.f_f_length = 0u;
  if (self->private_impl.f_f_wire == 0u) {
    v_status = wuffs_protobuf__reader__varint(self, a_src);
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  } else if (self->private_impl.f_f_wire == 1u) {
    v_status = wuffs_protobuf__reader__fixed64(self, a_src);
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  } else if (self->private_impl.f_f_wire == 5u) {
    v_status = wuffs_protobuf__reader__fixed32(self, a_src);
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  } else if (self->private_impl.f_f_wire == 2u) {
    v_status = wuffs_protobuf__reader__varint(self, a_src);
    if ( ! wuffs_base__status__is_ok(&v_status)) {
      return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
    }
    v_length = self->private_impl.f_f_value;
    if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
      v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
    }
    if (v_length > ((uint64_t)(v_rest.len))) {
      return wuffs_base__make_status(wuffs_protobuf__error__a_length_passes_the_end_of_the_bytes);
    }
    v_rest = wuffs_base__slice_u8__subslice_j(v_rest, v_length);
    self->private_impl.f_f_length = ((uint64_t)(v_rest.len));
    self->private_impl.f_f_value = self->private_impl.f_f_at;
    self->private_impl.f_f_at += self->private_impl.f_f_length;
    return wuffs_base__make_status(NULL);
  } else if (self->private_impl.f_f_wire <= 4u) {
    return wuffs_base__make_status(wuffs_protobuf__error__a_group);
  }
  return wuffs_base__make_status(wuffs_protobuf__error__no_wire_type);
}

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__PROTOBUF)

#endif  // WUFFS_IMPLEMENTATION

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING BELOW.

#endif  // WUFFS_INCLUDE_GUARD__PROTOBUF

#pragma clang attribute pop
