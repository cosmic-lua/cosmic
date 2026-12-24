/* The C of core/hpack.wuffs: do not edit it;
 * [`bin/wuffs-parsers`] writes it again.
 * wuffs-c 0.4.0-alpha.13
 * sha256 4cd8522cdfdaeec011e7df1d70d3ac19c778dca765faa92d6ec3a53a5ed8674a */

#pragma clang system_header
#pragma clang attribute push(__attribute__((no_sanitize("coverage"))), apply_to = function)

#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__HPACK

#ifndef WUFFS_INCLUDE_GUARD__HPACK
#define WUFFS_INCLUDE_GUARD__HPACK

#if defined(WUFFS_IMPLEMENTATION) && !defined(WUFFS_CONFIG__MODULES)
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__HPACK
#define WUFFS_NONMONOLITHIC
#endif

#include "wuffs.h"

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING ABOVE.

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__HPACK) || defined(WUFFS_NONMONOLITHIC)

// ---------------- Status Codes

extern const char wuffs_hpack__error__a_string_holds_eos[];
extern const char wuffs_hpack__error__a_string_s_padding_is_not_the_start_of_eos[];
extern const char wuffs_hpack__error__short_output[];

// ---------------- Public Consts

// ---------------- Struct Declarations

typedef struct wuffs_hpack__coder__struct wuffs_hpack__coder;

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
  wuffs_hpack__coder__initialize(
      wuffs_hpack__coder* self,
      size_t sizeof_star_self,
      uint64_t wuffs_version,
      uint32_t options);

  size_t
  sizeof__wuffs_hpack__coder(void);

  // ---------------- Allocs

  // These functions allocate and initialize Wuffs structs. They return NULL if
  // memory allocation fails. If they return non-NULL, there is no need to call
  // wuffs_foo__bar__initialize, but the caller is responsible for eventually
  // calling free on the returned pointer. That pointer is effectively a C++
  // std::unique_ptr<T, wuffs_unique_ptr_deleter>.

  wuffs_hpack__coder*
  wuffs_hpack__coder__alloc(void);

  // ---------------- Upcasts

  // ---------------- Public Function Prototypes

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_hpack__coder__decoded(
      const wuffs_hpack__coder* self);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_hpack__coder__decode(
      wuffs_hpack__coder* self,
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC uint64_t
  wuffs_hpack__coder__encoded_length(
      const wuffs_hpack__coder* self,
      wuffs_base__slice_u8 a_src);

  WUFFS_BASE__GENERATED_C_CODE
  WUFFS_BASE__MAYBE_STATIC wuffs_base__status
  wuffs_hpack__coder__encode(
      wuffs_hpack__coder* self,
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

struct wuffs_hpack__coder__struct {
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

    uint64_t f_count;
  } private_impl;

#ifdef __cplusplus
#if defined(WUFFS_BASE__HAVE_UNIQUE_PTR)
  using unique_ptr = std::unique_ptr<wuffs_hpack__coder, wuffs_unique_ptr_deleter>;

  // On failure, the alloc_etc functions return nullptr. They don't throw.

  static inline unique_ptr
  alloc() {
    return unique_ptr(wuffs_hpack__coder__alloc());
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
  wuffs_hpack__coder__struct() = delete;
  wuffs_hpack__coder__struct(const wuffs_hpack__coder__struct&) = delete;
  wuffs_hpack__coder__struct& operator=(
      const wuffs_hpack__coder__struct&) = delete;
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
    return wuffs_hpack__coder__initialize(
        this, sizeof_star_self, wuffs_version, options);
  }

  inline uint64_t
  decoded() const {
    return wuffs_hpack__coder__decoded(this);
  }

  inline wuffs_base__status
  decode(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src) {
    return wuffs_hpack__coder__decode(this, a_dst, a_src);
  }

  inline uint64_t
  encoded_length(
      wuffs_base__slice_u8 a_src) const {
    return wuffs_hpack__coder__encoded_length(this, a_src);
  }

  inline wuffs_base__status
  encode(
      wuffs_base__slice_u8 a_dst,
      wuffs_base__slice_u8 a_src) {
    return wuffs_hpack__coder__encode(this, a_dst, a_src);
  }

#endif  // __cplusplus
};  // struct wuffs_hpack__coder__struct

#endif  // defined(__cplusplus) || defined(WUFFS_IMPLEMENTATION)

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__HPACK) || defined(WUFFS_NONMONOLITHIC)

// ‼ WUFFS C HEADER ENDS HERE.
#ifdef WUFFS_IMPLEMENTATION

#if !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__HPACK)

// ---------------- Status Codes Implementations

const char wuffs_hpack__error__a_string_holds_eos[] = "#hpack: a string holds EOS";
const char wuffs_hpack__error__a_string_s_padding_is_not_the_start_of_eos[] = "#hpack: a string's padding is not the start of EOS";
const char wuffs_hpack__error__short_output[] = "#hpack: short output";

// ---------------- Private Consts

static const uint32_t
WUFFS_HPACK__CODES[256] WUFFS_BASE__POTENTIALLY_UNUSED = {
  8184u, 8388568u, 268435426u, 268435427u, 268435428u, 268435429u, 268435430u, 268435431u,
  268435432u, 16777194u, 1073741820u, 268435433u, 268435434u, 1073741821u, 268435435u, 268435436u,
  268435437u, 268435438u, 268435439u, 268435440u, 268435441u, 268435442u, 1073741822u, 268435443u,
  268435444u, 268435445u, 268435446u, 268435447u, 268435448u, 268435449u, 268435450u, 268435451u,
  20u, 1016u, 1017u, 4090u, 8185u, 21u, 248u, 2042u,
  1018u, 1019u, 249u, 2043u, 250u, 22u, 23u, 24u,
  0u, 1u, 2u, 25u, 26u, 27u, 28u, 29u,
  30u, 31u, 92u, 251u, 32764u, 32u, 4091u, 1020u,
  8186u, 33u, 93u, 94u, 95u, 96u, 97u, 98u,
  99u, 100u, 101u, 102u, 103u, 104u, 105u, 106u,
  107u, 108u, 109u, 110u, 111u, 112u, 113u, 114u,
  252u, 115u, 253u, 8187u, 524272u, 8188u, 16380u, 34u,
  32765u, 3u, 35u, 4u, 36u, 5u, 37u, 38u,
  39u, 6u, 116u, 117u, 40u, 41u, 42u, 7u,
  43u, 118u, 44u, 8u, 9u, 45u, 119u, 120u,
  121u, 122u, 123u, 32766u, 2044u, 16381u, 8189u, 268435452u,
  1048550u, 4194258u, 1048551u, 1048552u, 4194259u, 4194260u, 4194261u, 8388569u,
  4194262u, 8388570u, 8388571u, 8388572u, 8388573u, 8388574u, 16777195u, 8388575u,
  16777196u, 16777197u, 4194263u, 8388576u, 16777198u, 8388577u, 8388578u, 8388579u,
  8388580u, 2097116u, 4194264u, 8388581u, 4194265u, 8388582u, 8388583u, 16777199u,
  4194266u, 2097117u, 1048553u, 4194267u, 4194268u, 8388584u, 8388585u, 2097118u,
  8388586u, 4194269u, 4194270u, 16777200u, 2097119u, 4194271u, 8388587u, 8388588u,
  2097120u, 2097121u, 4194272u, 2097122u, 8388589u, 4194273u, 8388590u, 8388591u,
  1048554u, 4194274u, 4194275u, 4194276u, 8388592u, 4194277u, 4194278u, 8388593u,
  67108832u, 67108833u, 1048555u, 524273u, 4194279u, 8388594u, 4194280u, 33554412u,
  67108834u, 67108835u, 67108836u, 134217694u, 134217695u, 67108837u, 16777201u, 33554413u,
  524274u, 2097123u, 67108838u, 134217696u, 134217697u, 67108839u, 134217698u, 16777202u,
  2097124u, 2097125u, 67108840u, 67108841u, 268435453u, 134217699u, 134217700u, 134217701u,
  1048556u, 16777203u, 1048557u, 2097126u, 4194281u, 2097127u, 2097128u, 8388595u,
  4194282u, 4194283u, 33554414u, 33554415u, 16777204u, 16777205u, 67108842u, 8388596u,
  67108843u, 134217702u, 67108844u, 67108845u, 134217703u, 134217704u, 134217705u, 134217706u,
  134217707u, 268435454u, 134217708u, 134217709u, 134217710u, 134217711u, 134217712u, 67108846u,
};

static const uint8_t
WUFFS_HPACK__LENGTHS[256] WUFFS_BASE__POTENTIALLY_UNUSED = {
  13u, 23u, 28u, 28u, 28u, 28u, 28u, 28u,
  28u, 24u, 30u, 28u, 28u, 30u, 28u, 28u,
  28u, 28u, 28u, 28u, 28u, 28u, 30u, 28u,
  28u, 28u, 28u, 28u, 28u, 28u, 28u, 28u,
  6u, 10u, 10u, 12u, 13u, 6u, 8u, 11u,
  10u, 10u, 8u, 11u, 8u, 6u, 6u, 6u,
  5u, 5u, 5u, 6u, 6u, 6u, 6u, 6u,
  6u, 6u, 7u, 8u, 15u, 6u, 12u, 10u,
  13u, 6u, 7u, 7u, 7u, 7u, 7u, 7u,
  7u, 7u, 7u, 7u, 7u, 7u, 7u, 7u,
  7u, 7u, 7u, 7u, 7u, 7u, 7u, 7u,
  8u, 7u, 8u, 13u, 19u, 13u, 14u, 6u,
  15u, 5u, 6u, 5u, 6u, 5u, 6u, 6u,
  6u, 5u, 7u, 7u, 6u, 6u, 6u, 5u,
  6u, 7u, 6u, 5u, 5u, 6u, 7u, 7u,
  7u, 7u, 7u, 15u, 11u, 14u, 13u, 28u,
  20u, 22u, 20u, 20u, 22u, 22u, 22u, 23u,
  22u, 23u, 23u, 23u, 23u, 23u, 24u, 23u,
  24u, 24u, 22u, 23u, 24u, 23u, 23u, 23u,
  23u, 21u, 22u, 23u, 22u, 23u, 23u, 24u,
  22u, 21u, 20u, 22u, 22u, 23u, 23u, 21u,
  23u, 22u, 22u, 24u, 21u, 22u, 23u, 23u,
  21u, 21u, 22u, 21u, 23u, 22u, 23u, 23u,
  20u, 22u, 22u, 22u, 23u, 22u, 22u, 23u,
  26u, 26u, 20u, 19u, 22u, 23u, 22u, 25u,
  26u, 26u, 26u, 27u, 27u, 26u, 24u, 25u,
  19u, 21u, 26u, 27u, 27u, 26u, 27u, 24u,
  21u, 21u, 26u, 26u, 28u, 27u, 27u, 27u,
  20u, 24u, 20u, 21u, 22u, 21u, 21u, 23u,
  22u, 22u, 25u, 25u, 24u, 24u, 26u, 23u,
  26u, 27u, 26u, 26u, 27u, 27u, 27u, 27u,
  27u, 28u, 27u, 27u, 27u, 27u, 27u, 26u,
};

static const uint8_t
WUFFS_HPACK__SYMBOLS[256] WUFFS_BASE__POTENTIALLY_UNUSED = {
  48u, 49u, 50u, 97u, 99u, 101u, 105u, 111u,
  115u, 116u, 32u, 37u, 45u, 46u, 47u, 51u,
  52u, 53u, 54u, 55u, 56u, 57u, 61u, 65u,
  95u, 98u, 100u, 102u, 103u, 104u, 108u, 109u,
  110u, 112u, 114u, 117u, 58u, 66u, 67u, 68u,
  69u, 70u, 71u, 72u, 73u, 74u, 75u, 76u,
  77u, 78u, 79u, 80u, 81u, 82u, 83u, 84u,
  85u, 86u, 87u, 89u, 106u, 107u, 113u, 118u,
  119u, 120u, 121u, 122u, 38u, 42u, 44u, 59u,
  88u, 90u, 33u, 34u, 40u, 41u, 63u, 39u,
  43u, 124u, 35u, 62u, 0u, 36u, 64u, 91u,
  93u, 126u, 94u, 125u, 60u, 96u, 123u, 92u,
  195u, 208u, 128u, 130u, 131u, 162u, 184u, 194u,
  224u, 226u, 153u, 161u, 167u, 172u, 176u, 177u,
  179u, 209u, 216u, 217u, 227u, 229u, 230u, 129u,
  132u, 133u, 134u, 136u, 146u, 154u, 156u, 160u,
  163u, 164u, 169u, 170u, 173u, 178u, 181u, 185u,
  186u, 187u, 189u, 190u, 196u, 198u, 228u, 232u,
  233u, 1u, 135u, 137u, 138u, 139u, 140u, 141u,
  143u, 147u, 149u, 150u, 151u, 152u, 155u, 157u,
  158u, 165u, 166u, 168u, 174u, 175u, 180u, 182u,
  183u, 188u, 191u, 197u, 231u, 239u, 9u, 142u,
  144u, 145u, 148u, 159u, 171u, 206u, 215u, 225u,
  236u, 237u, 199u, 207u, 234u, 235u, 192u, 193u,
  200u, 201u, 202u, 205u, 210u, 213u, 218u, 219u,
  238u, 240u, 242u, 243u, 255u, 203u, 204u, 211u,
  212u, 214u, 221u, 222u, 223u, 241u, 244u, 245u,
  246u, 247u, 248u, 250u, 251u, 252u, 253u, 254u,
  2u, 3u, 4u, 5u, 6u, 7u, 8u, 11u,
  12u, 14u, 15u, 16u, 17u, 18u, 19u, 20u,
  21u, 23u, 24u, 25u, 26u, 27u, 28u, 29u,
  30u, 31u, 127u, 220u, 249u, 10u, 13u, 22u,
};

static const uint32_t
WUFFS_HPACK__LIMITS[31] WUFFS_BASE__POTENTIALLY_UNUSED = {
  0u, 0u, 0u, 0u, 0u, 335544320u, 771751936u, 1040187392u,
  1065353216u, 1065353216u, 1070596096u, 1072168960u, 1072693248u, 1073479680u, 1073610752u, 1073709056u,
  1073709056u, 1073709056u, 1073709056u, 1073715200u, 1073723392u, 1073730048u, 1073736704u, 1073740416u,
  1073741184u, 1073741312u, 1073741552u, 1073741704u, 1073741820u, 1073741820u, 1073741823u,
};

static const uint8_t
WUFFS_HPACK__OFFSETS[31] WUFFS_BASE__POTENTIALLY_UNUSED = {
  0u, 0u, 0u, 0u, 0u, 0u, 246u, 200u,
  76u, 0u, 82u, 85u, 88u, 92u, 94u, 96u,
  0u, 0u, 0u, 111u, 124u, 142u, 165u, 185u,
  196u, 206u, 222u, 239u, 254u, 0u, 1u,
};

// ---------------- Private Initializer Prototypes

// ---------------- Private Function Prototypes

// ---------------- VTables

// ---------------- Initializer Implementations

wuffs_base__status WUFFS_BASE__WARN_UNUSED_RESULT
wuffs_hpack__coder__initialize (
    wuffs_hpack__coder* self,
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

wuffs_hpack__coder*
wuffs_hpack__coder__alloc (void) {
  wuffs_hpack__coder* x =
      (wuffs_hpack__coder*)(calloc(1, sizeof(wuffs_hpack__coder)));
  if (!x) {
    return NULL;
  }
  if (wuffs_hpack__coder__initialize(
      x, sizeof(wuffs_hpack__coder), WUFFS_VERSION, WUFFS_INITIALIZE__ALREADY_ZEROED).repr) {
    free(x);
    return NULL;
  }
  return x;
}

size_t
sizeof__wuffs_hpack__coder (void) {
  return sizeof(wuffs_hpack__coder);
}

// ---------------- Function Implementations

// -------- func hpack.coder.decoded

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_hpack__coder__decoded (
    const wuffs_hpack__coder* self) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  return self->private_impl.f_count;
}

// -------- func hpack.coder.decode

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_hpack__coder__decode (
    wuffs_hpack__coder* self,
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

  wuffs_base__slice_u8 v_s = {0};
  wuffs_base__slice_u8 v_d = {0};
  uint64_t v_bits = 0;
  uint32_t v_held = 0;
  uint32_t v_next = 0;
  uint32_t v_length = 0;

  v_s = a_src;
  v_d = a_dst;
  self->private_impl.f_count = 0u;
  while (true) {
    while ((v_held < 30u) && (((uint64_t)(v_s.len)) >= 1u)) {
      v_bits = (((uint64_t)(v_bits << 8u)) | ((uint64_t)(v_s.ptr[0u])));
      v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
      v_held += 8u;
    }
    if (v_held >= 30u) {
      v_next = ((uint32_t)(((v_bits >> (v_held - 30u)) & 1073741823u)));
    } else {
      v_next = ((uint32_t)(((((uint64_t)(v_bits << (30u - v_held))) | ((((uint64_t)(1u)) << (30u - v_held)) - 1u)) & 1073741823u)));
    }
    if (v_next == 1073741823u) {
      if (v_held >= 30u) {
        return wuffs_base__make_status(wuffs_hpack__error__a_string_holds_eos);
      } else if (v_held > 7u) {
        return wuffs_base__make_status(wuffs_hpack__error__a_string_s_padding_is_not_the_start_of_eos);
      }
      break;
    }
    v_length = 5u;
    while ((v_length < 30u) && (v_next >= WUFFS_HPACK__LIMITS[v_length])) {
      v_length += 1u;
    }
    if (v_held < v_length) {
      return wuffs_base__make_status(wuffs_hpack__error__a_string_s_padding_is_not_the_start_of_eos);
    }
    v_held -= v_length;
    if (((uint64_t)(v_d.len)) < 1u) {
      return wuffs_base__make_status(wuffs_hpack__error__short_output);
    }
    v_d.ptr[0u] = WUFFS_HPACK__SYMBOLS[(((uint32_t)((v_next >> (30u - v_length)) + ((uint32_t)(WUFFS_HPACK__OFFSETS[v_length])))) & 255u)];
    v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
    self->private_impl.f_count += 1u;
  }
  return wuffs_base__make_status(NULL);
}

// -------- func hpack.coder.encoded_length

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC uint64_t
wuffs_hpack__coder__encoded_length (
    const wuffs_hpack__coder* self,
    wuffs_base__slice_u8 a_src) {
  if (!self) {
    return 0;
  }
  if ((self->private_impl.magic != WUFFS_BASE__MAGIC) &&
      (self->private_impl.magic != WUFFS_BASE__DISABLED)) {
    return 0;
  }

  uint64_t v_n = 0;
  wuffs_base__slice_u8 v_s = {0};

  v_s = a_src;
  while (((uint64_t)(v_s.len)) >= 1u) {
    v_n += ((uint64_t)(WUFFS_HPACK__LENGTHS[v_s.ptr[0u]]));
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
  }
  return (((uint64_t)(v_n + 7u)) / 8u);
}

// -------- func hpack.coder.encode

WUFFS_BASE__GENERATED_C_CODE
WUFFS_BASE__MAYBE_STATIC wuffs_base__status
wuffs_hpack__coder__encode (
    wuffs_hpack__coder* self,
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

  wuffs_base__slice_u8 v_s = {0};
  wuffs_base__slice_u8 v_d = {0};
  uint64_t v_bits = 0;
  uint32_t v_held = 0;

  v_s = a_src;
  v_d = a_dst;
  while (((uint64_t)(v_s.len)) >= 1u) {
    v_bits = (((uint64_t)(v_bits << WUFFS_HPACK__LENGTHS[v_s.ptr[0u]])) | ((uint64_t)(WUFFS_HPACK__CODES[v_s.ptr[0u]])));
    if (v_held > 7u) {
      return wuffs_base__make_status(wuffs_hpack__error__short_output);
    }
    v_held += ((uint32_t)(WUFFS_HPACK__LENGTHS[v_s.ptr[0u]]));
    v_s = wuffs_base__slice_u8__subslice_i(v_s, 1u);
    while (v_held >= 8u) {
      v_held -= 8u;
      if (((uint64_t)(v_d.len)) < 1u) {
        return wuffs_base__make_status(wuffs_hpack__error__short_output);
      }
      v_d.ptr[0u] = ((uint8_t)((v_bits >> v_held)));
      v_d = wuffs_base__slice_u8__subslice_i(v_d, 1u);
    }
  }
  if ((v_held > 0u) && (v_held < 8u)) {
    if (((uint64_t)(v_d.len)) < 1u) {
      return wuffs_base__make_status(wuffs_hpack__error__short_output);
    }
    v_d.ptr[0u] = ((uint8_t)((((uint64_t)(v_bits << (8u - v_held))) | ((((uint64_t)(1u)) << (8u - v_held)) - 1u))));
  }
  return wuffs_base__make_status(NULL);
}

#endif  // !defined(WUFFS_CONFIG__MODULES) || defined(WUFFS_CONFIG__MODULE__HPACK)

#endif  // WUFFS_IMPLEMENTATION

// ¡ WUFFS MONOLITHIC RELEASE DISCARDS EVERYTHING BELOW.

#endif  // WUFFS_INCLUDE_GUARD__HPACK

#pragma clang attribute pop
