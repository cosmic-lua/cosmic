/*
 * Named fault points. `COSMIC_FAULT("renameat")` is true when a
 * test has armed that point with [`testing.fail_at`] and its turn has
 * come, and the call it guards then reports a failure of its own shape
 * instead of being made -- which is how a test reaches a library call's
 * failure paths when nothing it can arrange makes the library fail.
 *
 * A test that arms a point with [`testing.exchange_at`] has it swap the
 * files of two names and return false: what another program could do at
 * that moment, done at that moment. A point that stands for such a
 * moment alone, and for no failure, drops the macro's value.
 *
 * Only the checked core has fault points (core/testing_checked.c); in
 * every other core the macro is the constant false, and the guarded call is
 * all that is compiled.
 */

#ifndef COSMIC_FAULT_H
#define COSMIC_FAULT_H

#include <stdbool.h>

#ifdef COSMIC_CHECKED

/* True, once, when `point` is armed and its skipped calls are used up. */
bool cosmic_fault (const char *point);
#define COSMIC_FAULT(point) cosmic_fault(point)

#else

#define COSMIC_FAULT(point) false

#endif

#endif
