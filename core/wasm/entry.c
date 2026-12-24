/* The wasm core's `main`: a program is the wasm module with its database
 * in linear memory, or a bare core told to read one,
 *
 *     cosmic-core.wasm --database FILE [program args]
 *
 * as every other core takes it. There is no launcher, no artifact and no
 * descriptor to hold: SQLite reads the bytes where they lie. */

#include "compat.h"

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "sqlite3.h"
#include "startup.h"
#include "store.h"
#include "surface.h"

/* The program this module carries: none in a bare core. A program's
 * writer (internal/build/wasm_program.tl) adds the database as a data
 * segment past the core's own memory, and a second segment over this
 * record, whose address the module exports by its name. Volatile, as the
 * compiler sees nothing write it. */
struct cosmic_wasm_carried {
  unsigned char *database;
  size_t length;
};
extern volatile struct cosmic_wasm_carried cosmic_wasm_program;
volatile struct cosmic_wasm_carried cosmic_wasm_program;

static int complain (const char *what, const char *path) {
  if (path == NULL) fprintf(stderr, "cosmic: %s\n", what);
  else fprintf(stderr, "cosmic: --database %s: %s\n", path, what);
  return 2;
}

/* The bytes of the file at `path`, for the life of the process, or NULL. */
static unsigned char *whole_file (const char *path, size_t *length) {
  FILE *file = fopen(path, "rb");
  if (file == NULL) return NULL;
  struct stat found;
  unsigned char *bytes = NULL;
  if (fstat(fileno(file), &found) == 0 && found.st_size > 0) {
    *length = (size_t)found.st_size;
    bytes = malloc(*length);
    if (bytes != NULL && fread(bytes, 1, *length, file) != *length) {
      free(bytes);
      bytes = NULL;
    }
  }
  fclose(file);
  return bytes;
}

/* Opens `program`'s bytes as a database, read where they lie, or NULL. */
static sqlite3 *open_program (const struct cosmic_wasm_carried *program) {
  sqlite3 *db = NULL;
  sqlite3_int64 length = (sqlite3_int64)program->length;
  if (sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK &&
      sqlite3_deserialize(db, "main", program->database, length, length, SQLITE_DESERIALIZE_READONLY) == SQLITE_OK &&
      sqlite3_exec(db, "SELECT 1 FROM sqlite_schema", NULL, NULL, NULL) == SQLITE_OK) {
    return db;
  }
  sqlite3_close_v2(db);
  return NULL;
}

int main (int argc, char **argv) {
  struct cosmic_wasm_carried program = { cosmic_wasm_program.database, cosmic_wasm_program.length };
  const char *path = NULL;
  if (program.length == 0) {
    if (argc < 3 || strcmp(argv[1], "--database") != 0)
      return complain("this core carries no program: run it with --database FILE", NULL);
    path = argv[2];
    program.database = whole_file(path, &program.length);
    if (program.database == NULL) return complain("cannot read it", path);
    argc -= 2;
    argv += 2;
  }
  sqlite3_initialize();
  lua_State *L = cosmic_surface_open(argc > 0 ? argv[0] : "cosmic");
  sqlite3 *db = L == NULL ? NULL : open_program(&program);
  if (db == NULL) {
    if (path != NULL) free(program.database);
    return complain(L == NULL ? "no memory for a Lua state" : "it is not a cosmic database", path);
  }
  cosmic_store_install(L, db, NULL);
  int status = cosmic_run_main(L, argc, argv);
  cosmic_surface_finish(L);
  sqlite3_close_v2(db);
  if (path != NULL) free(program.database);
  fflush(NULL);
  return status;
}
