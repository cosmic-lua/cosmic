/* DNS messages read into Lua's tables, for cosmic/dns.tl. */

#ifndef COSMIC_DNS_H
#define COSMIC_DNS_H

#include "lua.h"

/* Opens the table registered under the raw [`internal.cosmic.dns`]
 * name. */
int cosmic_open_dns (lua_State *L);

#endif
