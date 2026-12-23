/* The common tokens of Teal source, read for [`lang.lexer`]. */

#ifndef COSMIC_LEXER_H
#define COSMIC_LEXER_H

#include "lua.h"

/* Opens the table that backs [`lang.lexer`], registered under the raw
 * [`internal.cosmic.lexer`] name. */
int cosmic_open_lexer (lua_State *L);

#endif
