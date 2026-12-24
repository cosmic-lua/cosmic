/* What protobuf_fields.h takes for true of core/protobuf.wuffs: from any
 * place in a message, a key and a field that are read leave the reader
 * further on and inside the message, and the bytes of a
 * length-delimited field lie inside it too. */
#include <stdlib.h>

#include "protobuf_wuffs.h"

size_t nondet_size (void);
uint64_t nondet_u64 (void);

void one_field (void) {
  size_t size = nondet_size();
  __CPROVER_assume(size <= MOST);
  uint8_t *data = malloc(size);
  __CPROVER_assume(data != NULL);
  wuffs_base__slice_u8 src = wuffs_base__make_slice_u8(data, size);
  wuffs_protobuf__reader in;
  wuffs_base__status status = wuffs_protobuf__reader__initialize(&in, sizeof in, WUFFS_VERSION, 0);
  __CPROVER_assert(status.repr == NULL, "the reader starts");
  uint64_t before = nondet_u64();
  __CPROVER_assume(before <= size);
  in.private_impl.f_f_at = before;
  in.private_impl.f_f_length = nondet_u64();
  in.private_impl.f_f_value = nondet_u64();
  status = wuffs_protobuf__reader__key(&in, src);
  if (status.repr != NULL) return;
  status = wuffs_protobuf__reader__field(&in, src);
  if (status.repr != NULL) return;
  uint64_t at = wuffs_protobuf__reader__at(&in);
  uint64_t value = wuffs_protobuf__reader__value(&in);
  uint64_t length = wuffs_protobuf__reader__length(&in);
  uint32_t number = wuffs_protobuf__reader__number(&in);
  uint32_t wire = wuffs_protobuf__reader__wire(&in);
  __CPROVER_assert(at > before && at <= size, "the reader moves on, inside the message");
  __CPROVER_assert(wire <= 7, "a wire type has three bits");
  __CPROVER_assert(number >= 1 && number <= 536870911, "a field number is in range");
  if (wire == 2) {
    __CPROVER_assert(value <= size && length <= size - value, "a field lies inside the message");
  } else {
    __CPROVER_assert(length == 0, "a number has no length");
  }
}
