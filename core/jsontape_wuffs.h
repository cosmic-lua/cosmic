/* The C of core/jsontape.wuffs: do not edit it;
 * [`bin/wuffs-parsers`] writes it again.
 * wuffs-c 0.4.0-alpha.13
 * sha256 86709eb914109c8d1c27f0cacf1d650156ed77b8666dc6067ab863d94eef5c68 */

#pragma clang system_header
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)

#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__JSONTAPE

#ifndef WUFFS_INCLUDE_GUARD__JSONTAPE
#define WUFFS_INCLUDE_GUARD__JSONTAPE

#if defined(WUFFS_IMPLEMENTATION) && !defined(WUFFS_CONFIG__MODULES)
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__JSONTAPE
#define WUFFS_NONMONOLITHIC
#endif

#include "wuffs.h"

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING ABOVE.

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__JSONTAPE) || defined(WUFFS_NONMONOLITHIC)

// ---------------- Status Codes

extern const char wuffs_jsontape__error__the_text_holds_no_value[];
extern const char wuffs_jsontape__error__unexpected_content_after_document[];
extern const char wuffs_jsontape__error__unexpected_end_of_data[];
extern const char wuffs_jsontape__error__unclosed_multiline_comment[];
extern const char wuffs_jsontape__error__unexpected_character_expected_a_json_value[];
extern const char wuffs_jsontape__error__unexpected_character_expected_a_string_key[];
extern const char wuffs_jsontape__error__unexpected_character_expected_after_key[];
extern const char wuffs_jsontape__error__unexpected_character_expected_or_in_an_array[];
extern const char wuffs_jsontape__error__unexpected_character_expected_or_in_an_object[];
extern const char wuffs_jsontape__error__trailing_comma_is_not_allowed[];
extern const char wuffs_jsontape__error__too_deep[];
extern const char wuffs_jsontape__error__unexpected_control_character_in_string[];
extern const char wuffs_jsontape__error__invalid_escaped_sequence_in_string[];
extern const char wuffs_jsontape__error__invalid_high_surrogate_in_string[];
extern const char wuffs_jsontape__error__no_low_surrogate_in_string[];
extern const char wuffs_jsontape__error__invalid_low_surrogate_in_string[];
extern const char wuffs_jsontape__error__octal_escape_is_not_allowed[];
extern const char wuffs_jsontape__error__invalid_number_escape[];
extern const char wuffs_jsontape__error__invalid_hex_escape[];
extern const char wuffs_jsontape__error__unexpected_character_in_key[];
extern const char wuffs_jsontape__error__invalid_literal_expected_true[];
extern const char wuffs_jsontape__error__invalid_literal_expected_false[];
extern const char wuffs_jsontape__error__invalid_literal_expected_null[];
extern const char wuffs_jsontape__error__no_digit_after_sign[];
extern const char wuffs_jsontape__error__number_with_leading_zero_is_not_allowed[];
extern const char wuffs_jsontape__error__no_digit_after_decimal_point[];
extern const char wuffs_jsontape__error__no_digit_after_exponent_sign[];
extern const char wuffs_jsontape__error__invalid_hex_number[];

// ---------------- Public Consts

#define WUFFS_JSONTAPE__NULL 0u

#define WUFFS_JSONTAPE__FALSE 1u

#define WUFFS_JSONTAPE__TRUE 2u

#define WUFFS_JSONTAPE__ARRAY 3u

#define WUFFS_JSONTAPE__OBJECT 4u

#define WUFFS_JSONTAPE__CLOSE 5u

#define WUFFS_JSONTAPE__STRING 6u

#define WUFFS_JSONTAPE__INTEGER 7u

#define WUFFS_JSONTAPE__DECIMAL 8u

#define WUFFS_JSONTAPE__TEXT 9u

#define WUFFS_JSONTAPE__ESCAPED 16u

#define WUFFS_JSONTAPE__NEGATIVE 16u

#define WUFFS_JSONTAPE__WHOLE 32u

#define WUFFS_JSONTAPE__INEXACT 64u

#define WUFFS_JSONTAPE__JSON5 1u

#define WUFFS_JSONTAPE__HASH 2u

#define WUFFS_JSONTAPE__LONE 4u

#define WUFFS_JSONTAPE__NUMBERS 8u

// ---------------- Struct Declarations

typedef struct wuffs_jsontape__reader__struct wuffs_jsontape__reader;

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
  wuffs_jsontape__reader__initialize(
      wuffs_jsontape__reader* self,
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options);

  size_t
  sizeof__wuffs_jsontape__reader(void);

  // ---------------- Allocs

  // These functions allocate and initialize Wuffs structs. They return NULL if
  // memory allocation fails. If they return non-NULL, there is no need to call
  // wuffs_foo__bar__initialize, but the caller is responsible for eventually
  // calling free on the returned pointer. That pointer is effectively a C++
  // std::unique_ptr<T, wuffs_unique_ptr_deleter>.

  wuffs_jsontape__reader*
  wuffs_jsontape__reader__alloc(void);

  // ---------------- Upcasts

  // ---------------- Public Function Prototypes

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_jsontape__reader__begin(
      wuffs_jsontape__reader* self,
      uint32_t a_limit,
      uint32_t a_options);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_jsontape__reader__at(
      const wuffs_jsontape__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_jsontape__reader__wrote(
      const wuffs_jsontape__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_jsontape__reader__done(
      const wuffs_jsontape__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_jsontape__reader__unescaped(
      const wuffs_jsontape__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_jsontape__reader__read(
      wuffs_jsontape__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_jsontape__reader__unescape(
      wuffs_jsontape__reader* self,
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

struct wuffs_jsontape__reader__struct {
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
    uint32_t f_f_state;
    bool f_f_first;
    bool f_f_object;
    bool f_f_done;
    bool f_f_json5;
    bool f_f_hash;
    bool f_f_lone;
    bool f_f_numbers;
    uint32_t f_f_limit;
    uint32_t f_f_depth;
    uint64_t f_f_count;
    uint64_t f_f_comma;
    bool f_f_escaped;
    uint64_t f_f_word;
    uint64_t f_f_digits;
    uint32_t f_f_wrote;
    uint64_t f_f_unescaped;
    uint64_t f_f_counts[1000];
    uint32_t f_f_opens[1000];
    uint64_t f_f_tape[2048];
  } private_impl;

#ifdef __cplusplus
#if defined(WUFFS_BASE__HAVE_UNIQUE_PTR)
  using unique_ptr = std::unique_ptr<wuffs_jsontape__reader, wuffs_unique_ptr_deleter>;

  // On failure, the alloc_etc functions return nullptr. They don't throw.

  static inline unique_ptr
  alloc() {
    return unique_ptr(wuffs_jsontape__reader__alloc());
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
  wuffs_jsontape__reader__struct() = delete;
  wuffs_jsontape__reader__struct(const wuffs_jsontape__reader__struct&) = delete;
  wuffs_jsontape__reader__struct& operator=(
      const wuffs_jsontape__reader__struct&) = delete;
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
    return wuffs_jsontape__reader__initialize(
        this, sizeof_star_self, wuffs_version, options);
  }

  inline wuffs_base__empty_struct
  begin(
      uint32_t a_limit,
      uint32_t a_options) {
    return wuffs_jsontape__reader__begin(this, a_limit, a_options);
  }

  inline uint64_t
  at() const {
    return wuffs_jsontape__reader__at(this);
  }

  inline uint32_t
  wrote() const {
    return wuffs_jsontape__reader__wrote(this);
  }

  inline uint32_t
  done() const {
    return wuffs_jsontape__reader__done(this);
  }

  inline uint64_t
  unescaped() const {
    return wuffs_jsontape__reader__unescaped(this);
  }

  inline wuffs_base__status
  read(
      wuffs_base__slice_u8 a_src) {
    return wuffs_jsontape__reader__read(this, a_src);
  }

  inline wuffs_base__empty_struct
  unescape(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src) {
    return wuffs_jsontape__reader__unescape(this, a_dst, a_src);
  }

#endif  // __cplusplus
};  // struct wuffs_jsontape__reader__struct

#endif  // defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__JSONTAPE) || defined(WUFFS_NONMONOLITHIC)

// ‼ WUFFS C HEADER ENDS HERE.
#ifdef WUFFS_IMPLEMENTATION

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__JSONTAPE)

// ---------------- Status Codes Implementations

const char wuffs_jsontape__error__the_text_holds_no_value[] = "#jsontape: the text holds no value";
const char wuffs_jsontape__error__unexpected_content_after_document[] = "#jsontape: unexpected content after document";
const char wuffs_jsontape__error__unexpected_end_of_data[] = "#jsontape: unexpected end of data";
const char wuffs_jsontape__error__unclosed_multiline_comment[] = "#jsontape: unclosed multiline comment";
const char wuffs_jsontape__error__unexpected_character_expected_a_json_value[] = "#jsontape: unexpected character, expected a JSON value";
const char wuffs_jsontape__error__unexpected_character_expected_a_string_key[] = "#jsontape: unexpected character, expected a string key";
const char wuffs_jsontape__error__unexpected_character_expected_after_key[] = "#jsontape: unexpected character, expected ':' after key";
const char wuffs_jsontape__error__unexpected_character_expected_or_in_an_array[] = "#jsontape: unexpected character, expected ',' or ']' in an array";
const char wuffs_jsontape__error__unexpected_character_expected_or_in_an_object[] = "#jsontape: unexpected character, expected ',' or '}' in an object";
const char wuffs_jsontape__error__trailing_comma_is_not_allowed[] = "#jsontape: trailing comma is not allowed";
const char wuffs_jsontape__error__too_deep[] = "#jsontape: too deep";
const char wuffs_jsontape__error__unexpected_control_character_in_string[] = "#jsontape: unexpected control character in string";
const char wuffs_jsontape__error__invalid_escaped_sequence_in_string[] = "#jsontape: invalid escaped sequence in string";
const char wuffs_jsontape__error__invalid_high_surrogate_in_string[] = "#jsontape: invalid high surrogate in string";
const char wuffs_jsontape__error__no_low_surrogate_in_string[] = "#jsontape: no low surrogate in string";
const char wuffs_jsontape__error__invalid_low_surrogate_in_string[] = "#jsontape: invalid low surrogate in string";
const char wuffs_jsontape__error__octal_escape_is_not_allowed[] = "#jsontape: octal escape is not allowed";
const char wuffs_jsontape__error__invalid_number_escape[] = "#jsontape: invalid number escape";
const char wuffs_jsontape__error__invalid_hex_escape[] = "#jsontape: invalid hex escape";
const char wuffs_jsontape__error__unexpected_character_in_key[] = "#jsontape: unexpected character in key";
const char wuffs_jsontape__error__invalid_literal_expected_true[] = "#jsontape: invalid literal, expected 'true'";
const char wuffs_jsontape__error__invalid_literal_expected_false[] = "#jsontape: invalid literal, expected 'false'";
const char wuffs_jsontape__error__invalid_literal_expected_null[] = "#jsontape: invalid literal, expected 'null'";
const char wuffs_jsontape__error__no_digit_after_sign[] = "#jsontape: no digit after sign";
const char wuffs_jsontape__error__number_with_leading_zero_is_not_allowed[] = "#jsontape: number with leading zero is not allowed";
const char wuffs_jsontape__error__no_digit_after_decimal_point[] = "#jsontape: no digit after decimal point";
const char wuffs_jsontape__error__no_digit_after_exponent_sign[] = "#jsontape: no digit after exponent sign";
const char wuffs_jsontape__error__invalid_hex_number[] = "#jsontape: invalid hex number";

// ---------------- Private Consts

#define WUFFS_JSONTAPE__VALUE 0u

#define WUFFS_JSONTAPE__KEY 1u

#define WUFFS_JSONTAPE__COLON 2u

#define WUFFS_JSONTAPE__AFTER 3u

#define WUFFS_JSONTAPE__PAST 65535u

static const uint32_t
WUFFS_JSONTAPE__TENS[8] WUFFS_BASE__POTENTIALLY_UNUSED = {
  100000000u, 10u, 100u, 1000u, 10000u, 100000u, 1000000u, 10000000u,
};

static const uint8_t
WUFFS_JSONTAPE__PLAIN[256] WUFFS_BASE__POTENTIALLY_UNUSED = {
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 34u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 47u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
  0u, 0u, 0u, 0u, 92u, 0u, 0u, 0u,
  0u, 0u, 8u, 0u, 0u, 0u, 12u, 0u,
  0u, 0u, 0u, 0u, 0u, 0u, 10u, 0u,
  0u, 0u, 13u, 0u, 9u, 0u, 0u, 0u,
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
  0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u,
};

// ---------------- Private Initializer Prototypes

// ---------------- Private Function Prototypes

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_jsontape__reader__space (
    const wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_s);

WUFFS_BASE__GENERATED_C_CODE
static bool
wuffs_jsontape__reader__ends_line (
    const wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_s);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__gap (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src);

WUFFS_BASE__GENERATED_C_CODE
static uint32_t
wuffs_jsontape__reader__hex4 (
    const wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_s);

WUFFS_BASE__GENERATED_C_CODE
static uint8_t
wuffs_jsontape__reader__hex (
    const wuffs_jsontape__reader* self,
    uint8_t a_c);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__unicode (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__escaped (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src,
    uint8_t a_quote);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__name (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src);

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_jsontape__reader__word5 (
    const wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_s);

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__number5 (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src);

// ---------------- VTables

// ---------------- Initializer Implementations

wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
wuffs_jsontape__reader__initialize (
    wuffs_jsontape__reader* self,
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

wuffs_jsontape__reader*
wuffs_jsontape__reader__alloc (void) {
  wuffs_jsontape__reader* x =
      (wuffs_jsontape__reader*)(calloc(1, sizeof(wuffs_jsontape__reader)));
  if (!x) {
    return NULL;
  }
  if (wuffs_jsontape__reader__initialize(
      x, sizeof(wuffs_jsontape__reader), WUFFS_VERSION, WUFFS_INITIALIZE__ALREADY_ZEROED).repr) {
    free(x);
    return NULL;
  }
  return x;
}

size_t
sizeof__wuffs_jsontape__reader (void) {
  return sizeof(wuffs_jsontape__reader);
}

// ---------------- Function Implementations

// -------- func jsontape.reader.begin

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_jsontape__reader__begin (
    wuffs_jsontape__reader* self,
    uint32_t a_limit,
    uint32_t a_options) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }
  if (a_limit > 1000) {
    self->private_impl.magic = WUFFS_BASE__DISABLED;
    return wuffs_base__make_empty_struct();
  }

  self->private_impl.f_f_at = 0u;
  self->private_impl.f_f_state = 0u;
  self->private_impl.f_f_first = false;
  self->private_impl.f_f_object = false;
  self->private_impl.f_f_done = false;
  self->private_impl.f_f_json5 = ((a_options & 1u) != 0u);
  self->private_impl.f_f_hash = ((a_options & 2u) != 0u);
  self->private_impl.f_f_lone = ((a_options & 4u) != 0u);
  self->private_impl.f_f_numbers = ((a_options & 8u) != 0u);
  self->private_impl.f_f_limit = a_limit;
  self->private_impl.f_f_depth = 0u;
  self->private_impl.f_f_count = 0u;
  self->private_impl.f_f_wrote = 0u;
  return wuffs_base__make_empty_struct();
}

// -------- func jsontape.reader.at

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_jsontape__reader__at (
    const wuffs_jsontape__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_at;
}

// -------- func jsontape.reader.wrote

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_jsontape__reader__wrote (
    const wuffs_jsontape__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_wrote;
}

// -------- func jsontape.reader.done

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_jsontape__reader__done (
    const wuffs_jsontape__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  if (self->private_impl.f_f_done) {
    return 1u;
  }
  return 0u;
}

// -------- func jsontape.reader.unescaped

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_jsontape__reader__unescaped (
    const wuffs_jsontape__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_unescaped;
}

// -------- func jsontape.reader.read

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_jsontape__reader__read (
    wuffs_jsontape__reader* self,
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
  wuffs_base__slice_u8 v_head = {0};
  uint32_t v_o = 0;
  uint32_t v_i = 0;
  uint32_t v_state = 0;
  uint32_t v_depth = 0;
  bool v_first = false;
  bool v_object = false;
  bool v_wide = false;
  uint64_t v_count = 0;
  uint32_t v_open = 0;
  uint8_t v_c = 0;
  uint64_t v_start = 0;
  uint64_t v_length = 0;
  uint64_t v_w = 0;
  uint64_t v_x = 0;
  uint64_t v_m = 0;
  uint64_t v_k = 0;
  uint64_t v_mark = 0;
  uint64_t v_digits = 0;
  uint64_t v_seen = 0;
  uint64_t v_power = 0;
  uint64_t v_tail = 0;
  bool v_minus = false;
  wuffs_base__status v_status = wuffs_base__make_status(NULL);

  v_i = self->private_impl.f_f_depth;
  while (v_i > 0u) {
    v_i -= 1u;
    if (self->private_impl.f_f_opens[v_i] == 65535u) {
      break;
    }
    self->private_impl.f_f_opens[v_i] = 65535u;
  }
  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  v_state = self->private_impl.f_f_state;
  v_depth = self->private_impl.f_f_depth;
  v_first = self->private_impl.f_f_first;
  v_object = self->private_impl.f_f_object;
  v_count = self->private_impl.f_f_count;
  v_wide = (self->private_impl.f_f_json5 || self->private_impl.f_f_hash);
  while (true) {
    if (v_o > 2044u) {
      break;
    }
    while (((uint64_t)(v_rest.len)) > 0u) {
      v_c = v_rest.ptr[0u];
      if ((v_c > 32u) || ((v_c != 32u) &&
          (v_c != 10u) &&
          (v_c != 13u) &&
          (v_c != 9u))) {
        break;
      }
      v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
      while (((uint64_t)(v_rest.len)) >= 8u) {
        if (wuffs_base__peek_u64le__no_bounds_check(v_rest.ptr) != 2314885530818453536u) {
          break;
        }
        v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 8u);
      }
    }
    if (v_wide && (((uint64_t)(v_rest.len)) > 0u)) {
      v_c = v_rest.ptr[0u];
      if ((v_c < 32u) ||
          (v_c == 47u) ||
          (v_c == 35u) ||
          (v_c >= 128u)) {
        v_start = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
        self->private_impl.f_f_at = v_start;
        v_status = wuffs_jsontape__reader__gap(self, a_src);
        if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
          v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
        }
        if ( ! wuffs_base__status__is_ok(&v_status)) {
          break;
        }
        if (self->private_impl.f_f_at != v_start) {
          continue;
        }
        if (v_o > 2044u) {
          break;
        }
      }
    }
    if (v_state == 3u) {
      if (v_depth <= 0u) {
        if (((uint64_t)(v_rest.len)) > 0u) {
          v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_content_after_document);
          break;
        }
        self->private_impl.f_f_done = true;
        break;
      }
      if (((uint64_t)(v_rest.len)) <= 0u) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_end_of_data);
        break;
      }
      v_c = v_rest.ptr[0u];
      if (v_c == 44u) {
        if (v_wide) {
          self->private_impl.f_f_comma = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
        }
        v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
        v_count += 1u;
        v_first = false;
        v_state = 0u;
        if (v_object) {
          v_state = 1u;
        }
        continue;
      }
      if (v_object) {
        if (v_c != 125u) {
          v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_character_expected_or_in_an_object);
          break;
        }
      } else if (v_c != 93u) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_character_expected_or_in_an_array);
        break;
      }
      v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
      v_depth -= 1u;
      if ( ! v_first) {
        v_count += 1u;
      }
      if (v_depth < 1000u) {
        v_open = self->private_impl.f_f_opens[v_depth];
        if (v_open < 2048u) {
          self->private_impl.f_f_tape[v_open] |= ((uint64_t)(v_count << 8u));
        }
        v_count = (self->private_impl.f_f_counts[v_depth] >> 1u);
        v_object = ((self->private_impl.f_f_counts[v_depth] & 1u) != 0u);
      }
      self->private_impl.f_f_tape[v_o] = ((uint64_t)(5u));
      v_o += 1u;
      v_first = false;
      continue;
    }
    if (((uint64_t)(v_rest.len)) <= 0u) {
      v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_end_of_data);
      if (v_depth == 0u) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__the_text_holds_no_value);
      }
      break;
    }
    v_c = v_rest.ptr[0u];
    if (v_state == 2u) {
      if (v_c != 58u) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_character_expected_after_key);
        break;
      }
      v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
      v_state = 0u;
      continue;
    }
    if ((v_c == 34u) || ((v_c == 39u) && self->private_impl.f_f_json5)) {
      v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
      v_start = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
      v_mark = ((uint64_t)(6u));
      if (v_c == 34u) {
        while (((uint64_t)(v_rest.len)) >= 8u) {
          v_w = wuffs_base__peek_u64le__no_bounds_check(v_rest.ptr);
          v_x = (v_w ^ 2459565876494606882u);
          v_m = (((uint64_t)(v_x - 72340172838076673u)) & (18446744073709551615u ^ v_x));
          v_x = (v_w ^ 6655295901103053916u);
          v_m |= (((uint64_t)(v_x - 72340172838076673u)) & (18446744073709551615u ^ v_x));
          v_m |= (((uint64_t)(v_w - 2314885530818453536u)) & (18446744073709551615u ^ v_w));
          v_m &= 9259542123273814144u;
          if (v_m != 0u) {
            v_m &= ((uint64_t)(0u - v_m));
            v_k = ((((uint64_t)((v_m >> 7u) * 283686952306183u)) >> 56u) & 7u);
            v_rest = wuffs_base__slice_u8__subslice_i(v_rest, v_k);
            break;
          }
          v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 8u);
        }
        while (((uint64_t)(v_rest.len)) > 0u) {
          if ((v_rest.ptr[0u] == 34u) || (v_rest.ptr[0u] == 92u) || (v_rest.ptr[0u] < 32u)) {
            break;
          }
          v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
        }
      }
      if (((uint64_t)(v_rest.len)) <= 0u) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_end_of_data);
        break;
      }
      if ((v_rest.ptr[0u] != 34u) || (v_c != 34u)) {
        self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
        v_status = wuffs_jsontape__reader__escaped(self, a_src, v_c);
        if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
          v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
        }
        if ( ! wuffs_base__status__is_ok(&v_status)) {
          break;
        }
        if (self->private_impl.f_f_escaped) {
          v_mark |= ((uint64_t)(16u));
        }
      }
      v_length = ((uint64_t)(((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len)))) - v_start));
      if (((uint64_t)(v_rest.len)) > 0u) {
        v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
      }
      if (v_o > 2044u) {
        break;
      }
      self->private_impl.f_f_tape[v_o] = (v_mark | ((uint64_t)(v_length << 8u)));
      self->private_impl.f_f_tape[(v_o + 1u)] = v_start;
      v_o += 2u;
      v_first = false;
      if (v_state != 1u) {
        v_state = 3u;
        if (((uint64_t)(v_rest.len)) > 0u) {
          if ((v_rest.ptr[0u] == 44u) && (v_depth > 0u)) {
            if (v_wide) {
              self->private_impl.f_f_comma = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
            }
            v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
            v_count += 1u;
            v_state = 0u;
            if (v_object) {
              v_state = 1u;
            }
          }
        }
        continue;
      }
      v_state = 2u;
      if (((uint64_t)(v_rest.len)) > 0u) {
        if (v_rest.ptr[0u] == 58u) {
          v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
          v_state = 0u;
        }
      }
      continue;
    }
    if (v_state == 1u) {
      if (v_c == 125u) {
        if ( ! v_first) {
          if ( ! self->private_impl.f_f_json5) {
            v_status = wuffs_base__make_status(wuffs_jsontape__error__trailing_comma_is_not_allowed);
            if (v_wide && (self->private_impl.f_f_comma <= ((uint64_t)(a_src.len)))) {
              v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_comma);
            }
            break;
          }
          v_first = true;
        }
        v_state = 3u;
        continue;
      }
      v_start = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
      self->private_impl.f_f_at = v_start;
      if (self->private_impl.f_f_json5) {
        v_status = wuffs_jsontape__reader__name(self, a_src);
        if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
          v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
        }
        if ( ! wuffs_base__status__is_ok(&v_status)) {
          break;
        }
      }
      if (self->private_impl.f_f_at == v_start) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_character_expected_a_string_key);
        break;
      }
      if (v_o > 2044u) {
        break;
      }
      v_mark = ((uint64_t)(6u));
      if (self->private_impl.f_f_escaped) {
        v_mark |= ((uint64_t)(16u));
      }
      self->private_impl.f_f_tape[v_o] = (v_mark | ((uint64_t)(((uint64_t)(self->private_impl.f_f_at - v_start)) << 8u)));
      self->private_impl.f_f_tape[(v_o + 1u)] = v_start;
      v_o += 2u;
      v_first = false;
      v_state = 2u;
      continue;
    }
    if ((v_c == 91u) || (v_c == 123u)) {
      if ((v_depth >= self->private_impl.f_f_limit) || (v_depth >= 1000u)) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__too_deep);
        break;
      }
      v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
      self->private_impl.f_f_counts[v_depth] = ((uint64_t)(v_count << 1u));
      if (v_object) {
        self->private_impl.f_f_counts[v_depth] |= 1u;
      }
      self->private_impl.f_f_opens[v_depth] = v_o;
      v_depth += 1u;
      v_count = 0u;
      v_first = true;
      if (v_c == 91u) {
        self->private_impl.f_f_tape[v_o] = ((uint64_t)(3u));
        v_object = false;
        v_state = 0u;
      } else {
        self->private_impl.f_f_tape[v_o] = ((uint64_t)(4u));
        v_object = true;
        v_state = 1u;
      }
      v_o += 1u;
      continue;
    }
    if ((v_c == 93u) && (v_depth > 0u) &&  ! v_object) {
      if ( ! v_first) {
        if ( ! self->private_impl.f_f_json5) {
          v_status = wuffs_base__make_status(wuffs_jsontape__error__trailing_comma_is_not_allowed);
          if (v_wide && (self->private_impl.f_f_comma <= ((uint64_t)(a_src.len)))) {
            v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_comma);
          }
          break;
        }
        v_first = true;
      }
      v_state = 3u;
      continue;
    }
    if (((v_c >= 48u) && (v_c <= 57u)) || (v_c == 45u) || (self->private_impl.f_f_json5 && ((v_c == 43u) || (v_c == 46u)))) {
      v_start = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
      if (self->private_impl.f_f_json5) {
        self->private_impl.f_f_at = v_start;
        v_status = wuffs_jsontape__reader__number5(self, a_src);
        if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
          v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
        }
        if ( ! wuffs_base__status__is_ok(&v_status)) {
          break;
        }
        if (self->private_impl.f_f_at == v_start) {
          v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_character_expected_a_json_value);
          break;
        }
        v_mark = self->private_impl.f_f_word;
        v_digits = self->private_impl.f_f_digits;
        if (v_o > 2044u) {
          break;
        }
      } else {
        v_mark = ((uint64_t)(40u));
        v_minus = (v_c == 45u);
        if (v_minus) {
          v_mark |= ((uint64_t)(16u));
          v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
        }
        v_digits = 0u;
        v_power = 0u;
        v_head = v_rest;
        v_length = ((uint64_t)(v_rest.len));
        while (((uint64_t)(v_rest.len)) > 0u) {
          v_c = ((uint8_t)(v_rest.ptr[0u] - 48u));
          if (v_c > 9u) {
            break;
          }
          v_digits = ((uint64_t)(((uint64_t)(v_digits * 10u)) + ((uint64_t)(v_c))));
          v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
        }
        v_seen = ((uint64_t)(v_length - ((uint64_t)(v_rest.len))));
        if (v_seen <= 0u) {
          v_status = wuffs_base__make_status(wuffs_jsontape__error__no_digit_after_sign);
          break;
        }
        if (((uint64_t)(v_head.len)) > 0u) {
          if (v_head.ptr[0u] == 48u) {
            if (v_seen > 1u) {
              v_status = wuffs_base__make_status(wuffs_jsontape__error__number_with_leading_zero_is_not_allowed);
              v_rest = v_head;
              break;
            }
            v_seen = 0u;
          }
        }
        if (((uint64_t)(v_rest.len)) > 0u) {
          if (v_rest.ptr[0u] == 46u) {
            v_mark &= 18446744073709551583u;
            v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
            v_length = ((uint64_t)(v_rest.len));
            if (v_seen == 0u) {
              while (((uint64_t)(v_rest.len)) > 0u) {
                if (v_rest.ptr[0u] != 48u) {
                  break;
                }
                v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
              }
            }
            v_tail = ((uint64_t)(v_rest.len));
            while (((uint64_t)(v_rest.len)) >= 8u) {
              v_w = wuffs_base__peek_u64le__no_bounds_check(v_rest.ptr);
              v_x = (((v_w & 17361641481138401520u) | ((((uint64_t)(v_w + 434041037028460038u)) & 17361641481138401520u) >> 4u)) ^ 3689348814741910323u);
              v_k = 0u;
              if (v_x != 0u) {
                v_m = ((v_x | ((uint64_t)(v_x + 9187201950435737471u))) & 9259542123273814144u);
                v_m &= ((uint64_t)(0u - v_m));
                v_k = ((((uint64_t)((v_m >> 7u) * 283686952306183u)) >> 56u) & 7u);
                if (v_k <= 0u) {
                  break;
                }
                v_w = ((uint64_t)(v_w << ((8u - v_k) * 8u)));
              }
              v_w = (((uint64_t)((v_w & 1085102592571150095u) * 2561u)) >> 8u);
              v_w = (((uint64_t)((v_w & 71777214294589695u) * 6553601u)) >> 16u);
              v_w = (((uint64_t)((v_w & 281470681808895u) * 42949672960001u)) >> 32u);
              v_digits = ((uint64_t)(((uint64_t)(v_digits * ((uint64_t)(WUFFS_JSONTAPE__TENS[v_k])))) + v_w));
              if (v_k > 0u) {
                v_rest = wuffs_base__slice_u8__subslice_i(v_rest, v_k);
                break;
              }
              v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 8u);
            }
            while (((uint64_t)(v_rest.len)) > 0u) {
              v_c = ((uint8_t)(v_rest.ptr[0u] - 48u));
              if (v_c > 9u) {
                break;
              }
              v_digits = ((uint64_t)(((uint64_t)(v_digits * 10u)) + ((uint64_t)(v_c))));
              v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
            }
            v_seen += ((uint64_t)(v_tail - ((uint64_t)(v_rest.len))));
            v_power = ((uint64_t)(((uint64_t)(v_rest.len)) - v_length));
            if (v_power == 0u) {
              v_status = wuffs_base__make_status(wuffs_jsontape__error__no_digit_after_decimal_point);
              break;
            }
          }
        }
        if (((uint64_t)(v_rest.len)) > 0u) {
          if (((uint8_t)(v_rest.ptr[0u] | 32u)) == 101u) {
            v_mark &= 18446744073709551583u;
            v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
            v_minus = false;
            if (((uint64_t)(v_rest.len)) > 0u) {
              v_c = v_rest.ptr[0u];
              if ((v_c == 45u) || (v_c == 43u)) {
                v_minus = (v_c == 45u);
                v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
              }
            }
            v_length = ((uint64_t)(v_rest.len));
            v_w = 0u;
            while (((uint64_t)(v_rest.len)) > 0u) {
              v_c = ((uint8_t)(v_rest.ptr[0u] - 48u));
              if (v_c > 9u) {
                break;
              }
              if (v_w < 100000u) {
                v_w = ((uint64_t)(((uint64_t)(v_w * 10u)) + ((uint64_t)(v_c))));
              } else {
                v_mark |= ((uint64_t)(64u));
              }
              v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
            }
            if (v_length == ((uint64_t)(v_rest.len))) {
              v_status = wuffs_base__make_status(wuffs_jsontape__error__no_digit_after_exponent_sign);
              break;
            }
            if (v_minus) {
              v_w = ((uint64_t)(0u - v_w));
            }
            v_power += v_w;
          }
        }
        if ((v_seen > 19u) || (((uint64_t)(v_power + 1073741824u)) > 2147483648u)) {
          v_mark |= ((uint64_t)(64u));
        }
        v_mark |= ((uint64_t)(v_power << 32u));
      }
      if (self->private_impl.f_f_numbers) {
        v_mark = ((uint64_t)(9u));
      } else if (((v_mark & 96u) == 32u) && ((v_digits <= 9223372036854775807u) || ((v_digits == 9223372036854775808u) && ((v_mark & 16u) != 0u)))) {
        if ((v_mark & 16u) != 0u) {
          v_digits = ((uint64_t)(0u - v_digits));
        }
        self->private_impl.f_f_tape[v_o] = ((uint64_t)(7u));
        self->private_impl.f_f_tape[(v_o + 1u)] = v_digits;
        v_o += 2u;
        v_first = false;
        v_state = 3u;
        if (((uint64_t)(v_rest.len)) > 0u) {
          if ((v_rest.ptr[0u] == 44u) && (v_depth > 0u)) {
            if (v_wide) {
              self->private_impl.f_f_comma = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
            }
            v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
            v_count += 1u;
            v_state = 0u;
            if (v_object) {
              v_state = 1u;
            }
          }
        }
        continue;
      }
      v_length = ((uint64_t)(((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len)))) - v_start));
      if ((v_mark & 15u) == 9u) {
        self->private_impl.f_f_tape[v_o] = v_mark;
        self->private_impl.f_f_tape[(v_o + 1u)] = v_start;
        self->private_impl.f_f_tape[(v_o + 2u)] = v_length;
        v_o += 3u;
      } else {
        self->private_impl.f_f_tape[v_o] = v_mark;
        self->private_impl.f_f_tape[(v_o + 1u)] = v_digits;
        self->private_impl.f_f_tape[(v_o + 2u)] = v_start;
        self->private_impl.f_f_tape[(v_o + 3u)] = v_length;
        v_o += 4u;
      }
      v_first = false;
      v_state = 3u;
      if (((uint64_t)(v_rest.len)) > 0u) {
        if ((v_rest.ptr[0u] == 44u) && (v_depth > 0u)) {
          if (v_wide) {
            self->private_impl.f_f_comma = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
          }
          v_rest = wuffs_base__slice_u8__subslice_i(v_rest, 1u);
          v_count += 1u;
          v_state = 0u;
          if (v_object) {
            v_state = 1u;
          }
        }
      }
      continue;
    }
    v_w = 0u;
    if (((uint64_t)(v_rest.len)) >= 4u) {
      v_w = ((uint64_t)(wuffs_base__peek_u32le__no_bounds_check(v_rest.ptr)));
    }
    if (v_c == 116u) {
      if (v_w != 1702195828u) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__invalid_literal_expected_true);
        break;
      }
      v_length = 4u;
      v_mark = ((uint64_t)(2u));
    } else if (v_c == 102u) {
      v_length = 0u;
      if ((v_w == 1936482662u) && (((uint64_t)(v_rest.len)) >= 5u)) {
        if (v_rest.ptr[4u] == 101u) {
          v_length = 5u;
        }
      }
      if (v_length == 0u) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__invalid_literal_expected_false);
        break;
      }
      v_mark = ((uint64_t)(1u));
    } else if (v_w == 1819047278u) {
      v_length = 4u;
      v_mark = ((uint64_t)(0u));
    } else {
      v_length = 0u;
      if (self->private_impl.f_f_json5) {
        v_length = wuffs_jsontape__reader__word5(self, v_rest);
      }
      if ((v_length == 0u) || (v_length > ((uint64_t)(v_rest.len)))) {
        v_status = wuffs_base__make_status(wuffs_jsontape__error__unexpected_character_expected_a_json_value);
        if (v_c == 110u) {
          v_status = wuffs_base__make_status(wuffs_jsontape__error__invalid_literal_expected_null);
        }
        break;
      }
      self->private_impl.f_f_tape[v_o] = ((uint64_t)(9u));
      self->private_impl.f_f_tape[(v_o + 1u)] = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
      self->private_impl.f_f_tape[(v_o + 2u)] = v_length;
      v_o += 3u;
      v_rest = wuffs_base__slice_u8__subslice_i(v_rest, v_length);
      v_first = false;
      v_state = 3u;
      continue;
    }
    if (v_length <= ((uint64_t)(v_rest.len))) {
      v_rest = wuffs_base__slice_u8__subslice_i(v_rest, v_length);
    }
    if (v_o > 2044u) {
      break;
    }
    self->private_impl.f_f_tape[v_o] = v_mark;
    v_o += 1u;
    v_first = false;
    v_state = 3u;
  }
  self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_rest.len))));
  self->private_impl.f_f_wrote = v_o;
  self->private_impl.f_f_state = v_state;
  self->private_impl.f_f_depth = v_depth;
  self->private_impl.f_f_first = v_first;
  self->private_impl.f_f_object = v_object;
  self->private_impl.f_f_count = v_count;
  return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
}

// -------- func jsontape.reader.space

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_jsontape__reader__space (
    const wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_s) {
  uint32_t v_w = 0;
  uint8_t v_c = 0;

  if (((uint64_t)(a_s.len)) < 2u) {
    return 0u;
  }
  if ((a_s.ptr[0u] == 194u) && (a_s.ptr[1u] == 160u)) {
    return 2u;
  }
  if (((uint64_t)(a_s.len)) < 3u) {
    return 0u;
  }
  v_w = wuffs_base__peek_u24le__no_bounds_check(a_s.ptr);
  if ((v_w == 8428257u) ||
      (v_w == 10453474u) ||
      (v_w == 8421603u) ||
      (v_w == 12565487u)) {
    return 3u;
  }
  v_c = a_s.ptr[2u];
  if (((v_w & 65535u) == 32994u) && ((v_c <= 138u) ||
      (v_c == 168u) ||
      (v_c == 169u) ||
      (v_c == 175u))) {
    return 3u;
  }
  return 0u;
}

// -------- func jsontape.reader.ends_line

WUFFS_BASE__GENERATED_C_CODE
static bool
wuffs_jsontape__reader__ends_line (
    const wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_s) {
  uint32_t v_w = 0;

  if (((uint64_t)(a_s.len)) < 3u) {
    return false;
  }
  v_w = wuffs_base__peek_u24le__no_bounds_check(a_s.ptr);
  return ((v_w == 11043042u) || (v_w == 11108578u));
}

// -------- func jsontape.reader.gap

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__gap (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src) {
  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  uint8_t v_d = 0;
  uint64_t v_n = 0;

  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_s = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  while (((uint64_t)(v_s.len)) > 0u) {
    v_c = v_s.ptr[0u];
    v_d = 0u;
    if (((uint64_t)(v_s.len)) > 1u) {
      v_d = v_s.ptr[1u];
    }
    if ((v_c == 32u) ||
        (v_c == 10u) ||
        (v_c == 13u) ||
        (v_c == 9u) ||
        (self->private_impl.f_f_json5 && ((v_c == 11u) || (v_c == 12u)))) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    } else if ((self->private_impl.f_f_hash && (v_c == 35u)) || (self->private_impl.f_f_json5 && (v_c == 47u) && (v_d == 47u))) {
      while (((uint64_t)(v_s.len)) > 0u) {
        if ((v_s.ptr[0u] == 10u) || (v_s.ptr[0u] == 13u)) {
          break;
        }
        if (self->private_impl.f_f_json5 && wuffs_jsontape__reader__ends_line(self, v_s)) {
          break;
        }
        if (((uint64_t)(v_s.len)) > 0u) {
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
        }
      }
    } else if (self->private_impl.f_f_json5 && (v_c == 47u) && (v_d == 42u)) {
      if (((uint64_t)(v_s.len)) >= 2u) {
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
      }
      while (true) {
        if (((uint64_t)(v_s.len)) < 2u) {
          self->private_impl.f_f_at = ((uint64_t)(a_src.len));
          return wuffs_base__make_status(wuffs_jsontape__error__unclosed_multiline_comment);
        }
        if ((v_s.ptr[0u] == 42u) && (v_s.ptr[1u] == 47u)) {
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
          break;
        }
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      }
    } else {
      v_n = 0u;
      if (self->private_impl.f_f_json5) {
        v_n = wuffs_jsontape__reader__space(self, v_s);
      }
      if ((v_n == 0u) || (v_n > ((uint64_t)(v_s.len)))) {
        break;
      }
      v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
    }
  }
  self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  return wuffs_base__make_status(NULL);
}

// -------- func jsontape.reader.hex4

WUFFS_BASE__GENERATED_C_CODE
static uint32_t
wuffs_jsontape__reader__hex4 (
    const wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_s) {
  uint64_t v_i = 0;
  uint32_t v_v = 0;
  uint8_t v_c = 0;

  while (v_i < 4u) {
    if (v_i >= ((uint64_t)(a_s.len))) {
      return 65536u;
    }
    v_c = wuffs_jsontape__reader__hex(self, a_s.ptr[v_i]);
    if (v_c > 15u) {
      return 65536u;
    }
    v_v = (((v_v & 4095u) << 4u) | ((uint32_t)(v_c)));
    v_i += 1u;
  }
  return (v_v & 65535u);
}

// -------- func jsontape.reader.hex

WUFFS_BASE__GENERATED_C_CODE
static uint8_t
wuffs_jsontape__reader__hex (
    const wuffs_jsontape__reader* self,
    uint8_t a_c) {
  uint8_t v_d = 0;

  v_d = ((uint8_t)(a_c - 48u));
  if (v_d <= 9u) {
    return v_d;
  }
  v_d = ((uint8_t)(((uint8_t)(a_c | 32u)) - 97u));
  if (v_d <= 5u) {
    return ((uint8_t)(v_d + 10u));
  }
  return 16u;
}

// -------- func jsontape.reader.unicode

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__unicode (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src) {
  wuffs_base__slice_u8 v_s = {0};
  uint32_t v_v = 0;
  uint32_t v_low = 0;
  bool v_next = false;

  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_s = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  if (((uint64_t)(v_s.len)) < 2u) {
    return wuffs_base__make_status(wuffs_jsontape__error__invalid_escaped_sequence_in_string);
  }
  v_v = wuffs_jsontape__reader__hex4(self, wuffs_base__slice_u8__subslice_i(v_s, 2u));
  if (v_v > 65535u) {
    return wuffs_base__make_status(wuffs_jsontape__error__invalid_escaped_sequence_in_string);
  }
  if ((v_v < 55296u) || (v_v > 57343u)) {
    self->private_impl.f_f_at += 6u;
    return wuffs_base__make_status(NULL);
  }
  if (v_v <= 56319u) {
    if (((uint64_t)(v_s.len)) >= 8u) {
      v_next = ((v_s.ptr[6u] == 92u) && (v_s.ptr[7u] == 117u));
      v_low = wuffs_jsontape__reader__hex4(self, wuffs_base__slice_u8__subslice_i(v_s, 8u));
      if (v_next && (v_low >= 56320u) && (v_low <= 57343u)) {
        self->private_impl.f_f_at += 12u;
        return wuffs_base__make_status(NULL);
      }
    }
  }
  if (self->private_impl.f_f_lone) {
    self->private_impl.f_f_at += 6u;
    return wuffs_base__make_status(NULL);
  }
  if (v_v > 56319u) {
    return wuffs_base__make_status(wuffs_jsontape__error__invalid_high_surrogate_in_string);
  } else if (v_next) {
    return wuffs_base__make_status(wuffs_jsontape__error__invalid_low_surrogate_in_string);
  }
  return wuffs_base__make_status(wuffs_jsontape__error__no_low_surrogate_in_string);
}

// -------- func jsontape.reader.escaped

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__escaped (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src,
    uint8_t a_quote) {
  uint64_t v_w = 0;
  uint64_t v_x = 0;
  uint64_t v_m = 0;
  uint64_t v_k = 0;
  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  wuffs_base__status v_status = wuffs_base__make_status(NULL);

  self->private_impl.f_f_escaped = false;
  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_s = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  while (true) {
    v_c = 0u;
    if (((uint64_t)(v_s.len)) > 0u) {
      v_c = v_s.ptr[0u];
    }
    while ((v_c != 92u) && (a_quote == 34u) && (((uint64_t)(v_s.len)) >= 8u)) {
      v_w = wuffs_base__peek_u64le__no_bounds_check(v_s.ptr);
      v_x = (v_w ^ 2459565876494606882u);
      v_m = (((uint64_t)(v_x - 72340172838076673u)) & (18446744073709551615u ^ v_x));
      v_x = (v_w ^ 6655295901103053916u);
      v_m |= (((uint64_t)(v_x - 72340172838076673u)) & (18446744073709551615u ^ v_x));
      v_m |= (((uint64_t)(v_w - 2314885530818453536u)) & (18446744073709551615u ^ v_w));
      v_m &= 9259542123273814144u;
      if (v_m != 0u) {
        v_m &= ((uint64_t)(0u - v_m));
        v_k = ((((uint64_t)((v_m >> 7u) * 283686952306183u)) >> 56u) & 7u);
        v_s = wuffs_base__slice_u8__subslice_i(v_s, v_k);
        break;
      }
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 8u);
    }
    while (((uint64_t)(v_s.len)) > 0u) {
      v_c = v_s.ptr[0u];
      if ((v_c == a_quote) || (v_c == 92u) || (v_c < 32u)) {
        break;
      }
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    }
    self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
    if (((uint64_t)(v_s.len)) <= 0u) {
      return wuffs_base__make_status(wuffs_jsontape__error__unexpected_end_of_data);
    }
    v_c = v_s.ptr[0u];
    if (v_c == a_quote) {
      return wuffs_base__make_status(NULL);
    } else if (v_c != 92u) {
      return wuffs_base__make_status(wuffs_jsontape__error__unexpected_control_character_in_string);
    }
    self->private_impl.f_f_escaped = true;
    if (((uint64_t)(v_s.len)) < 2u) {
      self->private_impl.f_f_at = ((uint64_t)(a_src.len));
      return wuffs_base__make_status(wuffs_jsontape__error__unexpected_end_of_data);
    }
    v_c = v_s.ptr[1u];
    if (WUFFS_JSONTAPE__PLAIN[v_c] != 0u) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
    } else if (v_c == 117u) {
      v_status = wuffs_jsontape__reader__unicode(self, a_src);
      if ( ! wuffs_base__status__is_ok(&v_status)) {
        return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
      }
      if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
        v_s = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
      }
    } else if ( ! self->private_impl.f_f_json5) {
      return wuffs_base__make_status(wuffs_jsontape__error__invalid_escaped_sequence_in_string);
    } else if (v_c == 120u) {
      if (((uint64_t)(v_s.len)) < 4u) {
        return wuffs_base__make_status(wuffs_jsontape__error__invalid_hex_escape);
      }
      if ((wuffs_jsontape__reader__hex(self, v_s.ptr[2u]) > 15u) || (wuffs_jsontape__reader__hex(self, v_s.ptr[3u]) > 15u)) {
        return wuffs_base__make_status(wuffs_jsontape__error__invalid_hex_escape);
      }
      if (((uint64_t)(v_s.len)) >= 4u) {
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 4u);
      }
    } else if ((v_c >= 49u) && (v_c <= 57u)) {
      return wuffs_base__make_status(wuffs_jsontape__error__invalid_number_escape);
    } else {
      if ((v_c == 48u) && (((uint64_t)(v_s.len)) >= 3u)) {
        if ((v_s.ptr[2u] >= 48u) && (v_s.ptr[2u] <= 57u)) {
          return wuffs_base__make_status(wuffs_jsontape__error__octal_escape_is_not_allowed);
        }
      }
      if ((v_c < 32u) && (v_c != 10u) && (v_c != 13u)) {
        self->private_impl.f_f_at += 1u;
        return wuffs_base__make_status(wuffs_jsontape__error__unexpected_control_character_in_string);
      }
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
      if ((v_c == 13u) && (((uint64_t)(v_s.len)) > 0u)) {
        if (v_s.ptr[0u] == 10u) {
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
        }
      }
    }
  }
  return wuffs_base__make_status(NULL);
}

// -------- func jsontape.reader.name

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__name (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src) {
  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  uint8_t v_letter = 0;
  uint64_t v_start = 0;
  wuffs_base__status v_status = wuffs_base__make_status(NULL);

  self->private_impl.f_f_escaped = false;
  v_start = self->private_impl.f_f_at;
  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_s = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  while (((uint64_t)(v_s.len)) > 0u) {
    v_c = v_s.ptr[0u];
    v_letter = ((uint8_t)(v_c | 32u));
    if (((v_letter >= 97u) && (v_letter <= 122u)) ||
        (v_c == 95u) ||
        (v_c == 36u) ||
        ((v_c >= 48u) && (v_c <= 57u) && (self->private_impl.f_f_at != v_start))) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    } else if (v_c == 92u) {
      v_letter = 0u;
      if (((uint64_t)(v_s.len)) >= 2u) {
        v_letter = v_s.ptr[1u];
      }
      if (v_letter != 117u) {
        return wuffs_base__make_status(wuffs_jsontape__error__unexpected_character_in_key);
      }
      self->private_impl.f_f_escaped = true;
      v_status = wuffs_jsontape__reader__unicode(self, a_src);
      if ( ! wuffs_base__status__is_ok(&v_status)) {
        return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
      }
      if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
        v_s = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
      }
    } else {
      if ((v_c < 128u) || (wuffs_jsontape__reader__space(self, v_s) != 0u)) {
        break;
      }
      if (((uint64_t)(v_s.len)) > 0u) {
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      }
    }
    self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  }
  return wuffs_base__make_status(NULL);
}

// -------- func jsontape.reader.word5

WUFFS_BASE__GENERATED_C_CODE
static uint64_t
wuffs_jsontape__reader__word5 (
    const wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_s) {
  uint32_t v_w = 0;

  if (((uint64_t)(a_s.len)) < 3u) {
    return 0u;
  }
  v_w = (wuffs_base__peek_u24le__no_bounds_check(a_s.ptr) | 2105376u);
  if (v_w == 7233902u) {
    return 3u;
  } else if (v_w != 6712937u) {
    return 0u;
  }
  if (((uint64_t)(a_s.len)) < 4u) {
    return 3u;
  }
  if (((uint8_t)(a_s.ptr[3u] | 32u)) != 105u) {
    return 3u;
  }
  if (((uint64_t)(a_s.len)) >= 8u) {
    if ((wuffs_base__peek_u64le__no_bounds_check(a_s.ptr) | 2314885530818453536u) == 8751735898823356009u) {
      return 8u;
    }
  }
  return 0u;
}

// -------- func jsontape.reader.number5

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__status
wuffs_jsontape__reader__number5 (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_src) {
  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  uint64_t v_n = 0;
  uint64_t v_before = 0;
  uint64_t v_after = 0;
  uint64_t v_length = 0;
  bool v_zero = false;

  self->private_impl.f_f_word = ((uint64_t)(40u));
  self->private_impl.f_f_digits = 0u;
  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_s = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  if (((uint64_t)(v_s.len)) <= 0u) {
    return wuffs_base__make_status(NULL);
  }
  v_c = v_s.ptr[0u];
  if ((v_c == 43u) || (v_c == 45u)) {
    if (v_c == 45u) {
      self->private_impl.f_f_word |= ((uint64_t)(16u));
    }
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  v_n = wuffs_jsontape__reader__word5(self, v_s);
  if ((v_n > 0u) && (v_n <= ((uint64_t)(v_s.len)))) {
    v_s = wuffs_base__slice_u8__subslice_i(v_s, v_n);
    self->private_impl.f_f_word = ((uint64_t)(9u));
    self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
    return wuffs_base__make_status(NULL);
  }
  if (((uint64_t)(v_s.len)) >= 2u) {
    if ((v_s.ptr[0u] == 48u) && (((uint8_t)(v_s.ptr[1u] | 32u)) == 120u)) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
      v_length = ((uint64_t)(v_s.len));
      while (((uint64_t)(v_s.len)) > 0u) {
        v_c = wuffs_jsontape__reader__hex(self, v_s.ptr[0u]);
        if (v_c > 15u) {
          break;
        }
        if (self->private_impl.f_f_digits > 1152921504606846975u) {
          self->private_impl.f_f_word |= ((uint64_t)(64u));
        }
        self->private_impl.f_f_digits = (((uint64_t)(self->private_impl.f_f_digits << 4u)) | ((uint64_t)(v_c)));
        if (((uint64_t)(v_s.len)) > 0u) {
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
        }
      }
      self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
      if (v_length == ((uint64_t)(v_s.len))) {
        return wuffs_base__make_status(wuffs_jsontape__error__invalid_hex_number);
      }
      return wuffs_base__make_status(NULL);
    }
  }
  if (((uint64_t)(v_s.len)) > 0u) {
    v_zero = (v_s.ptr[0u] == 48u);
  }
  v_length = ((uint64_t)(v_s.len));
  while (((uint64_t)(v_s.len)) > 0u) {
    v_c = ((uint8_t)(v_s.ptr[0u] - 48u));
    if (v_c > 9u) {
      break;
    }
    self->private_impl.f_f_digits = ((uint64_t)(((uint64_t)(self->private_impl.f_f_digits * 10u)) + ((uint64_t)(v_c))));
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  v_before = ((uint64_t)(v_length - ((uint64_t)(v_s.len))));
  if (v_zero && (v_before > 1u)) {
    self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - v_length));
    return wuffs_base__make_status(wuffs_jsontape__error__number_with_leading_zero_is_not_allowed);
  }
  if (v_before > 19u) {
    self->private_impl.f_f_word |= ((uint64_t)(64u));
  }
  if (((uint64_t)(v_s.len)) > 0u) {
    if (v_s.ptr[0u] == 46u) {
      self->private_impl.f_f_word = ((self->private_impl.f_f_word | ((uint64_t)(64u))) & 18446744073709551583u);
      v_length = ((uint64_t)(v_s.len));
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      while (((uint64_t)(v_s.len)) > 0u) {
        if ((v_s.ptr[0u] < 48u) || (v_s.ptr[0u] > 57u)) {
          break;
        }
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      }
      v_after = ((uint64_t)(((uint64_t)(v_length - 1u)) - ((uint64_t)(v_s.len))));
    }
  }
  if ((v_before == 0u) && (v_after == 0u)) {
    if (((uint64_t)(((uint64_t)(a_src.len)) - v_length)) == self->private_impl.f_f_at) {
      return wuffs_base__make_status(NULL);
    }
    self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - v_length));
    return wuffs_base__make_status(wuffs_jsontape__error__no_digit_after_sign);
  }
  if (((uint64_t)(v_s.len)) > 0u) {
    if (((uint8_t)(v_s.ptr[0u] | 32u)) == 101u) {
      self->private_impl.f_f_word = ((self->private_impl.f_f_word | ((uint64_t)(64u))) & 18446744073709551583u);
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      if (((uint64_t)(v_s.len)) > 0u) {
        if ((v_s.ptr[0u] == 45u) || (v_s.ptr[0u] == 43u)) {
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
        }
      }
      v_length = ((uint64_t)(v_s.len));
      while (((uint64_t)(v_s.len)) > 0u) {
        if ((v_s.ptr[0u] < 48u) || (v_s.ptr[0u] > 57u)) {
          break;
        }
        v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      }
      if (v_length == ((uint64_t)(v_s.len))) {
        self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
        return wuffs_base__make_status(wuffs_jsontape__error__no_digit_after_exponent_sign);
      }
    }
  }
  self->private_impl.f_f_at = ((uint64_t)(((uint64_t)(a_src.len)) - ((uint64_t)(v_s.len))));
  return wuffs_base__make_status(NULL);
}

// -------- func jsontape.reader.unescape

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_jsontape__reader__unescape (
    wuffs_jsontape__reader* self,
    wuffs_base__slice_u8 a_dst,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }

  wuffs_base__slice_u8 v_d = {0};
  wuffs_base__slice_u8 v_s = {0};
  uint8_t v_c = 0;
  uint32_t v_v = 0;
  uint32_t v_low = 0;
  uint64_t v_w = 0;
  uint64_t v_x = 0;
  uint64_t v_m = 0;
  uint64_t v_k = 0;

  v_d = a_dst;
  v_s = a_src;
  while (((uint64_t)(v_s.len)) > 0u) {
    if ((v_s.ptr[0u] != 92u) && (((uint64_t)(v_s.len)) >= 8u) && (((uint64_t)(v_d.len)) >= 8u)) {
      v_w = wuffs_base__peek_u64le__no_bounds_check(v_s.ptr);
      wuffs_base__poke_u64le__no_bounds_check(v_d.ptr, v_w);
      v_x = (v_w ^ 6655295901103053916u);
      v_m = ((((uint64_t)(v_x - 72340172838076673u)) & (18446744073709551615u ^ v_x)) & 9259542123273814144u);
      if (v_m == 0u) {
        if ((((uint64_t)(v_s.len)) >= 8u) && (((uint64_t)(v_d.len)) >= 8u)) {
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 8u);
          v_d = wuffs_base__slice_u8__subslice_i(v_d, 8u);
        }
        continue;
      }
      v_m &= ((uint64_t)(0u - v_m));
      v_k = ((((uint64_t)((v_m >> 7u) * 283686952306183u)) >> 56u) & 7u);
      if ((v_k <= ((uint64_t)(v_s.len))) && (v_k <= ((uint64_t)(v_d.len)))) {
        v_s = wuffs_base__slice_u8__subslice_i(v_s, v_k);
        v_d = wuffs_base__slice_u8__subslice_i(v_d, v_k);
      }
    }
    if ((((uint64_t)(v_s.len)) <= 0u) || (((uint64_t)(v_d.len)) <= 0u)) {
      break;
    }
    v_c = v_s.ptr[0u];
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    if ((v_c != 92u) || (((uint64_t)(v_s.len)) <= 0u)) {
      v_d.ptr[0u] = v_c;
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
      continue;
    }
    v_c = v_s.ptr[0u];
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    if (WUFFS_JSONTAPE__PLAIN[v_c] != 0u) {
      v_d.ptr[0u] = WUFFS_JSONTAPE__PLAIN[v_c];
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
      continue;
    }
    if (v_c != 117u) {
      if ((v_c == 10u) || (v_c == 13u)) {
        if ((v_c == 13u) && (((uint64_t)(v_s.len)) > 0u)) {
          if (v_s.ptr[0u] == 10u) {
            v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
          }
        }
        continue;
      } else if ((v_c == 226u) && (((uint64_t)(v_s.len)) >= 2u)) {
        if ((v_s.ptr[0u] == 128u) && ((v_s.ptr[1u] == 168u) || (v_s.ptr[1u] == 169u))) {
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
          continue;
        }
      } else if (v_c == 120u) {
        if (((uint64_t)(v_s.len)) >= 2u) {
          v_v = (((uint32_t)(((uint8_t)(wuffs_jsontape__reader__hex(self, v_s.ptr[0u]) & 15u)))) * 16u);
          v_v += ((uint32_t)(((uint8_t)(wuffs_jsontape__reader__hex(self, v_s.ptr[1u]) & 15u))));
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 2u);
          if (v_v < 128u) {
            v_d.ptr[0u] = ((uint8_t)(v_v));
            v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
          } else if (((uint64_t)(v_d.len)) >= 2u) {
            v_d.ptr[0u] = ((uint8_t)((192u | (v_v >> 6u))));
            v_d.ptr[1u] = ((uint8_t)((128u | (v_v & 63u))));
            v_d = wuffs_base__slice_u8__subslice_i(v_d, 2u);
          }
          continue;
        }
      }
      if (v_c == 97u) {
        v_c = 7u;
      } else if (v_c == 118u) {
        v_c = 11u;
      } else if (v_c == 101u) {
        v_c = 27u;
      } else if (v_c == 48u) {
        v_c = 0u;
      }
      v_d.ptr[0u] = v_c;
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
      continue;
    }
    v_v = wuffs_jsontape__reader__hex4(self, v_s);
    if (((uint64_t)(v_s.len)) >= 4u) {
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 4u);
    }
    if ((v_v >= 55296u) && (v_v <= 57343u)) {
      v_low = 0u;
      if ((v_v <= 56319u) && (((uint64_t)(v_s.len)) >= 6u)) {
        if ((v_s.ptr[0u] == 92u) && (v_s.ptr[1u] == 117u)) {
          v_low = wuffs_jsontape__reader__hex4(self, wuffs_base__slice_u8__subslice_i(v_s, 2u));
        }
      }
      if ((v_low >= 56320u) && (v_low <= 57343u)) {
        if (((uint64_t)(v_s.len)) >= 6u) {
          v_s = wuffs_base__slice_u8__subslice_i(v_s, 6u);
        }
        v_v = (65536u + (((v_v & 1023u) << 10u) | (v_low & 1023u)));
        if (((uint64_t)(v_d.len)) >= 4u) {
          v_d.ptr[0u] = ((uint8_t)((240u | ((v_v >> 18u) & 7u))));
          v_d.ptr[1u] = ((uint8_t)((128u | ((v_v >> 12u) & 63u))));
          v_d.ptr[2u] = ((uint8_t)((128u | ((v_v >> 6u) & 63u))));
          v_d.ptr[3u] = ((uint8_t)((128u | (v_v & 63u))));
          v_d = wuffs_base__slice_u8__subslice_i(v_d, 4u);
        }
        continue;
      }
      v_v = 65533u;
    }
    if (v_v < 128u) {
      v_d.ptr[0u] = ((uint8_t)((v_v & 127u)));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
    } else if (v_v < 2048u) {
      if (((uint64_t)(v_d.len)) >= 2u) {
        v_d.ptr[0u] = ((uint8_t)((192u | ((v_v >> 6u) & 31u))));
        v_d.ptr[1u] = ((uint8_t)((128u | (v_v & 63u))));
        v_d = wuffs_base__slice_u8__subslice_i(v_d, 2u);
      }
    } else if (((uint64_t)(v_d.len)) >= 3u) {
      v_d.ptr[0u] = ((uint8_t)((224u | ((v_v >> 12u) & 15u))));
      v_d.ptr[1u] = ((uint8_t)((128u | ((v_v >> 6u) & 63u))));
      v_d.ptr[2u] = ((uint8_t)((128u | (v_v & 63u))));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 3u);
    }
  }
  self->private_impl.f_f_unescaped = ((uint64_t)(((uint64_t)(a_dst.len)) - ((uint64_t)(v_d.len))));
  return wuffs_base__make_empty_struct();
}

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__JSONTAPE)

#endif  // WUFFS_IMPLEMENTATION

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING BELOW.

#endif  // WUFFS_INCLUDE_GUARD__JSONTAPE

#pragma clang attribute pop
