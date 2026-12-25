/*
 * The Lua environment cosmic runs programs in: the pure libraries and
 * nothing that reaches outside the process. Files, streams, environment,
 * time and processes are cosmic modules over the syscall table, so one
 * call behaves the same on both systems and the sandbox has one door.
 */

#ifndef COSMIC_SURFACE_H
#define COSMIC_SURFACE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "lua.h"

/* Creates the state and opens the surface. `logical_executable` is the path a
 * program can execute to relaunch this same logical artifact. Returns NULL
 * when there is no memory for a state at all, or when the VM cannot hold the
 * list of the C functions whose calls run no finalizer, which only a change
 * to the standard library could make so (`mark_inert`). */
lua_State *cosmic_surface_open (const char *logical_executable);

/* Names the C function at `idx`, a light one or a closure's, one whose
 * calls from Lua code run no pending finalizer, as the checker counts it
 * as running no code of the program
 * (patch/lua/26-finalizers-at-c-calls-inert-gc.txt). A value that is no
 * C function is left as it is. False only when the VM's list is full. */
bool cosmic_surface_set_inert (lua_State *L, int idx);

/* The bytes the state's allocator holds for Lua: its objects, which
 * LUA_GCCOUNT counts, and the buffers and external strings it does not
 * (a luaL_Buffer's box, luaL_pushresult's string). */
size_t cosmic_surface_allocated (void);

/* The bytes the state's allocator has given Lua since the state was made:
 * the whole of each block made or made larger. It never falls. */
int64_t cosmic_surface_given (void);

/* Closes a state cosmic_surface_open made, and frees the big blocks its
 * allocator kept for reuse. */
void cosmic_surface_close (lua_State *L);
/* For a process that exits next: closes the state's pending to-be-closed
 * values and runs every finalizer, as cosmic_surface_close does, but frees
 * none of its memory, which the exit gives back whole. The checked core
 * closes it all, so Lua's own asserts that every byte came back run. */
void cosmic_surface_finish (lua_State *L);

/* Room for the longest path Linux takes, a colon and a line. */
#define COSMIC_RAISED_CAPACITY 4128

/* Writes into `out` where an error now being raised was raised, for a
 * message handler: "chunk:line" of the first frame from `level` up that runs
 * a Lua function outside the standard library, whose line is the program's,
 * or else of the first that runs one: where every frame has the name of a
 * module of the library or of the tool, no program's is known. False, with `out` untouched, where the
 * stack holds none. An error a coroutine raised is placed where the running
 * thread resumed it. Allocates nothing. */
bool cosmic_surface_raised (lua_State *L, int level, char *out, size_t size);

/* If `name` is a library the surface removed (io, os, debug), pushes
 * what to write instead and returns true; otherwise pushes nothing and
 * returns false. */
bool cosmic_surface_push_removed_library (lua_State *L, const char *name);

/* Says that the program's main function runs in the coroutine `L`, as where
 * its host needs the thread back while it waits (core/wasm/entry.c): C that
 * asks for a module there is the core's own, as on the main thread. No other
 * core has it: nothing would call it there, and the suite on macOS counts
 * such a function and refuses it as one no test enters. */
#if defined(__wasm__)
void cosmic_surface_set_main (lua_State *L);
#endif

#endif
