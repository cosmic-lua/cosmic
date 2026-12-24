/* The digits of a float, for a writer that lays them out by its own rules:
 * JSON (core/json.c) and Lua's tostring
 * (patch/lua/79-float-text-shortest.txt). */

#ifndef COSMIC_SHORTEST_H
#define COSMIC_SHORTEST_H

/* The most digits a double needs to be read back as itself. */
#define COSMIC_SHORTEST_DIGITS 17

/* Writes to `digits` the fewest digits that read back as |f|, the nearest
 * to it of those, and returns how many they are: |f| is 0.<digits> times
 * ten to `*point`. The first and last are not 0, except that zero is
 * "0" with a point of 1. `f` is finite. The bytes of `digits` past them
 * hold nothing of use. */
int cosmic_shortest_digits (double f, char digits[COSMIC_SHORTEST_DIGITS], int *point);

#endif
