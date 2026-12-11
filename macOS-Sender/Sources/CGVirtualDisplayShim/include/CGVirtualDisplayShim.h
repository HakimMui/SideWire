#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Wrapper around macOS's private CGVirtualDisplay API for clean Swift interop.
@interface SWVirtualDisplayHandle : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) NSUInteger physicalWidth;
@property (nonatomic, readonly) NSUInteger physicalHeight;
@property (nonatomic, readonly) BOOL hiDPI;

/// Creates and registers a virtual display with macOS WindowServer.
/// Returns nil if CGVirtualDisplay is unavailable or creation fails.
- (nullable instancetype)initWithName:(NSString *)name
                        physicalWidth:(NSUInteger)physicalWidth
                       physicalHeight:(NSUInteger)physicalHeight
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI
                                 ppi:(double)ppi;

/// Destroys the virtual display immediately.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
