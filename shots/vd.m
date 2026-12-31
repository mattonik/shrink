// Keeps a 2x virtual display alive and makes it the main one.
#import <AppKit/AppKit.h>
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)w height:(uint32_t)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) uint32_t hiDPI; @property(retain,nonatomic) NSArray *modes;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain,nonatomic) dispatch_queue_t queue; @property(retain,nonatomic) NSString *name;
@property(nonatomic) uint32_t maxPixelsWide, maxPixelsHigh, productID, vendorID, serialNum; @property(nonatomic) CGSize sizeInMillimeters;
@end
@interface CGVirtualDisplay : NSObject
@property(readonly,nonatomic) uint32_t displayID;
- (instancetype)initWithDescriptor:(id)d; - (BOOL)applySettings:(id)s;
@end
int main(void) { @autoreleasepool {
  CGVirtualDisplayDescriptor *d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  d.queue = dispatch_get_main_queue(); d.name = @"Shots"; d.maxPixelsWide = 2880; d.maxPixelsHigh = 1800;
  d.sizeInMillimeters = CGSizeMake(330, 206); d.productID = 0x1234; d.vendorID = 0x3456; d.serialNum = 1;
  CGVirtualDisplay *v = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  CGVirtualDisplaySettings *s = [NSClassFromString(@"CGVirtualDisplaySettings") new]; s.hiDPI = 1;
  Class M = NSClassFromString(@"CGVirtualDisplayMode");
  s.modes = @[[[M alloc] initWithWidth:2880 height:1800 refreshRate:60], [[M alloc] initWithWidth:1440 height:900 refreshRate:60]];
  printf("id %u apply %d\n", v.displayID, [v applySettings:s]); fflush(stdout);
  sleep(2);
  NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(v.displayID, (__bridge CFDictionaryRef)@{(id)kCGDisplayShowDuplicateLowResolutionModes: @YES}));
  CGDirectDisplayID old = CGMainDisplayID(); CGDisplayConfigRef c; CGBeginDisplayConfiguration(&c);
  for (id m in modes) { CGDisplayModeRef r = (__bridge CGDisplayModeRef)m;
    printf("mode %zu %zu px %zu\n", CGDisplayModeGetWidth(r), CGDisplayModeGetHeight(r), CGDisplayModeGetPixelWidth(r));
    if (CGDisplayModeGetWidth(r) == 1440 && CGDisplayModeGetPixelWidth(r) == 2880) CGConfigureDisplayWithDisplayMode(c, v.displayID, r, NULL); }
  CGConfigureDisplayOrigin(c, v.displayID, 0, 0); CGConfigureDisplayOrigin(c, old, 1440, 0);
  printf("done %d main %u\n", CGCompleteDisplayConfiguration(c, kCGConfigureForSession), CGMainDisplayID()); fflush(stdout);
  [[NSRunLoop mainRunLoop] run]; while (1) sleep(60);
} }
