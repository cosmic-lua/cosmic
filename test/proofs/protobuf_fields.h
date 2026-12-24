/* core/protobuf.c over a stand-in for its reader, which answers anything
 * that protobuf_reader.h proves the reader can: a message is decoded, as
 * the C does, by reading it twice, and a field of any number is asked
 * for. FIELDS is the most fields the message has. */
#include <stdlib.h>

#include "protobuf_wuffs.h"

size_t nondet_size (void);
uint32_t nondet_u32 (void);
uint64_t nondet_u64 (void);
_Bool nondet_bool (void);

/* What the reader answers for each field, the same both times. */
static struct {
  _Bool key_ok, field_ok;
  uint32_t number, wire;
  uint64_t at, value, length;
} answers[FIELDS];
static _Bool answered;
static int field;

static wuffs_base__status status_of (_Bool ok) {
  return wuffs_base__make_status(ok ? NULL : wuffs_protobuf__error__a_group);
}

static wuffs_base__status start_reader (wuffs_protobuf__reader *in, size_t size, uint64_t version, uint32_t options) {
  /* The reader's getters answer 0 for one without it. */
  in->private_impl.magic = WUFFS_BASE__MAGIC;
  in->private_impl.f_f_at = 0;
  field = 0;
  return status_of(1);
}

static wuffs_base__status read_key (wuffs_protobuf__reader *in, wuffs_base__slice_u8 src) {
  __CPROVER_assume(field < FIELDS);
  if (!answered) {
    uint64_t at = 0;
    for (int i = 0; i < FIELDS; i++) {
      answers[i].key_ok = nondet_bool();
      answers[i].field_ok = nondet_bool();
      answers[i].number = nondet_u32();
      __CPROVER_assume(answers[i].number >= 1 && answers[i].number <= 536870911);
      answers[i].wire = nondet_u32();
      __CPROVER_assume(answers[i].wire <= 7);
      answers[i].value = nondet_u64();
      answers[i].length = 0;
      if (answers[i].wire == 2) {
        answers[i].length = nondet_u64();
        __CPROVER_assume(answers[i].value <= src.len);
        __CPROVER_assume(answers[i].length <= src.len - answers[i].value);
      }
      /* Past the end of the message no field is asked for. */
      answers[i].at = nondet_u64();
      __CPROVER_assume(answers[i].at <= src.len && (answers[i].at > at || at == src.len));
      at = answers[i].at;
    }
    answered = 1;
  }
  in->private_impl.f_f_number = answers[field].number;
  in->private_impl.f_f_wire = answers[field].wire;
  return status_of(answers[field].key_ok);
}

static wuffs_base__status read_field (wuffs_protobuf__reader *in, wuffs_base__slice_u8 src) {
  in->private_impl.f_f_at = answers[field].at;
  in->private_impl.f_f_value = answers[field].value;
  in->private_impl.f_f_length = answers[field].length;
  return status_of(answers[field++].field_ok);
}

#define wuffs_protobuf__reader__initialize start_reader
#define wuffs_protobuf__reader__key read_key
#define wuffs_protobuf__reader__field read_field
#include "protobuf.c"

static struct message *made;

/* One block for each size that a message of up to FIELDS fields can
 * have: over a block of any size the solver runs out of memory. */
void *lua_newuserdatauv (lua_State *L, size_t size, int values) {
  for (size_t fields = 0; fields <= FIELDS; fields++) {
    size_t slots = fields == 0 ? 0 : 4;
    while (slots < fields * 2) slots *= 2;
    size_t block = sizeof(struct message) + fields * sizeof(struct entry) + slots * sizeof(int32_t);
    if (size == block) made = malloc(block);
  }
  __CPROVER_assert(made != NULL, "a message has the size of its fields and their table");
  __CPROVER_assume(made != NULL);
  return made;
}

void *luaL_checkudata (lua_State *L, int arg, const char *name) {
  return made;
}

int snprintf (char *into, size_t size, const char *format, ...) {
  __CPROVER_assert(__CPROVER_w_ok(into, size), "snprintf writes inside its buffer");
  return 0;
}

void decode_and_ask (void) {
  lua_State *L = NULL;
  multiplier = nondet_u64() | 1;
  protobuf_decode(L);
  if (made != NULL) message_bytes(L);
}
