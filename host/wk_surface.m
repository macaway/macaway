#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>

#include "wk_surface.h"

void *
wk_surface_texture(uint32_t width, uint32_t height, bool ten_bit)
{
   @autoreleasepool {
      const size_t pitch = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, (size_t)width * 4);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
      /* Without kIOSurfaceIsGlobal, only a Mach message can hand the surface to the viewer. */
      NSDictionary *props = @{
         (id)kIOSurfaceIsGlobal : @YES,
         (id)kIOSurfaceWidth : @(width),
         (id)kIOSurfaceHeight : @(height),
         (id)kIOSurfaceBytesPerElement : @4,
         (id)kIOSurfaceBytesPerRow : @(pitch),
         (id)kIOSurfacePixelFormat : @(ten_bit ? 'l10r' : 'BGRA'),
      };
#pragma clang diagnostic pop
      IOSurfaceRef surface = IOSurfaceCreate((CFDictionaryRef)props);
      if (!surface)
         return NULL;

      static id<MTLDevice> device;
      static dispatch_once_t once;
      dispatch_once(&once, ^{
         /* the only device there is on Apple Silicon, so also the driver's */
         device = MTLCreateSystemDefaultDevice();
      });

      MTLTextureDescriptor *desc = [MTLTextureDescriptor
         texture2DDescriptorWithPixelFormat:ten_bit ? MTLPixelFormatRGB10A2Unorm
                                                    : MTLPixelFormatBGRA8Unorm
                                      width:width
                                     height:height
                                  mipmapped:NO];
      desc.storageMode = MTLStorageModeShared;
      desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget |
                   MTLTextureUsagePixelFormatView;
      id<MTLTexture> texture = [device newTextureWithDescriptor:desc
                                                      iosurface:surface
                                                          plane:0];
      CFRelease(surface);
      return texture;
   }
}

uint32_t
wk_surface_id(void *metal_object)
{
   id object = (id)metal_object;
   if (![object conformsToProtocol:@protocol(MTLTexture)])
      return 0;
   IOSurfaceRef surface = ((id<MTLTexture>)object).iosurface;
   return surface ? IOSurfaceGetID(surface) : 0;
}
