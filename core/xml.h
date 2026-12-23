/* XML text to a stream of events, and what a writer of XML asks of a
 * string. */

#ifndef COSMIC_XML_H
#define COSMIC_XML_H

#include "lua.h"

/* Opens the table that backs the [`cosmic.xml`] wrapper, registered under
 * the raw [`internal.cosmic.xml`] name. */
int cosmic_open_xml (lua_State *L);

#endif
