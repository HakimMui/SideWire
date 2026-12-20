#import "CGVirtualDisplayShim.h"

// Private CoreGraphics Virtual Display declarations (macOS 12+)
@interface CGVirtualDisplayMode : NSObject
@property (readonly, nonatomic) NSUInteger width;
@property (readonly, nonatomic) NSUInteger height;
@property (readonly, nonatomic) double refreshRate;
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) NSUInteger hiDPI;
@property (copy, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (copy, nonatomic) NSString *name;
@property (nonatomic) NSUInteger maxPixelsWide;
@property (nonatomic) NSUInteger maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) uint32_t serialNum;
@property (nonatomic) CGPoint whitePoint;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (copy, nonatomic) void (^terminationHandler)(id display, id error);
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation SWVirtualDisplayHandle {
    id _virtualDisplay;
}

- (nullable instancetype)initWithName:(NSString *)name
                        physicalWidth:(NSUInteger)physicalWidth
                       physicalHeight:(NSUInteger)physicalHeight
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI
                                  ppi:(double)ppi {
    self = [super init];
    if (!self) return nil;

    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");

    if (!descriptorClass || !displayClass || !settingsClass || !modeClass) {
        NSLog(@"[SideWire] CGVirtualDisplay private classes not available on this macOS version");
        return nil;
    }

    CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
    descriptor.queue = dispatch_get_main_queue();
    descriptor.name = name;
    descriptor.maxPixelsWide = physicalWidth;
    descriptor.maxPixelsHigh = physicalHeight;

    // Physical size in mm based on tablet PPI (approx 220-260 PPI for Huawei MatePad)
    double effectivePPI = (ppi > 72.0) ? ppi : 220.0;
    double widthMM = ((double)physicalWidth / effectivePPI) * 25.4;
    double heightMM = ((double)physicalHeight / effectivePPI) * 25.4;
    descriptor.sizeInMillimeters = CGSizeMake(widthMM, heightMM);

    // Distinct synthetic vendor/product IDs for SideWire
    descriptor.vendorID = 0x5357;   // 'SW'
    descriptor.productID = 0x0001;
    descriptor.serialNum = 0x27183;

    // Standard sRGB / Display P3-friendly primaries
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    descriptor.redPrimary = CGPointMake(0.6400, 0.3300);
    descriptor.greenPrimary = CGPointMake(0.3000, 0.6000);
    descriptor.bluePrimary = CGPointMake(0.1500, 0.0600);

    descriptor.terminationHandler = ^(id display, id error) {
        NSLog(@"[SideWire] CGVirtualDisplay terminated: %@", error);
    };

    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display || display.displayID == kCGNullDirectDisplay) {
        NSLog(@"[SideWire] Failed to create CGVirtualDisplay");
        return nil;
    }

    // When hiDPI is enabled, physicalWidth/Height represent the 2x Retina backing store
    // (logicalWidth = physicalWidth/2, logicalHeight = physicalHeight/2), enabling crisp
    // fractional HiDPI supersampling (e.g. 1280x800 HiDPI @ 2560x1600 downscaled to 1920x1200).
    NSMutableArray<CGVirtualDisplayMode *> *modes = [NSMutableArray array];
    NSUInteger longEdge = MAX(physicalWidth, physicalHeight);
    NSUInteger shortEdge = MIN(physicalWidth, physicalHeight);
    if (hiDPI && longEdge >= 1000 && shortEdge >= 600) {
        CGVirtualDisplayMode *retinaLogicalMode =
            [[modeClass alloc] initWithWidth:physicalWidth / 2
                                      height:physicalHeight / 2
                                 refreshRate:refreshRate];
        [modes addObject:retinaLogicalMode];
    } else {
        CGVirtualDisplayMode *nativeMode =
            [[modeClass alloc] initWithWidth:physicalWidth
                                      height:physicalHeight
                                 refreshRate:refreshRate];
        [modes addObject:nativeMode];
    }

    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = modes;

    BOOL applied = [display applySettings:settings];
    if (!applied) {
        NSLog(@"[SideWire] Warning: applySettings returned NO for %lux%lu (hiDPI=%d)",
              (unsigned long)physicalWidth, (unsigned long)physicalHeight, hiDPI);
    }

    _virtualDisplay = display;
    _displayID = display.displayID;
    _physicalWidth = physicalWidth;
    _physicalHeight = physicalHeight;
    _hiDPI = hiDPI;

    return self;
}

- (void)invalidate {
    _virtualDisplay = nil;
    _displayID = kCGNullDirectDisplay;
}

- (void)dealloc {
    [self invalidate];
}

@end
