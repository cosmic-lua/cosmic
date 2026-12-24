/* The C of core/xml.wuffs: do not edit it;
 * [`bin/wuffs-parsers`] writes it again.
 * wuffs-c 0.4.0-alpha.13
 * sha256 104f3686c7385820414b9d0a23f398f8ec92cb9327c0774f1f40251b6b56acb1 */

#pragma clang system_header
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)

#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__XML

#ifndef WUFFS_INCLUDE_GUARD__XML
#define WUFFS_INCLUDE_GUARD__XML

#if defined(WUFFS_IMPLEMENTATION) && !defined(WUFFS_CONFIG__MODULES)
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__XML
#define WUFFS_NONMONOLITHIC
#endif

#include "wuffs.h"

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING ABOVE.

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__XML) || defined(WUFFS_NONMONOLITHIC)

// ---------------- Status Codes

extern const char wuffs_xml__error__more[];
extern const char wuffs_xml__error__not_well_formed_invalid_token[];
extern const char wuffs_xml__error__a_document_type_declared_inside_the_document_which_is_not_read[];
extern const char wuffs_xml__error__undefined_entity[];
extern const char wuffs_xml__error__reference_to_a_character_xml_cannot_carry[];

// ---------------- Public Consts

#define WUFFS_XML__START 1u

#define WUFFS_XML__ATTRIBUTE 2u

#define WUFFS_XML__OPEN 3u

#define WUFFS_XML__CLOSED 4u

#define WUFFS_XML__END 5u

#define WUFFS_XML__TEXT 6u

#define WUFFS_XML__CDATA 7u

#define WUFFS_XML__COMMENT 8u

#define WUFFS_XML__INSTRUCTION 9u

#define WUFFS_XML__DOCTYPE 10u

#define WUFFS_XML__DECLARATION 11u

#define WUFFS_XML__DECLARED 12u

#define WUFFS_XML__SECTION 13u

#define WUFFS_XML__SECTION_END 14u

#define WUFFS_XML__LATIN1 1u

#define WUFFS_XML__ASCII 2u

#define WUFFS_XML__UTF16_LE 3u

#define WUFFS_XML__UTF16_BE 4u

// ---------------- Struct Declarations

typedef struct wuffs_xml__scanner__struct wuffs_xml__scanner;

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
  wuffs_xml__scanner__initialize(
      wuffs_xml__scanner* self,
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options);

  size_t
  sizeof__wuffs_xml__scanner(void);

  // ---------------- Allocs

  // These functions allocate and initialize Wuffs structs. They return NULL if
  // memory allocation fails. If they return non-NULL, there is no need to call
  // wuffs_foo__bar__initialize, but the caller is responsible for eventually
  // calling free on the returned pointer. That pointer is effectively a C++
  // std::unique_ptr<T, wuffs_unique_ptr_deleter>.

  wuffs_xml__scanner*
  wuffs_xml__scanner__alloc(void);

  // ---------------- Upcasts

  // ---------------- Public Function Prototypes

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__at(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__name_start(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__name_end(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__start(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__end(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_xml__scanner__kind(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint8_t
  wuffs_xml__scanner__plain(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__written(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__read(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint8_t
  wuffs_xml__scanner__cut(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__line(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_xml__scanner__column(
      const wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_xml__scanner__restart(
      wuffs_xml__scanner* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_xml__scanner__pass(
      wuffs_xml__scanner* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_xml__scanner__check(
      wuffs_xml__scanner* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_xml__scanner__convert(
      wuffs_xml__scanner* self,
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src,
      uint32_t a_encoding);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_xml__scanner__qualify(
      wuffs_xml__scanner* self,
      wuffs_base__slice_u8 a_name);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_xml__scanner__next(
      wuffs_xml__scanner* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_xml__scanner__unescape(
      wuffs_xml__scanner* self,
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src,
      bool a_value,
      bool a_references);

#ifdef __cplusplus
}  // extern "C"
#endif

// ---------------- Struct Definitions

// These structs' fields, and the sizeof them, are private implementation
// details that aren't guaranteed to be stable across Wuffs versions.
//
// See https://en.wikipedia.org/wiki/Opaque_pointer#C

#if defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

struct wuffs_xml__scanner__struct {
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

    uint64_t f_pos;
    uint64_t f_name_from;
    uint64_t f_name_to;
    uint64_t f_from;
    uint64_t f_to;
    uint64_t f_count;
    uint64_t f_consumed;
    uint32_t f_token;
    bool f_as_is;
    bool f_open;
    uint32_t f_tag;
    uint64_t f_lines;
    uint64_t f_columns;
    bool f_returned;
  } private_impl;

#ifdef __cplusplus
#if defined(WUFFS_BASE__HAVE_UNIQUE_PTR)
  using unique_ptr = std::unique_ptr<wuffs_xml__scanner, wuffs_unique_ptr_deleter>;

  // On failure, the alloc_etc functions return nullptr. They don't throw.

  static inline unique_ptr
  alloc() {
    return unique_ptr(wuffs_xml__scanner__alloc());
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
  wuffs_xml__scanner__struct() = delete;
  wuffs_xml__scanner__struct(const wuffs_xml__scanner__struct&) = delete;
  wuffs_xml__scanner__struct& operator=(
      const wuffs_xml__scanner__struct&) = delete;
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
    return wuffs_xml__scanner__initialize(
        this, sizeof_star_self, wuffs_version, options);
  }

  inline uint64_t
  at() const {
    return wuffs_xml__scanner__at(this);
  }

  inline uint64_t
  name_start() const {
    return wuffs_xml__scanner__name_start(this);
  }

  inline uint64_t
  name_end() const {
    return wuffs_xml__scanner__name_end(this);
  }

  inline uint64_t
  start() const {
    return wuffs_xml__scanner__start(this);
  }

  inline uint64_t
  end() const {
    return wuffs_xml__scanner__end(this);
  }

  inline uint32_t
  kind() const {
    return wuffs_xml__scanner__kind(this);
  }

  inline uint8_t
  plain() const {
    return wuffs_xml__scanner__plain(this);
  }

  inline uint64_t
  written() const {
    return wuffs_xml__scanner__written(this);
  }

  inline uint64_t
  read() const {
    return wuffs_xml__scanner__read(this);
  }

  inline uint8_t
  cut() const {
    return wuffs_xml__scanner__cut(this);
  }

  inline uint64_t
  line() const {
    return wuffs_xml__scanner__line(this);
  }

  inline uint64_t
  column() const {
    return wuffs_xml__scanner__column(this);
  }

  inline wuffs_base__empty_struct
  restart() {
    return wuffs_xml__scanner__restart(this);
  }

  inline wuffs_base__empty_struct
  pass(
      wuffs_base__slice_u8 a_src) {
    return wuffs_xml__scanner__pass(this, a_src);
  }

  inline wuffs_base__empty_struct
  check(
      wuffs_base__slice_u8 a_src) {
    return wuffs_xml__scanner__check(this, a_src);
  }

  inline wuffs_base__status
  convert(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src,
      uint32_t a_encoding) {
    return wuffs_xml__scanner__convert(this, a_dst, a_src, a_encoding);
  }

  inline wuffs_base__status
  qualify(
      wuffs_base__slice_u8 a_name) {
    return wuffs_xml__scanner__qualify(this, a_name);
  }

  inline wuffs_base__status
  next(
      wuffs_base__slice_u8 a_src) {
    return wuffs_xml__scanner__next(this, a_src);
  }

  inline wuffs_base__status
  unescape(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src,
      bool a_value,
      bool a_references) {
    return wuffs_xml__scanner__unescape(this, a_dst, a_src, a_value, a_references);
  }

#endif  // __cplusplus
};  // struct wuffs_xml__scanner__struct

#endif  // defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__XML) || defined(WUFFS_NONMONOLITHIC)

// ‼ WUFFS C HEADER ENDS HERE.
#ifdef WUFFS_IMPLEMENTATION

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__XML)

// ---------------- Status Codes Implementations

const char wuffs_xml__error__more[] = "#xml: more";
const char wuffs_xml__error__not_well_formed_invalid_token[] = "#xml: not well-formed (invalid token)";
const char wuffs_xml__error__a_document_type_declared_inside_the_document_which_is_not_read[] = "#xml: a document type declared inside the document, which is not read";
const char wuffs_xml__error__undefined_entity[] = "#xml: undefined entity";
const char wuffs_xml__error__reference_to_a_character_xml_cannot_carry[] = "#xml: reference to a character XML cannot carry";

// ---------------- Private Consts

static const uint8_t
WUFFS_XML__CLASSES[256] WUFFS_BASE__POTENTIALLY_UNUSED = {
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 8u, 0u, 0u, 8u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  8u, 8u, 0u, 8u, 8u, 8u, 0u, 8u,
  8u, 8u, 8u, 8u, 8u, 10u, 10u, 8u,
  10u, 10u, 10u, 10u, 10u, 10u, 10u, 10u,
  10u, 10u, 11u, 8u, 0u, 8u, 0u, 8u,
  8u, 11u, 11u, 11u, 11u, 11u, 11u, 11u,
  11u, 11u, 11u, 11u, 11u, 11u, 11u, 11u,
  11u, 11u, 11u, 11u, 11u, 11u, 11u, 11u,
  11u, 11u, 11u, 0u, 0u, 0u, 0u, 11u,
  0u, 11u, 11u, 11u, 11u, 11u, 11u, 11u,
  11u, 11u, 11u, 11u, 11u, 11u, 11u, 11u,
  11u, 11u, 11u, 11u, 11u, 11u, 11u, 11u,
  11u, 11u, 11u, 0u, 0u, 0u, 0u, 0u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
  4u, 4u, 4u, 4u, 4u, 4u, 4u, 4u,
};

// ---------------- Private Initializer Prototypes

// ---------------- Private Function Prototypes

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_xml__scanner__spaces (
    const wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_s);

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_xml__scanner__name (
    const wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_s);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__in_tag (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__text (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__instruction (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__section (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__declaration (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__doctype (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest);

// ---------------- VTables

// ---------------- Initializer Implementations

wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
wuffs_xml__scanner__initialize (
    wuffs_xml__scanner* self,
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

wuffs_xml__scanner*
wuffs_xml__scanner__alloc (void) {
  wuffs_xml__scanner* x =
      (wuffs_xml__scanner*)(calloc(1, sizeof(wuffs_xml__scanner)));
  if (!x) {
    return NULL;
  }
  if (wuffs_xml__scanner__initialize(
      x, sizeof(wuffs_xml__scanner), WUFFS_VERSION, WUFFS_INITIALIZE__ALREADY_ZEROED).repr) {
    free(x);
    return NULL;
  }
  return x;
}

size_t
sizeof__wuffs_xml__scanner (void) {
  return sizeof(wuffs_xml__scanner);
}

// ---------------- Function Implementations

// -------- func xml.scanner.at

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__at (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_pos;
}

// -------- func xml.scanner.name_start

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__name_start (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_name_from;
}

// -------- func xml.scanner.name_end

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__name_end (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_name_to;
}

// -------- func xml.scanner.start

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__start (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_from;
}

// -------- func xml.scanner.end

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__end (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_to;
}

// -------- func xml.scanner.kind

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_xml__scanner__kind (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_token;
}

// -------- func xml.scanner.plain

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint8_t
wuffs_xml__scanner__plain (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  if (self->private_impl.f_as_is) {
    return 1u;
  }
  return 0u;
}

// -------- func xml.scanner.written

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__written (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_count;
}

// -------- func xml.scanner.read

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__read (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_consumed;
}

// -------- func xml.scanner.cut

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint8_t
wuffs_xml__scanner__cut (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  if (self->private_impl.f_open) {
    return 1u;
  }
  return 0u;
}

// -------- func xml.scanner.line

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__line (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_lines;
}

// -------- func xml.scanner.column

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_xml__scanner__column (
    const wuffs_xml__scanner* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_columns;
}

// -------- func xml.scanner.restart

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_xml__scanner__restart (
    wuffs_xml__scanner* self) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }

  self->private_impl.f_pos = 0u;
  if (self->private_impl.f_tag != 13u) {
    self->private_impl.f_tag = 0u;
  }
  return wuffs_base__make_empty_struct();
}

// -------- func xml.scanner.pass

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_xml__scanner__pass (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }

  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  uint64_t v_lines = 0;
  uint64_t v_columns = 0;
  bool v_returned = false;

  v_lines = self->private_impl.f_lines;
  v_columns = self->private_impl.f_columns;
  v_returned = self->private_impl.f_returned;
  v_s = a_src;
  while (((uint64_t)(v_s.len)) >= 1u) {
    v_c = v_s.ptr[0u];
    if (v_c == 10u) {
      if ( ! v_returned) {
        v_lines += 1u;
      }
      v_columns = 0u;
      v_returned = false;
    } else if (v_c == 13u) {
      v_lines += 1u;
      v_columns = 0u;
      v_returned = true;
    } else {
      if (((uint8_t)(v_c & 192u)) != 128u) {
        v_columns += 1u;
      }
      v_returned = false;
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  self->private_impl.f_lines = v_lines;
  self->private_impl.f_columns = v_columns;
  self->private_impl.f_returned = v_returned;
  return wuffs_base__make_empty_struct();
}

// -------- func xml.scanner.check

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_xml__scanner__check (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }

  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  uint8_t v_low = 0;
  uint8_t v_high = 0;
  uint32_t v_more = 0;
  bool v_last = false;
  wuffs_base__slice_u8 v_t = {0};

  self->private_impl.f_open = false;
  v_s = a_src;
  while (((uint64_t)(v_s.len)) >= 1u) {
    v_c = v_s.ptr[0u];
    if (v_c < 128u) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      continue;
    }
    v_low = 128u;
    v_high = 191u;
    if ((v_c >= 194u) && (v_c <= 223u)) {
      v_more = 1u;
    } else if ((v_c >= 224u) && (v_c <= 239u)) {
      v_more = 2u;
      if (v_c == 224u) {
        v_low = 160u;
      } else if (v_c == 237u) {
        v_high = 159u;
      }
    } else if ((v_c >= 240u) && (v_c <= 244u)) {
      v_more = 3u;
      if (v_c == 240u) {
        v_low = 144u;
      } else if (v_c == 244u) {
        v_high = 143u;
      }
    } else {
      break;
    }
    v_t = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    v_last = false;
    while (v_more > 0u) {
      if (((uint64_t)(v_t.len)) < 1u) {
        self->private_impl.f_open = true;
        goto label__all__break;
      }
      if ((v_t.ptr[0u] < v_low) || (v_t.ptr[0u] > v_high) || (v_last && (v_t.ptr[0u] >= 190u))) {
        goto label__all__break;
      }
      v_last = ((v_c == 239u) && (v_more == 2u) && (v_t.ptr[0u] == 191u));
      v_low = 128u;
      v_high = 191u;
      v_more -= 1u;
      v_t = wuffs_base__slice_u8__subslice_i(v_t, 1u);
    }
    v_s = v_t;
  }
  label__all__break:;
  self->private_impl.f_count = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  return wuffs_base__make_empty_struct();
}

// -------- func xml.scanner.convert

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_xml__scanner__convert (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_dst,
    wuffs_base__slice_u8 a_src,
    uint32_t a_encoding) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  wuffs_base__slice_u8 v_s = {0};
  wuffs_base__slice_u8 v_d = {0};
  uint32_t v_v = 0;
  uint32_t v_w = 0;
  wuffs_base__status v_status = wuffs_base__make_status(NULL);

  v_status = wuffs_base__make_status(NULL);
  v_s = a_src;
  v_d = a_dst;
  while (((uint64_t)(v_s.len)) >= 1u) {
    if (((uint64_t)(v_d.len)) < 4u) {
      v_status = wuffs_base__make_status(wuffs_xml__error__more);
      break;
    }
    if (a_encoding <= 2u) {
      v_v = ((uint32_t)(v_s.ptr[0u]));
      if ((a_encoding == 2u) && (v_v >= 128u)) {
        v_status = wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
        break;
      }
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    } else {
      if (((uint64_t)(v_s.len)) < 2u) {
        break;
      }
      if (a_encoding == 3u) {
        v_v = ((uint32_t)(wuffs_base__peek_u16le__no_bounds_check(v_s.ptr)));
      } else {
        v_v = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(v_s.ptr)));
      }
      if ((v_v >= 55296u) && (v_v <= 57343u)) {
        if (v_v >= 56320u) {
          v_status = wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
          break;
        }
        if (((uint64_t)(v_s.len)) < 4u) {
          break;
        }
        v_w = ((uint32_t)(v_s.ptr[2u]));
        if (a_encoding == 3u) {
          v_w |= (((uint32_t)(v_s.ptr[3u])) << 8u);
        } else {
          v_w = ((v_w << 8u) | ((uint32_t)(v_s.ptr[3u])));
        }
        if ((v_w < 56320u) || (v_w > 57343u)) {
          v_status = wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
          break;
        }
        v_v = ((uint32_t)(65536u + (((v_v & 1023u) << 10u) | (v_w & 1023u))));
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 4u);
      } else {
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
      }
    }
    if (((uint64_t)(v_d.len)) < 4u) {
      break;
    }
    if (v_v < 128u) {
      v_d.ptr[0u] = ((uint8_t)((v_v & 127u)));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
    } else if (v_v < 2048u) {
      v_d.ptr[0u] = ((uint8_t)((192u | ((v_v >> 6u) & 31u))));
      v_d.ptr[1u] = ((uint8_t)((128u | (v_v & 63u))));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 2u);
    } else if (v_v < 65536u) {
      v_d.ptr[0u] = ((uint8_t)((224u | ((v_v >> 12u) & 15u))));
      v_d.ptr[1u] = ((uint8_t)((128u | ((v_v >> 6u) & 63u))));
      v_d.ptr[2u] = ((uint8_t)((128u | (v_v & 63u))));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 3u);
    } else {
      v_d.ptr[0u] = ((uint8_t)((240u | ((v_v >> 18u) & 7u))));
      v_d.ptr[1u] = ((uint8_t)((128u | ((v_v >> 12u) & 63u))));
      v_d.ptr[2u] = ((uint8_t)((128u | ((v_v >> 6u) & 63u))));
      v_d.ptr[3u] = ((uint8_t)((128u | (v_v & 63u))));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 4u);
    }
  }
  self->private_impl.f_count = ((uint64_t)(((uint64_t)(a_dst.len)) - ((uint64_t)(v_d.len))));
  self->private_impl.f_consumed = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
}

// -------- func xml.scanner.spaces

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_xml__scanner__spaces (
    const wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_s) {
  wuffs_base__slice_u8 v_s = {0};

  v_s = a_s;
  while (((uint64_t)(v_s.len)) >= 1u) {
    if ((v_s.ptr[0u] != 32u) &&
        (v_s.ptr[0u] != 9u) &&
        (v_s.ptr[0u] != 10u) &&
        (v_s.ptr[0u] != 13u)) {
      break;
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  return ((uint64_t)(((uint64_t)(a_s.len)) - ((uint64_t)(v_s.len))));
}

// -------- func xml.scanner.name

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_xml__scanner__name (
    const wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_s) {
  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_class = 0;
  uint8_t v_want = 0;
  uint32_t v_v = 0;
  uint32_t v_n = 0;
  bool v_named = false;

  v_s = a_s;
  v_want = 1u;
  while (((uint64_t)(v_s.len)) >= 1u) {
    v_class = WUFFS_XML__CLASSES[v_s.ptr[0u]];
    if (((uint8_t)(v_class & v_want)) != 0u) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      v_want = 2u;
      continue;
    }
    if (v_class != 4u) {
      break;
    }
    v_n = 0u;
    v_v = 0u;
    if (v_s.ptr[0u] < 224u) {
      if (((uint64_t)(v_s.len)) >= 2u) {
        v_v = ((((uint32_t)(v_s.ptr[0u])) & 31u) << 6u);
        v_v |= (((uint32_t)(v_s.ptr[1u])) & 63u);
        v_n = 2u;
      }
    } else if (v_s.ptr[0u] < 240u) {
      if (((uint64_t)(v_s.len)) >= 3u) {
        v_v = ((((uint32_t)(v_s.ptr[0u])) & 15u) << 12u);
        v_v |= ((((uint32_t)(v_s.ptr[1u])) & 63u) << 6u);
        v_v |= (((uint32_t)(v_s.ptr[2u])) & 63u);
        v_n = 3u;
      }
    } else if (((uint64_t)(v_s.len)) >= 4u) {
      v_v = ((((uint32_t)(v_s.ptr[0u])) & 7u) << 18u);
      v_v |= ((((uint32_t)(v_s.ptr[1u])) & 63u) << 12u);
      v_v |= ((((uint32_t)(v_s.ptr[2u])) & 63u) << 6u);
      v_v |= (((uint32_t)(v_s.ptr[3u])) & 63u);
      v_n = 4u;
    }
    v_named = (((v_v >= 192u) &&
        (v_v <= 767u) &&
        (v_v != 215u) &&
        (v_v != 247u)) ||
        ((v_v >= 880u) && (v_v <= 8191u) && (v_v != 894u)) ||
        (v_v == 8204u) ||
        (v_v == 8205u) ||
        ((v_v >= 8304u) && (v_v <= 8591u)) ||
        ((v_v >= 11264u) && (v_v <= 12271u)) ||
        ((v_v >= 12289u) && (v_v <= 55295u)) ||
        ((v_v >= 63744u) && (v_v <= 64975u)) ||
        ((v_v >= 65008u) && (v_v <= 65533u)) ||
        ((v_v >= 65536u) && (v_v <= 983039u)));
    if (v_want == 2u) {
      v_named = (v_named ||
          (v_v == 183u) ||
          ((v_v >= 768u) && (v_v <= 879u)) ||
          (v_v == 8255u) ||
          (v_v == 8256u));
    }
    if ( ! v_named) {
      break;
    }
    if ((v_n == 2u) && (((uint64_t)(v_s.len)) >= 2u)) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
    } else if ((v_n == 3u) && (((uint64_t)(v_s.len)) >= 3u)) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 3u);
    } else if ((v_n == 4u) && (((uint64_t)(v_s.len)) >= 4u)) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 4u);
    } else {
      break;
    }
    v_want = 2u;
  }
  return ((uint64_t)(((uint64_t)(a_s.len)) - ((uint64_t)(v_s.len))));
}

// -------- func xml.scanner.qualify

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_xml__scanner__qualify (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_name) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  wuffs_base__slice_u8 v_s = {0};
  uint64_t v_prefix = 0;

  v_s = a_name;
  while (((uint64_t)(v_s.len)) >= 1u) {
    if (v_s.ptr[0u] == 58u) {
      break;
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  v_prefix = ((uint64_t)(((uint64_t)(a_name.len)) - ((uint64_t)(v_s.len))));
  if ((v_prefix == 0u) || (((uint64_t)(v_s.len)) < 2u)) {
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  if (wuffs_xml__scanner__name(self, v_s) != ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  while (((uint64_t)(v_s.len)) >= 1u) {
    if (v_s.ptr[0u] == 58u) {
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  self->private_impl.f_count = v_prefix;
  return wuffs_base__make_status(NULL);
}

// -------- func xml.scanner.next

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_xml__scanner__next (
    wuffs_xml__scanner* self,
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

  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  uint64_t v_n = 0;
  wuffs_base__status v_status = wuffs_base__make_status(NULL);

  if (self->private_impl.f_pos > ((uint64_t)(a_src.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_s = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_pos);
  if (self->private_impl.f_tag == 13u) {
    v_status = wuffs_xml__scanner__section(self, a_src, v_s);
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  }
  if (self->private_impl.f_tag != 0u) {
    v_status = wuffs_xml__scanner__in_tag(self, a_src, v_s);
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  }
  if (((uint64_t)(v_s.len)) < 1u) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  if (v_s.ptr[0u] != 60u) {
    v_status = wuffs_xml__scanner__text(self, a_src, v_s);
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  }
  if (((uint64_t)(v_s.len)) < 2u) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_c = v_s.ptr[1u];
  if (v_c == 33u) {
    v_status = wuffs_xml__scanner__declaration(self, a_src, v_s);
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  }
  if ((v_c == 47u) || (v_c == 63u)) {
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
  } else {
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  v_n = wuffs_xml__scanner__name(self, v_s);
  if (v_n >= ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  self->private_impl.f_name_from = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  self->private_impl.f_name_to = ((uint64_t)(self->private_impl.f_name_from + v_n));
  if (v_n == 0u) {
    self->private_impl.f_pos = self->private_impl.f_name_from;
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  if (v_c == 63u) {
    if (v_n == 3u) {
      if (((uint64_t)(v_s.len)) >= 3u) {
        if ((((uint8_t)(v_s.ptr[0u] | 32u)) == 120u) && (((uint8_t)(v_s.ptr[1u] | 32u)) == 109u) && (((uint8_t)(v_s.ptr[2u] | 32u)) == 108u)) {
          if ((v_s.ptr[0u] != 120u) || (v_s.ptr[1u] != 109u) || (v_s.ptr[2u] != 108u)) {
            self->private_impl.f_pos = self->private_impl.f_name_from;
            return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
          }
          self->private_impl.f_token = 11u;
          self->private_impl.f_tag = 11u;
          self->private_impl.f_pos = self->private_impl.f_name_to;
          return wuffs_base__make_status(NULL);
        }
      }
    }
    if (v_n <= ((uint64_t)(v_s.len))) {
      v_status = wuffs_xml__scanner__instruction(self, a_src, wuffs_base__slice_u8__subslice_i(v_s, v_n));
      return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
    }
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  if (v_c != 47u) {
    self->private_impl.f_token = 1u;
    self->private_impl.f_tag = 1u;
    self->private_impl.f_pos = self->private_impl.f_name_to;
    return wuffs_base__make_status(NULL);
  }
  if (v_n > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  v_n = wuffs_xml__scanner__spaces(self, v_s);
  if (v_n > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  if (((uint64_t)(v_s.len)) < 1u) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  if (v_s.ptr[0u] != 62u) {
    self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  self->private_impl.f_token = 5u;
  self->private_impl.f_pos = ((uint64_t)(((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len)))) + 1u));
  return wuffs_base__make_status(NULL);
}

// -------- func xml.scanner.in_tag

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__in_tag (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest) {
  wuffs_base__slice_u8 v_s = {0};
  uint64_t v_n = 0;
  bool v_spaced = false;
  uint8_t v_quote = 0;
  uint8_t v_c = 0;
  bool v_as_is = false;

  v_s = a_rest;
  v_n = wuffs_xml__scanner__spaces(self, v_s);
  v_spaced = (v_n > 0u);
  if (v_n > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  if (((uint64_t)(v_s.len)) < 1u) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  if ((v_s.ptr[0u] == 62u) && (self->private_impl.f_tag == 1u)) {
    self->private_impl.f_token = 3u;
    self->private_impl.f_tag = 0u;
    self->private_impl.f_pos = ((uint64_t)(((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len)))) + 1u));
    return wuffs_base__make_status(NULL);
  }
  if (((v_s.ptr[0u] == 47u) && (self->private_impl.f_tag == 1u)) || ((v_s.ptr[0u] == 63u) && (self->private_impl.f_tag == 11u))) {
    if (((uint64_t)(v_s.len)) < 2u) {
      return wuffs_base__make_status(wuffs_xml__error__more);
    }
    if (v_s.ptr[1u] != 62u) {
      self->private_impl.f_pos = ((uint64_t)(((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len)))) + 1u));
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    if (self->private_impl.f_tag == 1u) {
      self->private_impl.f_token = 4u;
    } else {
      self->private_impl.f_token = 12u;
    }
    self->private_impl.f_tag = 0u;
    self->private_impl.f_pos = ((uint64_t)(((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len)))) + 2u));
    return wuffs_base__make_status(NULL);
  }
  v_n = wuffs_xml__scanner__name(self, v_s);
  if ((v_n == 0u) ||  ! v_spaced) {
    self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  self->private_impl.f_name_from = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  self->private_impl.f_name_to = ((uint64_t)(self->private_impl.f_name_from + v_n));
  if (v_n > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  v_n = wuffs_xml__scanner__spaces(self, v_s);
  if (v_n > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  if (((uint64_t)(v_s.len)) < 1u) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  if (v_s.ptr[0u] != 61u) {
    self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  v_n = wuffs_xml__scanner__spaces(self, v_s);
  if (v_n > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  if (((uint64_t)(v_s.len)) < 1u) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_quote = v_s.ptr[0u];
  if ((v_quote != 34u) && (v_quote != 39u)) {
    self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  self->private_impl.f_from = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  v_as_is = true;
  while (((uint64_t)(v_s.len)) >= 1u) {
    v_c = v_s.ptr[0u];
    if (v_c == v_quote) {
      self->private_impl.f_to = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
      self->private_impl.f_pos = ((uint64_t)(self->private_impl.f_to + 1u));
      self->private_impl.f_token = 2u;
      self->private_impl.f_as_is = v_as_is;
      return wuffs_base__make_status(NULL);
    }
    if (v_c == 38u) {
      v_as_is = false;
    } else if ((v_c == 9u) || (v_c == 10u) || (v_c == 13u)) {
      v_as_is = false;
    } else if ((v_c < 32u) || (v_c == 60u)) {
      self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  return wuffs_base__make_status(wuffs_xml__error__more);
}

// -------- func xml.scanner.text

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__text (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest) {
  wuffs_base__slice_u8 v_s = {0};
  uint64_t v_x = 0;
  uint64_t v_y = 0;
  uint64_t v_hit = 0;
  uint8_t v_c = 0;
  uint32_t v_ends = 0;
  bool v_as_is = false;
  bool v_returned = false;
  bool v_reference = false;
  bool v_bad = false;
  uint64_t v_stop = 0;
  uint64_t v_opened = 0;

  v_s = a_rest;
  self->private_impl.f_from = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  v_as_is = true;
  while (true) {
    while ((v_ends == 0u) && (((uint64_t)(v_s.len)) >= 8u)) {
      v_x = wuffs_base__peek_u64le__no_bounds_check(v_s.ptr);
      v_y = (v_x ^ 4340410370284600380u);
      v_hit = (((uint64_t)(v_y - 72340172838076673u)) & (18446744073709551615u ^ v_y));
      v_y = (v_x ^ 2748926567846913574u);
      v_hit |= (((uint64_t)(v_y - 72340172838076673u)) & (18446744073709551615u ^ v_y));
      v_y = (v_x ^ 6727636073941130589u);
      v_hit |= (((uint64_t)(v_y - 72340172838076673u)) & (18446744073709551615u ^ v_y));
      v_y = (v_x ^ 4268070197446523707u);
      v_hit |= (((uint64_t)(v_y - 72340172838076673u)) & (18446744073709551615u ^ v_y));
      v_hit |= (((uint64_t)(v_x - 2314885530818453536u)) & (18446744073709551615u ^ v_x));
      if ((v_hit & 9259542123273814144u) != 0u) {
        break;
      }
      v_returned = false;
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 8u);
    }
    v_stop = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
    if (((uint64_t)(v_s.len)) < 1u) {
      if (v_returned) {
        v_stop -= 1u;
      } else {
        v_stop -= ((uint64_t)(v_ends));
      }
      break;
    }
    v_c = v_s.ptr[0u];
    if (v_c == 60u) {
      v_reference = false;
      break;
    }
    v_returned = false;
    if (v_c == 93u) {
      if (v_ends < 2u) {
        v_ends += 1u;
      }
    } else {
      if ((v_c == 62u) && (v_ends >= 2u)) {
        v_stop -= 2u;
        v_bad = true;
        break;
      }
      v_ends = 0u;
      if (v_c == 38u) {
        v_as_is = false;
        if ( ! v_reference) {
          v_reference = true;
          v_opened = v_stop;
        }
      } else if (v_c == 59u) {
        v_reference = false;
      } else if (v_c < 32u) {
        if (v_c == 13u) {
          v_as_is = false;
          v_returned = true;
        } else if ((v_c != 9u) && (v_c != 10u)) {
          v_bad = true;
          break;
        }
      }
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  if (v_bad && ((v_stop == self->private_impl.f_from) || (v_reference && (v_opened == self->private_impl.f_from)))) {
    self->private_impl.f_pos = v_stop;
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  if (v_reference) {
    v_stop = v_opened;
  }
  if (v_stop == self->private_impl.f_from) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  self->private_impl.f_to = v_stop;
  self->private_impl.f_pos = v_stop;
  self->private_impl.f_token = 6u;
  self->private_impl.f_as_is = v_as_is;
  return wuffs_base__make_status(NULL);
}

// -------- func xml.scanner.instruction

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__instruction (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest) {
  wuffs_base__slice_u8 v_s = {0};
  uint64_t v_n = 0;
  bool v_as_is = false;

  v_s = a_rest;
  v_n = wuffs_xml__scanner__spaces(self, v_s);
  if (v_n > ((uint64_t)(v_s.len))) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
  self->private_impl.f_from = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  v_as_is = true;
  while (((uint64_t)(v_s.len)) >= 1u) {
    if (v_s.ptr[0u] == 63u) {
      if (((uint64_t)(v_s.len)) < 2u) {
        return wuffs_base__make_status(wuffs_xml__error__more);
      }
      if (v_s.ptr[1u] == 62u) {
        self->private_impl.f_to = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
        self->private_impl.f_pos = ((uint64_t)(self->private_impl.f_to + 2u));
        self->private_impl.f_token = 9u;
        self->private_impl.f_as_is = v_as_is;
        return wuffs_base__make_status(NULL);
      }
    }
    if (v_s.ptr[0u] == 13u) {
      v_as_is = false;
    }
    if ((v_n == 0u) || ((v_s.ptr[0u] < 32u) &&
        (v_s.ptr[0u] != 9u) &&
        (v_s.ptr[0u] != 10u) &&
        (v_s.ptr[0u] != 13u))) {
      self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  return wuffs_base__make_status(wuffs_xml__error__more);
}

// -------- func xml.scanner.section

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__section (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest) {
  wuffs_base__slice_u8 v_s = {0};
  uint64_t v_x = 0;
  uint64_t v_y = 0;
  uint64_t v_hit = 0;
  bool v_as_is = false;
  bool v_ended = false;
  bool v_bad = false;

  v_s = a_rest;
  self->private_impl.f_from = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  v_as_is = true;
  while (true) {
    while (((uint64_t)(v_s.len)) >= 8u) {
      v_x = wuffs_base__peek_u64le__no_bounds_check(v_s.ptr);
      v_y = (v_x ^ 6727636073941130589u);
      v_hit = (((uint64_t)(v_y - 72340172838076673u)) & (18446744073709551615u ^ v_y));
      v_hit |= (((uint64_t)(v_x - 2314885530818453536u)) & (18446744073709551615u ^ v_x));
      if ((v_hit & 9259542123273814144u) != 0u) {
        break;
      }
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 8u);
    }
    if (((uint64_t)(v_s.len)) < 1u) {
      break;
    }
    if (v_s.ptr[0u] == 93u) {
      if (((uint64_t)(v_s.len)) < 2u) {
        break;
      }
      if (v_s.ptr[1u] == 93u) {
        if (((uint64_t)(v_s.len)) < 3u) {
          break;
        }
        if (v_s.ptr[2u] == 62u) {
          v_ended = true;
          break;
        }
      }
    } else if (v_s.ptr[0u] == 13u) {
      v_as_is = false;
      if (((uint64_t)(v_s.len)) < 2u) {
        break;
      }
    } else if ((v_s.ptr[0u] < 32u) && (v_s.ptr[0u] != 9u) && (v_s.ptr[0u] != 10u)) {
      v_bad = true;
      break;
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  self->private_impl.f_to = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  self->private_impl.f_pos = self->private_impl.f_to;
  if (self->private_impl.f_to != self->private_impl.f_from) {
    self->private_impl.f_token = 7u;
    self->private_impl.f_as_is = v_as_is;
    return wuffs_base__make_status(NULL);
  }
  if (v_ended) {
    self->private_impl.f_token = 14u;
    self->private_impl.f_tag = 0u;
    self->private_impl.f_pos = ((uint64_t)(self->private_impl.f_to + 3u));
    return wuffs_base__make_status(NULL);
  }
  if (v_bad) {
    return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
  }
  return wuffs_base__make_status(wuffs_xml__error__more);
}

// -------- func xml.scanner.declaration

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__declaration (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest) {
  wuffs_base__slice_u8 v_s = {0};
  bool v_as_is = false;
  wuffs_base__status v_status = wuffs_base__make_status(NULL);

  v_s = a_rest;
  if (((uint64_t)(v_s.len)) < 4u) {
    return wuffs_base__make_status(wuffs_xml__error__more);
  }
  if ((v_s.ptr[2u] != 45u) || (v_s.ptr[3u] != 45u)) {
    if (((uint64_t)(v_s.len)) < 9u) {
      return wuffs_base__make_status(wuffs_xml__error__more);
    }
    if ((wuffs_base__peek_u64le__no_bounds_check(v_s.ptr) == 5789751444030890300u) && (v_s.ptr[8u] == 69u)) {
      v_status = wuffs_xml__scanner__doctype(self, a_src, wuffs_base__slice_u8__subslice_i(v_s, 9u));
      return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
    }
    if ((wuffs_base__peek_u64le__no_bounds_check(v_s.ptr) != 4707459271952638268u) || (v_s.ptr[8u] != 91u)) {
      self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    self->private_impl.f_token = 13u;
    self->private_impl.f_tag = 13u;
    self->private_impl.f_pos = ((uint64_t)(((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len)))) + 9u));
    return wuffs_base__make_status(NULL);
  }
  v_s = wuffs_base__slice_u8__subslice_i(v_s, 4u);
  self->private_impl.f_from = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  v_as_is = true;
  while (((uint64_t)(v_s.len)) >= 3u) {
    if ((v_s.ptr[0u] == 45u) && (v_s.ptr[1u] == 45u)) {
      self->private_impl.f_to = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
      if (v_s.ptr[2u] != 62u) {
        self->private_impl.f_pos = self->private_impl.f_to;
        return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
      }
      self->private_impl.f_pos = ((uint64_t)(self->private_impl.f_to + 3u));
      self->private_impl.f_token = 8u;
      self->private_impl.f_as_is = v_as_is;
      return wuffs_base__make_status(NULL);
    }
    if (v_s.ptr[0u] == 13u) {
      v_as_is = false;
    } else if ((v_s.ptr[0u] < 32u) && (v_s.ptr[0u] != 9u) && (v_s.ptr[0u] != 10u)) {
      self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  return wuffs_base__make_status(wuffs_xml__error__more);
}

// -------- func xml.scanner.doctype

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_xml__scanner__doctype (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_src,
    wuffs_base__slice_u8 a_rest) {
  wuffs_base__slice_u8 v_s = {0};
  uint64_t v_n = 0;
  uint8_t v_quote = 0;
  uint32_t v_wanted = 0;
  bool v_named = false;
  bool v_identified = false;

  v_s = a_rest;
  while (true) {
    v_n = wuffs_xml__scanner__spaces(self, v_s);
    if (v_n > ((uint64_t)(v_s.len))) {
      return wuffs_base__make_status(wuffs_xml__error__more);
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
    if (((uint64_t)(v_s.len)) < 1u) {
      return wuffs_base__make_status(wuffs_xml__error__more);
    }
    if (v_named && (v_wanted == 0u)) {
      if (v_s.ptr[0u] == 62u) {
        self->private_impl.f_token = 10u;
        self->private_impl.f_pos = ((uint64_t)(((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len)))) + 1u));
        return wuffs_base__make_status(NULL);
      }
      if (v_s.ptr[0u] == 91u) {
        self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
        return wuffs_base__make_status(wuffs_xml__error__a_document_type_declared_inside_the_document_which_is_not_read);
      }
    }
    if (v_n == 0u) {
      break;
    }
    if ( ! v_named) {
      v_n = wuffs_xml__scanner__name(self, v_s);
      if (v_n >= ((uint64_t)(v_s.len))) {
        return wuffs_base__make_status(wuffs_xml__error__more);
      }
      if (v_n == 0u) {
        break;
      }
      v_named = true;
      self->private_impl.f_name_from = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
      self->private_impl.f_name_to = ((uint64_t)(self->private_impl.f_name_from + v_n));
      v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
      continue;
    }
    if (v_wanted == 0u) {
      if (v_identified) {
        break;
      }
      if (((uint64_t)(v_s.len)) < 6u) {
        return wuffs_base__make_status(wuffs_xml__error__more);
      }
      if (wuffs_base__peek_u32le__no_bounds_check(v_s.ptr) == 1279415632u) {
        if ((v_s.ptr[4u] != 73u) || (v_s.ptr[5u] != 67u)) {
          break;
        }
        v_wanted = 2u;
      } else {
        if ((wuffs_base__peek_u32le__no_bounds_check(v_s.ptr) != 1414748499u) || (v_s.ptr[4u] != 69u) || (v_s.ptr[5u] != 77u)) {
          break;
        }
        v_wanted = 1u;
      }
      v_identified = true;
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 6u);
      continue;
    }
    v_quote = v_s.ptr[0u];
    if ((v_quote != 34u) && (v_quote != 39u)) {
      break;
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    while (true) {
      if (((uint64_t)(v_s.len)) < 1u) {
        return wuffs_base__make_status(wuffs_xml__error__more);
      }
      if (v_s.ptr[0u] == v_quote) {
        break;
      }
      if (((v_wanted == 2u) && (((uint8_t)(WUFFS_XML__CLASSES[v_s.ptr[0u]] & 8u)) == 0u)) || ((v_s.ptr[0u] < 32u) &&
          (v_s.ptr[0u] != 9u) &&
          (v_s.ptr[0u] != 10u) &&
          (v_s.ptr[0u] != 13u))) {
        goto label__all__break;
      }
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    }
    if (((uint64_t)(v_s.len)) < 1u) {
      return wuffs_base__make_status(wuffs_xml__error__more);
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    v_wanted -= 1u;
  }
  label__all__break:;
  self->private_impl.f_pos = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
}

// -------- func xml.scanner.unescape

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_xml__scanner__unescape (
    wuffs_xml__scanner* self,
    wuffs_base__slice_u8 a_dst,
    wuffs_base__slice_u8 a_src,
    bool a_value,
    bool a_references) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  wuffs_base__slice_u8 v_s = {0};
  wuffs_base__slice_u8 v_d = {0};
  uint8_t v_c = 0;
  uint32_t v_v = 0;
  uint32_t v_digit = 0;
  bool v_digits = false;
  uint64_t v_n = 0;

  v_s = a_src;
  v_d = a_dst;
  while (((uint64_t)(v_s.len)) >= 1u) {
    if (((uint64_t)(v_d.len)) < 4u) {
      return wuffs_base__make_status(wuffs_xml__error__more);
    }
    v_c = v_s.ptr[0u];
    if ((v_c != 38u) ||  ! a_references) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      if (v_c == 13u) {
        v_c = 10u;
        if (((uint64_t)(v_s.len)) >= 1u) {
          if (v_s.ptr[0u] == 10u) {
            v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
          }
        }
      }
      if (a_value && (v_c < 32u)) {
        v_c = 32u;
      }
      v_d.ptr[0u] = v_c;
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
      continue;
    }
    self->private_impl.f_consumed = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    v_v = 0u;
    v_digits = false;
    if (((uint64_t)(v_s.len)) < 2u) {
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    if (v_s.ptr[0u] == 35u) {
      if (v_s.ptr[1u] == 120u) {
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
        while (((uint64_t)(v_s.len)) >= 1u) {
          v_c = v_s.ptr[0u];
          if ((v_c >= 48u) && (v_c <= 57u)) {
            v_digit = ((uint32_t)(((uint8_t)(v_c - 48u))));
          } else if ((v_c >= 97u) && (v_c <= 102u)) {
            v_digit = (((uint32_t)(((uint8_t)(v_c - 97u)))) + 10u);
          } else if ((v_c >= 65u) && (v_c <= 70u)) {
            v_digit = (((uint32_t)(((uint8_t)(v_c - 65u)))) + 10u);
          } else {
            break;
          }
          if (v_v <= 1114111u) {
            v_v = ((uint32_t)(((uint32_t)(v_v * 16u)) + v_digit));
          }
          v_digits = true;
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
        }
      } else {
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
        while (((uint64_t)(v_s.len)) >= 1u) {
          v_c = v_s.ptr[0u];
          if ((v_c < 48u) || (v_c > 57u)) {
            break;
          }
          if (v_v <= 1114111u) {
            v_v = ((uint32_t)(((uint32_t)(v_v * 10u)) + ((uint32_t)(((uint8_t)(v_c - 48u))))));
          }
          v_digits = true;
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
        }
      }
      if ( ! v_digits) {
        return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
      }
    } else {
      v_n = wuffs_xml__scanner__name(self, v_s);
      if ((v_n == 0u) || (v_n >= ((uint64_t)(v_s.len)))) {
        return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
      }
      if ((v_n == 2u) && (((uint64_t)(v_s.len)) >= 2u)) {
        if (v_s.ptr[1u] == 116u) {
          if (v_s.ptr[0u] == 108u) {
            v_v = 60u;
          } else if (v_s.ptr[0u] == 103u) {
            v_v = 62u;
          }
        }
      } else if ((v_n == 3u) && (((uint64_t)(v_s.len)) >= 3u)) {
        if ((v_s.ptr[0u] == 97u) && (v_s.ptr[1u] == 109u) && (v_s.ptr[2u] == 112u)) {
          v_v = 38u;
        }
      } else if ((v_n == 4u) && (((uint64_t)(v_s.len)) >= 4u)) {
        if (wuffs_base__peek_u32le__no_bounds_check(v_s.ptr) == 1953461617u) {
          v_v = 34u;
        } else if (wuffs_base__peek_u32le__no_bounds_check(v_s.ptr) == 1936683105u) {
          v_v = 39u;
        }
      }
      if (v_n <= ((uint64_t)(v_s.len))) {
        v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
      }
    }
    if (((uint64_t)(v_s.len)) < 1u) {
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    if (v_s.ptr[0u] != 59u) {
      return wuffs_base__make_status(wuffs_xml__error__not_well_formed_invalid_token);
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    if ((v_v == 0u) &&  ! v_digits) {
      return wuffs_base__make_status(wuffs_xml__error__undefined_entity);
    }
    if (((v_v < 32u) &&
        (v_v != 9u) &&
        (v_v != 10u) &&
        (v_v != 13u)) ||
        ((v_v >= 55296u) && (v_v <= 57343u)) ||
        (v_v == 65534u) ||
        (v_v == 65535u) ||
        (v_v > 1114111u)) {
      return wuffs_base__make_status(wuffs_xml__error__reference_to_a_character_xml_cannot_carry);
    }
    if (((uint64_t)(v_d.len)) < 4u) {
      return wuffs_base__make_status(wuffs_xml__error__more);
    }
    if (v_v < 128u) {
      v_d.ptr[0u] = ((uint8_t)((v_v & 127u)));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
    } else if (v_v < 2048u) {
      v_d.ptr[0u] = ((uint8_t)((192u | ((v_v >> 6u) & 31u))));
      v_d.ptr[1u] = ((uint8_t)((128u | (v_v & 63u))));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 2u);
    } else if (v_v < 65536u) {
      v_d.ptr[0u] = ((uint8_t)((224u | ((v_v >> 12u) & 15u))));
      v_d.ptr[1u] = ((uint8_t)((128u | ((v_v >> 6u) & 63u))));
      v_d.ptr[2u] = ((uint8_t)((128u | (v_v & 63u))));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 3u);
    } else {
      v_d.ptr[0u] = ((uint8_t)((240u | ((v_v >> 18u) & 7u))));
      v_d.ptr[1u] = ((uint8_t)((128u | ((v_v >> 12u) & 63u))));
      v_d.ptr[2u] = ((uint8_t)((128u | ((v_v >> 6u) & 63u))));
      v_d.ptr[3u] = ((uint8_t)((128u | (v_v & 63u))));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 4u);
    }
  }
  self->private_impl.f_count = ((uint64_t)(((uint64_t)(a_dst.len)) - ((uint64_t)(v_d.len))));
  return wuffs_base__make_status(NULL);
}

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__XML)

#endif  // WUFFS_IMPLEMENTATION

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING BELOW.

#endif  // WUFFS_INCLUDE_GUARD__XML

#pragma clang attribute pop
