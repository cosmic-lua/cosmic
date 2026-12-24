/* A child's status, for Lua's lauxlib.c, which includes this header
 * wherever it is built for POSIX. wasi-libc's own does not compile, and a
 * wasm program has no child to wait for. */

#ifndef COSMIC_WASM_WAIT_H
#define COSMIC_WASM_WAIT_H

#define WIFEXITED(status) ((void)(status), 0)
#define WEXITSTATUS(status) (status)
#define WIFSIGNALED(status) ((void)(status), 0)
#define WTERMSIG(status) (status)

#endif
