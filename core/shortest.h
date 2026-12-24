/* The digits of a float, for a writer that lays them out by its own rules:
 * JSON (core/json.c) and Lua's tostring
 * (patch/lua/79-float-text-shortest.txt); and the way back, for Lua's reader
 * of numbers (patch/lua/80-float-read-fast.txt). */

#ifndef COSMIC_SHORTEST_H
#define COSMIC_SHORTEST_H

#include <stdbool.h>
#include <stdint.h>

/* The most digits a double needs to be read back as itself. */
#define COSMIC_SHORTEST_DIGITS 17

/* Writes to `digits` the fewest digits that read back as |f|, the nearest
 * to it of those, and returns how many they are: |f| is 0.<digits> times
 * ten to `*point`. The first and last are not 0, except that zero is
 * "0" with a point of 1. `f` is finite. The bytes of `digits` past them
 * hold nothing of use. */
int cosmic_shortest_digits (double f, char digits[COSMIC_SHORTEST_DIGITS], int *point);

/* Reads back a float's digits: `*f` is the double nearest to `whole` times
 * ten to the `tens`. False, with `*f` as it was, where this does not settle
 * which one that is: near a tie, or with a power of ten outside Wuffs' table. */
bool cosmic_read_double (uint64_t whole, int tens, double *f);

#endif
