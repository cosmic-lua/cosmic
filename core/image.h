/* Raster images decoded to pixels, by Wuffs' PNG, JPEG, GIF and WebP
 * decoders, and PNG's row filters, for [`cosmic.image`]. */

#ifndef COSMIC_IMAGE_H
#define COSMIC_IMAGE_H

#include "lua.h"

/* Opens the table that backs [`cosmic.image`], registered under the raw
 * [`internal.cosmic.image`] name. */
int cosmic_open_image (lua_State *L);

#endif
