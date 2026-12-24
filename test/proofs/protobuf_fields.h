/* core/protobuf.c over a stand-in for its reader, which returns anything
 * that protobuf_reader.h proves the reader can, or any of its errors.
 * FIELDS is the most fields a message has. */
#include <stdlib.h>

#include "protobuf_wuffs.h"

size_t nondet_size (void);
uint32_t nondet_u32 (void);
uint64_t nondet_u64 (void);
_Bool nondet_bool (void);

/* What the reader returns for each field of the bytes at `read_from`, the
 * same each time they are read. */
static struct {
  _Bool key_ok, field_ok;
  uint32_t number, wire;
  uint64_t at, value, length;
} fields[FIELDS];
static const uint8_t *read_from;
static int field;

static wuffs_base__status status_of (_Bool ok) {
  static const char *const errors[] = {
    wuffs_protobuf__error__a_varint_holds_more_than_64_bits,
    wuffs_protobuf__error__the_bytes_end_inside_a_varint,
    wuffs_protobuf__error__a_field_number_above_536870911,
    wuffs_protobuf__error__a_field_number_of_0,
    wuffs_protobuf__error__the_bytes_end_inside_a_fixed_number,
    wuffs_protobuf__error__a_length_passes_the_end_of_the_bytes,
    wuffs_protobuf__error__a_group,
    wuffs_protobuf__error__no_wire_type,
  };
  uint32_t which = nondet_u32();
  __CPROVER_assume(which < sizeof errors / sizeof errors[0]);
  return wuffs_base__make_status(ok ? NULL : errors[which]);
}

static wuffs_base__status start_reader (wuffs_protobuf__reader *in, size_t size, uint64_t version, uint32_t options) {
  /* The reader's getters return 0 for one without it. */
  in->private_impl.magic = WUFFS_BASE__MAGIC;
  in->private_impl.f_f_at = 0;
  field = 0;
  return status_of(1);
}

static wuffs_base__status read_key (wuffs_protobuf__reader *in, wuffs_base__slice_u8 src) {
  __CPROVER_assume(field < FIELDS);
  if (read_from != src.ptr) {
    uint64_t at = 0;
    for (int i = 0; i < FIELDS; i++) {
      fields[i].key_ok = nondet_bool();
      fields[i].field_ok = nondet_bool();
      fields[i].number = nondet_u32();
      __CPROVER_assume(fields[i].number >= 1 && fields[i].number <= 536870911);
      fields[i].wire = nondet_u32();
      __CPROVER_assume(fields[i].wire <= 7);
      fields[i].value = nondet_u64();
      fields[i].length = 0;
      if (fields[i].wire == 2) {
        fields[i].length = nondet_u64();
        __CPROVER_assume(fields[i].value <= src.len);
        __CPROVER_assume(fields[i].length <= src.len - fields[i].value);
      }
      /* Past the end of the message no field is asked for. */
      fields[i].at = nondet_u64();
      __CPROVER_assume(fields[i].at <= src.len && (fields[i].at > at || at == src.len));
      at = fields[i].at;
    }
    read_from = src.ptr;
  }
  in->private_impl.f_f_number = fields[field].number;
  in->private_impl.f_f_wire = fields[field].wire;
  return status_of(fields[field].key_ok);
}

static wuffs_base__status read_field (wuffs_protobuf__reader *in, wuffs_base__slice_u8 src) {
  in->private_impl.f_f_at = fields[field].at;
  in->private_impl.f_f_value = fields[field].value;
  in->private_impl.f_f_length = fields[field].length;
  return status_of(fields[field++].field_ok);
}

#define wuffs_protobuf__reader__initialize start_reader
#define wuffs_protobuf__reader__key read_key
#define wuffs_protobuf__reader__field read_field
#include "protobuf.c"

/* The message, and the one inside it. */
static struct message *made, *inner;

/* One block for each size that a message of up to MADE fields can have:
 * over a block of any size the solver runs out of memory. */
void *lua_newuserdatauv (lua_State *L, size_t size, int values) {
  struct message *block = NULL;
  _Bool known = 0;
  for (size_t count = 0; count <= MADE; count++) {
    size_t slots = count == 0 ? 0 : 4;
    while (slots < count * 2) slots *= 2;
    size_t bytes = sizeof(struct message) + count * sizeof(struct entry) + slots * sizeof(int32_t);
    if (size == bytes) {
      known = 1;
      block = malloc(bytes);
    }
  }
  __CPROVER_assert(known, "a message has the size of its fields and their table");
  __CPROVER_assume(block != NULL);
  if (made == NULL) made = block;
  else inner = block;
  return block;
}

void *luaL_checkudata (lua_State *L, int arg, const char *name) {
  return inner != NULL ? inner : made;
}

bool cosmic_utf8_valid (const unsigned char *s, size_t n) {
  __CPROVER_assert(n == 0 || __CPROVER_r_ok(s, n), "the text checked lies inside its block");
  return nondet_bool();
}

int snprintf (char *into, size_t size, const char *format, ...) {
  __CPROVER_assert(__CPROVER_w_ok(into, size), "snprintf writes inside its buffer");
  return 0;
}

/* Decodes a message, which reads it twice, and asks it for a field. */
void decode_and_ask (void) {
  lua_State *L = NULL;
  multiplier = nondet_u64() | 1;
  protobuf_decode(L);
  if (made == NULL) return;
  if (nondet_bool()) message_bytes(L);
  else message_string(L);
}

/* As decode_and_ask, of a message that a field of the first one holds. The
 * multiplier is the one protobuf.c starts with: any other makes this slow,
 * and slots_fit is of every one. */
void decode_inside (void) {
  lua_State *L = NULL;
  protobuf_decode(L);
  if (made == NULL) return;
  message_message(L);
  if (inner != NULL) message_bytes(L);
}

/* The table of a message of any count of fields up to MADE has a slot
 * for each number, and a free one, which ends each search. */
void slots_fit (void) {
  size_t count = nondet_size();
  __CPROVER_assume(count <= MADE);
  multiplier = nondet_u64() | 1;
  struct message *m = push_message(NULL, 1, count, 1, 1, 1);
  __CPROVER_assert(count == 0 || m->buckets > count, "a slot stays free");
  if (count > 0) {
    size_t slot = slot_of(m, nondet_u32());
    __CPROVER_assert(slot < m->buckets, "a number's slot lies in the table");
    __CPROVER_assert(slots_of(m)[slot] == no_entry, "the table starts empty");
  }
}
