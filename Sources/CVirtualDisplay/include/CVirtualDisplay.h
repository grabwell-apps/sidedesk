// Declarations of CoreGraphics' CGVirtualDisplay classes, which have no public header (macOS 14+).
// Property names as in Chromium's virtual_display_mac_util.mm and Crisp (MIT). Check NSClassFromString("CGVirtualDisplay")
// before use.
#ifndef SIDEDESK_CVIRTUALDISPLAY_H
#define SIDEDESK_CVIRTUALDISPLAY_H

#include <CoreGraphics/CoreGraphics.h>
#include <stdint.h>

#define SD_WEAK __attribute__((weak_import))

#ifdef __OBJC__
#import <Foundation/Foundation.h>

SD_WEAK
@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic) CGSize   sizeInMillimeters;
@property (nonatomic) uint32_t maxPixelsWide;
@property (nonatomic) uint32_t maxPixelsHigh;
@property (nonatomic) NSPoint  whitePoint;
@property (nonatomic) NSPoint  redPrimary;
@property (nonatomic) NSPoint  greenPrimary;
@property (nonatomic) NSPoint  bluePrimary;
@property (nonatomic) dispatch_queue_t queue;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t serialNum;
@end

SD_WEAK
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)refreshRate;
@property (nonatomic, readonly) NSUInteger width;
@property (nonatomic, readonly) NSUInteger height;
@property (nonatomic, readonly) double     refreshRate;
@end

SD_WEAK
@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) BOOL hiDPI;
@property (nonatomic, copy) NSArray *modes;
@end

SD_WEAK
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end
#endif

#endif
