/* Images for the display on macOS: Metal textures on IOSurfaces, which other processes can
 * open by id.
 */
#ifndef WK_SURFACE_H
#define WK_SURFACE_H

#include <stdbool.h>
#include <stdint.h>

/* Returns a retained id<MTLTexture>, RGB10A2 if ten_bit, else BGRA8. NULL on failure. */
void *wk_surface_texture(uint32_t width, uint32_t height, bool ten_bit);

/* The id for IOSurfaceLookup(), 0 if the Metal object is not one of the textures above. */
uint32_t wk_surface_id(void *metal_object);

#endif
