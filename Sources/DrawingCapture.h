#import <Cocoa/Cocoa.h>

// Owns screenshot annotation only; voice and interpretation remain in Codex.
@interface NotieDrawingCapture : NSObject
@property (nonatomic, readonly) BOOL visible;
- (void)capture;
- (void)close;
@end

BOOL NotieRunDrawingTests(void);
