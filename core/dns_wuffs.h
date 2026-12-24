/* The C of core/dns.wuffs: do not edit it;
 * [`bin/wuffs-parsers`] writes it again.
 * wuffs-c 0.4.0-alpha.13
 * sha256 7bb87c13144a79b72979e6014ac98114ed13426d7403c006e832ce5fcd1c2b58 */

#pragma clang system_header
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)

#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__DNS

#ifndef WUFFS_INCLUDE_GUARD__DNS
#define WUFFS_INCLUDE_GUARD__DNS

#if defined(WUFFS_IMPLEMENTATION) && !defined(WUFFS_CONFIG__MODULES)
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__DNS
#define WUFFS_NONMONOLITHIC
#endif

#include "wuffs.h"

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING ABOVE.

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__DNS) || defined(WUFFS_NONMONOLITHIC)

// ---------------- Status Codes

extern const char wuffs_dns__error__the_message_is_shorter_than_a_header[];
extern const char wuffs_dns__error__the_header_counts_more_questions_and_records_than_the_message_holds[];
extern const char wuffs_dns__error__the_message_ends_inside_a_name[];
extern const char wuffs_dns__error__a_compression_pointer_does_not_lead_back[];
extern const char wuffs_dns__error__a_compression_pointer_leads_into_the_header[];
extern const char wuffs_dns__error__a_name_follows_more_than_127_compression_pointers[];
extern const char wuffs_dns__error__a_name_is_longer_than_255_bytes[];
extern const char wuffs_dns__error__a_label_starts_with_reserved_bits[];
extern const char wuffs_dns__error__the_message_ends_inside_a_question[];
extern const char wuffs_dns__error__the_message_ends_inside_a_record[];
extern const char wuffs_dns__error__the_message_ends_inside_the_data_of_a_record[];
extern const char wuffs_dns__error__the_data_of_a_record_is_not_the_length_the_record_gives[];
extern const char wuffs_dns__error__a_param_runs_past_the_end_of_its_svcb_or_https_record[];
extern const char wuffs_dns__error__a_param_of_an_svcb_or_https_record_is_not_of_its_shape[];
extern const char wuffs_dns__error__the_params_of_an_svcb_or_https_record_are_not_in_the_order_of_their_keys[];
extern const char wuffs_dns__error__short_output[];

// ---------------- Public Consts

// ---------------- Struct Declarations

typedef struct wuffs_dns__reader__struct wuffs_dns__reader;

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
  wuffs_dns__reader__initialize(
      wuffs_dns__reader* self,
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options);

  size_t
  sizeof__wuffs_dns__reader(void);

  // ---------------- Allocs

  // These functions allocate and initialize Wuffs structs. They return NULL if
  // memory allocation fails. If they return non-NULL, there is no need to call
  // wuffs_foo__bar__initialize, but the caller is responsible for eventually
  // calling free on the returned pointer. That pointer is effectively a C++
  // std::unique_ptr<T, wuffs_unique_ptr_deleter>.

  wuffs_dns__reader*
  wuffs_dns__reader__alloc(void);

  // ---------------- Upcasts

  // ---------------- Public Function Prototypes

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_dns__reader__id(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_dns__reader__flags(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_dns__reader__count(
      const wuffs_dns__reader* self,
      uint32_t a_section);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_dns__reader__type(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_dns__reader__class(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_dns__reader__ttl(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint32_t
  wuffs_dns__reader__value(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_dns__reader__text(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_dns__reader__first(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_dns__reader__end(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_dns__reader__length(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_dns__reader__left(
      const wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__header(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__name(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__question(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__record(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
  wuffs_dns__reader__skip(
      wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__close_record(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__close_param(
      wuffs_dns__reader* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__bytes(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src,
      uint64_t a_length);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__byte(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__short(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__long(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__string(
      wuffs_dns__reader* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_dns__reader__param(
      wuffs_dns__reader* self,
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

struct wuffs_dns__reader__struct {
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
    uint64_t f_f_limit;
    uint64_t f_f_stop;
    uint32_t f_f_counts[4];
    uint32_t f_f_id;
    uint32_t f_f_flags;
    uint32_t f_f_type;
    uint32_t f_f_class;
    uint32_t f_f_ttl;
    uint32_t f_f_value;
    uint32_t f_f_key;
    uint64_t f_f_text;
    uint64_t f_f_first;
    uint64_t f_f_end;
    uint64_t f_f_length;
  } private_impl;

#ifdef __cplusplus
#if defined(WUFFS_BASE__HAVE_UNIQUE_PTR)
  using unique_ptr = std::unique_ptr<wuffs_dns__reader, wuffs_unique_ptr_deleter>;

  // On failure, the alloc_etc functions return nullptr. They don't throw.

  static inline unique_ptr
  alloc() {
    return unique_ptr(wuffs_dns__reader__alloc());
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
  wuffs_dns__reader__struct() = delete;
  wuffs_dns__reader__struct(const wuffs_dns__reader__struct&) = delete;
  wuffs_dns__reader__struct& operator=(
      const wuffs_dns__reader__struct&) = delete;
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
    return wuffs_dns__reader__initialize(
        this, sizeof_star_self, wuffs_version, options);
  }

  inline uint32_t
  id() const {
    return wuffs_dns__reader__id(this);
  }

  inline uint32_t
  flags() const {
    return wuffs_dns__reader__flags(this);
  }

  inline uint32_t
  count(
      uint32_t a_section) const {
    return wuffs_dns__reader__count(this, a_section);
  }

  inline uint32_t
  type() const {
    return wuffs_dns__reader__type(this);
  }

  inline uint32_t
  class() const {
    return wuffs_dns__reader__class(this);
  }

  inline uint32_t
  ttl() const {
    return wuffs_dns__reader__ttl(this);
  }

  inline uint32_t
  value() const {
    return wuffs_dns__reader__value(this);
  }

  inline uint64_t
  text() const {
    return wuffs_dns__reader__text(this);
  }

  inline uint64_t
  first() const {
    return wuffs_dns__reader__first(this);
  }

  inline uint64_t
  end() const {
    return wuffs_dns__reader__end(this);
  }

  inline uint64_t
  length() const {
    return wuffs_dns__reader__length(this);
  }

  inline uint64_t
  left() const {
    return wuffs_dns__reader__left(this);
  }

  inline wuffs_base__status
  header(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__header(this, a_src);
  }

  inline wuffs_base__status
  name(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__name(this, a_dst, a_src);
  }

  inline wuffs_base__status
  question(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__question(this, a_src);
  }

  inline wuffs_base__status
  record(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__record(this, a_src);
  }

  inline wuffs_base__empty_struct
  skip() {
    return wuffs_dns__reader__skip(this);
  }

  inline wuffs_base__status
  close_record(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__close_record(this, a_src);
  }

  inline wuffs_base__status
  close_param() {
    return wuffs_dns__reader__close_param(this);
  }

  inline wuffs_base__status
  bytes(
      wuffs_base__slice_u8 a_src,
      uint64_t a_length) {
    return wuffs_dns__reader__bytes(this, a_src, a_length);
  }

  inline wuffs_base__status
  byte(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__byte(this, a_src);
  }

  inline wuffs_base__status
  short(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__short(this, a_src);
  }

  inline wuffs_base__status
  long(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__long(this, a_src);
  }

  inline wuffs_base__status
  string(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__string(this, a_src);
  }

  inline wuffs_base__status
  param(
      wuffs_base__slice_u8 a_src) {
    return wuffs_dns__reader__param(this, a_src);
  }

#endif  // __cplusplus
};  // struct wuffs_dns__reader__struct

#endif  // defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__DNS) || defined(WUFFS_NONMONOLITHIC)

// ‼ WUFFS C HEADER ENDS HERE.
#ifdef WUFFS_IMPLEMENTATION

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__DNS)

// ---------------- Status Codes Implementations

const char wuffs_dns__error__the_message_is_shorter_than_a_header[] = "#dns: the message is shorter than a header";
const char wuffs_dns__error__the_header_counts_more_questions_and_records_than_the_message_holds[] = "#dns: the header counts more questions and records than the message holds";
const char wuffs_dns__error__the_message_ends_inside_a_name[] = "#dns: the message ends inside a name";
const char wuffs_dns__error__a_compression_pointer_does_not_lead_back[] = "#dns: a compression pointer does not lead back";
const char wuffs_dns__error__a_compression_pointer_leads_into_the_header[] = "#dns: a compression pointer leads into the header";
const char wuffs_dns__error__a_name_follows_more_than_127_compression_pointers[] = "#dns: a name follows more than 127 compression pointers";
const char wuffs_dns__error__a_name_is_longer_than_255_bytes[] = "#dns: a name is longer than 255 bytes";
const char wuffs_dns__error__a_label_starts_with_reserved_bits[] = "#dns: a label starts with reserved bits";
const char wuffs_dns__error__the_message_ends_inside_a_question[] = "#dns: the message ends inside a question";
const char wuffs_dns__error__the_message_ends_inside_a_record[] = "#dns: the message ends inside a record";
const char wuffs_dns__error__the_message_ends_inside_the_data_of_a_record[] = "#dns: the message ends inside the data of a record";
const char wuffs_dns__error__the_data_of_a_record_is_not_the_length_the_record_gives[] = "#dns: the data of a record is not the length the record gives";
const char wuffs_dns__error__a_param_runs_past_the_end_of_its_svcb_or_https_record[] = "#dns: a param runs past the end of its SVCB or HTTPS record";
const char wuffs_dns__error__a_param_of_an_svcb_or_https_record_is_not_of_its_shape[] = "#dns: a param of an SVCB or HTTPS record is not of its shape";
const char wuffs_dns__error__the_params_of_an_svcb_or_https_record_are_not_in_the_order_of_their_keys[] = "#dns: the params of an SVCB or HTTPS record are not in the order of their keys";
const char wuffs_dns__error__short_output[] = "#dns: short output";

// ---------------- Private Consts

// ---------------- Private Initializer Prototypes

// ---------------- Private Function Prototypes

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__empty_struct
wuffs_dns__reader__find (
    wuffs_dns__reader* self,
    wuffs_base__slice_u8 a_src,
    uint64_t a_at,
    uint64_t a_length);

// ---------------- VTables

// ---------------- Initializer Implementations

wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
wuffs_dns__reader__initialize (
    wuffs_dns__reader* self,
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

wuffs_dns__reader*
wuffs_dns__reader__alloc (void) {
  wuffs_dns__reader* x =
      (wuffs_dns__reader*)(calloc(1, sizeof(wuffs_dns__reader)));
  if (!x) {
    return NULL;
  }
  if (wuffs_dns__reader__initialize(
      x, sizeof(wuffs_dns__reader), WUFFS_VERSION, WUFFS_INITIALIZE__ALREADY_ZEROED).repr) {
    free(x);
    return NULL;
  }
  return x;
}

size_t
sizeof__wuffs_dns__reader (void) {
  return sizeof(wuffs_dns__reader);
}

// ---------------- Function Implementations

// -------- func dns.reader.id

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_dns__reader__id (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_id;
}

// -------- func dns.reader.flags

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_dns__reader__flags (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_flags;
}

// -------- func dns.reader.count

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_dns__reader__count (
    const wuffs_dns__reader* self,
    uint32_t a_section) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_counts[(a_section & 3u)];
}

// -------- func dns.reader.type

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_dns__reader__type (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_type;
}

// -------- func dns.reader.class

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_dns__reader__class (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_class;
}

// -------- func dns.reader.ttl

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_dns__reader__ttl (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_ttl;
}

// -------- func dns.reader.value

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint32_t
wuffs_dns__reader__value (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_value;
}

// -------- func dns.reader.text

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_dns__reader__text (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_text;
}

// -------- func dns.reader.first

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_dns__reader__first (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_first;
}

// -------- func dns.reader.end

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_dns__reader__end (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_end;
}

// -------- func dns.reader.length

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_dns__reader__length (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_f_length;
}

// -------- func dns.reader.left

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_dns__reader__left (
    const wuffs_dns__reader* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return wuffs_base__u64__sat_sub(self->private_impl.f_f_limit, self->private_impl.f_f_at);
}

// -------- func dns.reader.find

WUFFS_BASE__GENERATED_C_CODE
static wuffs_base__empty_struct
wuffs_dns__reader__find (
    wuffs_dns__reader* self,
    wuffs_base__slice_u8 a_src,
    uint64_t a_at,
    uint64_t a_length) {
  wuffs_base__slice_u8 v_rest = {0};
  uint64_t v_size = 0;

  self->private_impl.f_f_end = 0u;
  self->private_impl.f_f_length = 0u;
  if (a_at > ((uint64_t)(a_src.len))) {
    return wuffs_base__make_empty_struct();
  }
  v_rest = wuffs_base__slice_u8__subslice_i(a_src, a_at);
  if (a_length > ((uint64_t)(v_rest.len))) {
    return wuffs_base__make_empty_struct();
  }
  v_rest = wuffs_base__slice_u8__subslice_j(v_rest, a_length);
  v_size = wuffs_base__u64__sat_add(a_at, ((uint64_t)(v_rest.len)));
  if (v_size > ((uint64_t)(a_src.len))) {
    return wuffs_base__make_empty_struct();
  }
  self->private_impl.f_f_end = ((uint64_t)(wuffs_base__slice_u8__subslice_j(a_src, v_size).len));
  self->private_impl.f_f_length = ((uint64_t)(v_rest.len));
  return wuffs_base__make_empty_struct();
}

// -------- func dns.reader.header

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__header (
    wuffs_dns__reader* self,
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

  uint64_t v_need = 0;

  if (((uint64_t)(a_src.len)) < 12u) {
    return wuffs_base__make_status(wuffs_dns__error__the_message_is_shorter_than_a_header);
  }
  self->private_impl.f_f_id = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(a_src, 0u, 2u).ptr)));
  self->private_impl.f_f_flags = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(a_src, 2u, 4u).ptr)));
  self->private_impl.f_f_counts[0u] = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(a_src, 4u, 6u).ptr)));
  self->private_impl.f_f_counts[1u] = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(a_src, 6u, 8u).ptr)));
  self->private_impl.f_f_counts[2u] = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(a_src, 8u, 10u).ptr)));
  self->private_impl.f_f_counts[3u] = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(a_src, 10u, 12u).ptr)));
  v_need = ((((uint64_t)(self->private_impl.f_f_counts[0u])) * 5u) +
      (((uint64_t)(self->private_impl.f_f_counts[1u])) * 11u) +
      (((uint64_t)(self->private_impl.f_f_counts[2u])) * 11u) +
      (((uint64_t)(self->private_impl.f_f_counts[3u])) * 11u));
  if ((v_need + 12u) > ((uint64_t)(a_src.len))) {
    return wuffs_base__make_status(wuffs_dns__error__the_header_counts_more_questions_and_records_than_the_message_holds);
  }
  self->private_impl.f_f_at = 12u;
  self->private_impl.f_f_limit = ((uint64_t)(a_src.len));
  self->private_impl.f_f_stop = ((uint64_t)(a_src.len));
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.name

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__name (
    wuffs_dns__reader* self,
    wuffs_base__slice_u8 a_dst,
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
  uint64_t v_began = 0;
  uint64_t v_target = 0;
  uint64_t v_out = 0;
  uint32_t v_jumps = 0;
  uint32_t v_size = 0;
  uint32_t v_length = 0;
  uint8_t v_c = 0;
  bool v_jumped = false;
  bool v_named = false;
  wuffs_base__slice_u8 v_room = {0};

  self->private_impl.f_f_text = 0u;
  v_at = self->private_impl.f_f_at;
  v_began = v_at;
  v_size = 1u;
  while (true) {
    if (v_at >= ((uint64_t)(a_src.len))) {
      return wuffs_base__make_status(wuffs_dns__error__the_message_ends_inside_a_name);
    }
    v_c = a_src.ptr[v_at];
    v_length = ((uint32_t)(v_c));
    if (v_c >= 192u) {
      v_at += 1u;
      if (v_at >= ((uint64_t)(a_src.len))) {
        return wuffs_base__make_status(wuffs_dns__error__the_message_ends_inside_a_name);
      }
      v_target = ((uint64_t)((((v_length & 63u) << 8u) | ((uint32_t)(a_src.ptr[v_at])))));
      if (v_target >= v_began) {
        return wuffs_base__make_status(wuffs_dns__error__a_compression_pointer_does_not_lead_back);
      }
      if (v_target < 12u) {
        return wuffs_base__make_status(wuffs_dns__error__a_compression_pointer_leads_into_the_header);
      }
      if (v_jumps >= 127u) {
        return wuffs_base__make_status(wuffs_dns__error__a_name_follows_more_than_127_compression_pointers);
      }
      v_jumps += 1u;
      if ( ! v_jumped) {
        v_jumped = true;
        self->private_impl.f_f_at = ((uint64_t)(v_at + 1u));
      }
      v_at = v_target;
      v_began = v_target;
      continue;
    } else if (v_c > 63u) {
      return wuffs_base__make_status(wuffs_dns__error__a_label_starts_with_reserved_bits);
    }
    if ( ! v_named) {
      v_named = true;
      self->private_impl.f_f_first = v_at;
    }
    v_at += 1u;
    if (v_c == 0u) {
      break;
    }
    if ((v_size + 1u + v_length) > 255u) {
      return wuffs_base__make_status(wuffs_dns__error__a_name_is_longer_than_255_bytes);
    }
    v_size = ((v_size + 1u + v_length) & 255u);
    if (v_out > 0u) {
      if (v_out >= ((uint64_t)(a_dst.len))) {
        return wuffs_base__make_status(wuffs_dns__error__short_output);
      }
      a_dst.ptr[v_out] = 46u;
      v_out += 1u;
    }
    while (v_length > 0u) {
      if (v_at >= ((uint64_t)(a_src.len))) {
        return wuffs_base__make_status(wuffs_dns__error__the_message_ends_inside_a_name);
      }
      v_c = a_src.ptr[v_at];
      v_at += 1u;
      v_length -= 1u;
      if (v_out > ((uint64_t)(a_dst.len))) {
        return wuffs_base__make_status(wuffs_dns__error__short_output);
      }
      v_room = wuffs_base__slice_u8__subslice_i(a_dst, v_out);
      if (((uint64_t)(v_room.len)) < 4u) {
        return wuffs_base__make_status(wuffs_dns__error__short_output);
      }
      if ((v_c < 32u) || (v_c == 127u)) {
        v_room.ptr[0u] = 92u;
        v_room.ptr[1u] = ((uint8_t)(48u + ((uint8_t)(v_c / 100u))));
        v_room.ptr[2u] = ((uint8_t)(48u + ((uint8_t)(((uint8_t)(v_c / 10u)) % 10u))));
        v_room.ptr[3u] = ((uint8_t)(48u + ((uint8_t)(v_c % 10u))));
        v_out += 4u;
      } else if ((v_c == 46u) || (v_c == 92u)) {
        v_room.ptr[0u] = 92u;
        v_room.ptr[1u] = v_c;
        v_out += 2u;
      } else {
        v_room.ptr[0u] = v_c;
        v_out += 1u;
      }
    }
  }
  if ( ! v_jumped) {
    self->private_impl.f_f_at = v_at;
  }
  if (v_out <= ((uint64_t)(a_dst.len))) {
    self->private_impl.f_f_text = ((uint64_t)(wuffs_base__slice_u8__subslice_j(a_dst, v_out).len));
  }
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.question

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__question (
    wuffs_dns__reader* self,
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
    return wuffs_base__make_status(wuffs_dns__error__the_message_ends_inside_a_question);
  }
  self->private_impl.f_f_type = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(v_rest, 0u, 2u).ptr)));
  self->private_impl.f_f_class = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(v_rest, 2u, 4u).ptr)));
  self->private_impl.f_f_at += 4u;
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.record

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__record (
    wuffs_dns__reader* self,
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
  uint64_t v_length = 0;

  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  if (((uint64_t)(v_rest.len)) < 10u) {
    return wuffs_base__make_status(wuffs_dns__error__the_message_ends_inside_a_record);
  }
  self->private_impl.f_f_type = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(v_rest, 0u, 2u).ptr)));
  self->private_impl.f_f_class = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(v_rest, 2u, 4u).ptr)));
  self->private_impl.f_f_ttl = wuffs_base__peek_u32be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(v_rest, 4u, 8u).ptr);
  v_length = ((uint64_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(v_rest, 8u, 10u).ptr)));
  if (v_length > ((uint64_t)(wuffs_base__slice_u8__subslice_i(v_rest, 10u).len))) {
    return wuffs_base__make_status(wuffs_dns__error__the_message_ends_inside_the_data_of_a_record);
  }
  self->private_impl.f_f_at += 10u;
  self->private_impl.f_f_stop = ((uint64_t)(self->private_impl.f_f_at + v_length));
  self->private_impl.f_f_limit = self->private_impl.f_f_stop;
  self->private_impl.f_f_key = 0u;
  wuffs_dns__reader__find(self, a_src, self->private_impl.f_f_at, v_length);
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.skip

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__empty_struct
wuffs_dns__reader__skip (
    wuffs_dns__reader* self) {
  if (!self) {
    return wuffs_base__make_empty_struct();
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_empty_struct();
  }

  self->private_impl.f_f_at = self->private_impl.f_f_limit;
  return wuffs_base__make_empty_struct();
}

// -------- func dns.reader.close_record

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__close_record (
    wuffs_dns__reader* self,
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

  if (self->private_impl.f_f_at != self->private_impl.f_f_stop) {
    return wuffs_base__make_status(wuffs_dns__error__the_data_of_a_record_is_not_the_length_the_record_gives);
  }
  self->private_impl.f_f_limit = ((uint64_t)(a_src.len));
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.close_param

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__close_param (
    wuffs_dns__reader* self) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  if (self->private_impl.f_f_at != self->private_impl.f_f_limit) {
    return wuffs_base__make_status(wuffs_dns__error__a_param_of_an_svcb_or_https_record_is_not_of_its_shape);
  }
  self->private_impl.f_f_limit = self->private_impl.f_f_stop;
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.bytes

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__bytes (
    wuffs_dns__reader* self,
    wuffs_base__slice_u8 a_src,
    uint64_t a_length) {
  if (!self) {
    return wuffs_base__make_status(wuffs_base__error__bad_receiver);
  }
  if (self->private_impl.magic != WUFFS_BASE__MAGIC) {
    return wuffs_base__make_status(
        (self->private_impl.magic == WUFFS_BASE__DISABLED)
        ? wuffs_base__error__disabled_by_previous_error
        : wuffs_base__error__initialize_not_called);
  }

  if (a_length > wuffs_dns__reader__left(self)) {
    return wuffs_base__make_status(wuffs_dns__error__the_data_of_a_record_is_not_the_length_the_record_gives);
  }
  wuffs_dns__reader__find(self, a_src, self->private_impl.f_f_at, a_length);
  self->private_impl.f_f_at += a_length;
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.byte

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__byte (
    wuffs_dns__reader* self,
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
  if ((wuffs_dns__reader__left(self) < 1u) || (((uint64_t)(v_rest.len)) < 1u)) {
    return wuffs_base__make_status(wuffs_dns__error__the_data_of_a_record_is_not_the_length_the_record_gives);
  }
  self->private_impl.f_f_value = ((uint32_t)(v_rest.ptr[0u]));
  self->private_impl.f_f_at += 1u;
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.short

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__short (
    wuffs_dns__reader* self,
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
  if ((wuffs_dns__reader__left(self) < 2u) || (((uint64_t)(v_rest.len)) < 2u)) {
    return wuffs_base__make_status(wuffs_dns__error__the_data_of_a_record_is_not_the_length_the_record_gives);
  }
  self->private_impl.f_f_value = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(v_rest.ptr)));
  self->private_impl.f_f_at += 2u;
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.long

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__long (
    wuffs_dns__reader* self,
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
  if ((wuffs_dns__reader__left(self) < 4u) || (((uint64_t)(v_rest.len)) < 4u)) {
    return wuffs_base__make_status(wuffs_dns__error__the_data_of_a_record_is_not_the_length_the_record_gives);
  }
  self->private_impl.f_f_value = wuffs_base__peek_u32be__no_bounds_check(v_rest.ptr);
  self->private_impl.f_f_at += 4u;
  return wuffs_base__make_status(NULL);
}

// -------- func dns.reader.string

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__string (
    wuffs_dns__reader* self,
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

  v_status = wuffs_dns__reader__byte(self, a_src);
  if ( ! wuffs_base__status__is_ok(&v_status)) {
    return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
  }
  v_status = wuffs_dns__reader__bytes(self, a_src, ((uint64_t)(self->private_impl.f_f_value)));
  return wuffs_private_impl__status__ensure_not_a_suspension(v_status);
}

// -------- func dns.reader.param

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_dns__reader__param (
    wuffs_dns__reader* self,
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
  uint64_t v_length = 0;
  uint32_t v_key = 0;

  if (self->private_impl.f_f_at <= ((uint64_t)(a_src.len))) {
    v_rest = wuffs_base__slice_u8__subslice_i(a_src, self->private_impl.f_f_at);
  }
  if ((wuffs_dns__reader__left(self) < 4u) || (((uint64_t)(v_rest.len)) < 4u)) {
    return wuffs_base__make_status(wuffs_dns__error__a_param_runs_past_the_end_of_its_svcb_or_https_record);
  }
  v_key = ((uint32_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(v_rest, 0u, 2u).ptr)));
  v_length = ((uint64_t)(wuffs_base__peek_u16be__no_bounds_check(wuffs_base__slice_u8__subslice_ij(v_rest, 2u, 4u).ptr)));
  if (v_length > wuffs_base__u64__sat_sub(wuffs_dns__reader__left(self), 4u)) {
    return wuffs_base__make_status(wuffs_dns__error__a_param_runs_past_the_end_of_its_svcb_or_https_record);
  }
  if (v_key < self->private_impl.f_f_key) {
    return wuffs_base__make_status(wuffs_dns__error__the_params_of_an_svcb_or_https_record_are_not_in_the_order_of_their_keys);
  }
  self->private_impl.f_f_key = (v_key + 1u);
  self->private_impl.f_f_value = v_key;
  self->private_impl.f_f_at += 4u;
  self->private_impl.f_f_limit = ((uint64_t)(self->private_impl.f_f_at + v_length));
  return wuffs_base__make_status(NULL);
}

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__DNS)

#endif  // WUFFS_IMPLEMENTATION

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING BELOW.

#endif  // WUFFS_INCLUDE_GUARD__DNS

#pragma clang attribute pop
