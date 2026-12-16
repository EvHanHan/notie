#import "DrawingCapture.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>

static NSURL *DrawingDirectory(void) {
    NSString *override = NSProcessInfo.processInfo.environment[@"NOTIE_DRAWING_DIRECTORY"];
    if (override.length) return [NSURL fileURLWithPath:override isDirectory:YES];
    return [[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"Notie/Drawings" isDirectory:YES];
}

@interface NotieDrawingView : NSView
@property NSImage *screenshot;
@property NSMutableArray<NSBezierPath *> *strokes;
@property NSBezierPath *current;
@property (copy) void (^strokeBegan)(void);
@property (copy) void (^strokeEnded)(void);
- (NSData *)png;
@end

@implementation NotieDrawingView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) _strokes = [NSMutableArray array];
    return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (void)render {
    [self.screenshot drawInRect:self.bounds];
    [NSColor.systemRedColor setStroke];
    for (NSBezierPath *path in self.strokes) [path stroke];
    [self.current stroke];
}
- (void)drawRect:(NSRect)dirtyRect { [self render]; }
- (void)mouseDown:(NSEvent *)event {
    if (self.strokeBegan) self.strokeBegan();
    self.current = [NSBezierPath bezierPath];
    self.current.lineWidth = 5;
    self.current.lineCapStyle = NSLineCapStyleRound;
    self.current.lineJoinStyle = NSLineJoinStyleRound;
    NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    [self.current moveToPoint:point];
    [self.current lineToPoint:NSMakePoint(point.x + 0.1, point.y)];
    self.needsDisplay = YES;
}
- (void)mouseDragged:(NSEvent *)event {
    [self.current lineToPoint:[self convertPoint:event.locationInWindow fromView:nil]];
    self.needsDisplay = YES;
}
- (void)mouseUp:(NSEvent *)event {
    if (!self.current) return;
    [self.current lineToPoint:[self convertPoint:event.locationInWindow fromView:nil]];
    [self.strokes addObject:self.current];
    self.current = nil;
    self.needsDisplay = YES;
    if (self.strokeEnded) self.strokeEnded();
}
- (NSData *)png {
    CGFloat scale = MIN(1, 2000 / self.bounds.size.width);
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)(self.bounds.size.width * scale) pixelsHigh:(NSInteger)(self.bounds.size.height * scale) bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
    if (!context) return nil;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = context;
    NSAffineTransform *transform = [NSAffineTransform transform];
    [transform scaleBy:scale]; [transform concat];
    [self render];
    [NSGraphicsContext restoreGraphicsState];
    return [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}
@end

@interface NotieDrawingWindow : NSWindow
@end
@implementation NotieDrawingWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

@interface NotieDrawingCapture ()
@property NotieDrawingWindow *window;
@property NotieDrawingView *view;
@property NSTimer *idleTimer;
@property NSString *captureID;
@property NSUInteger revision;
@property BOOL capturing;
@property NSTimeInterval idleDelay;
@property NSRunningApplication *previousApp;
@end

@implementation NotieDrawingCapture
- (instancetype)init {
    if ((self = [super init])) _idleDelay = 2;
    return self;
}
- (BOOL)visible { return self.window.isVisible; }
- (void)showError:(NSString *)message {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Screenshot drawing";
    alert.informativeText = message;
    [alert runModal];
}
- (void)capture {
    if (self.capturing || self.visible) return;
    if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) {
        [self showError:@"Allow Notie in System Settings → Privacy & Security → Screen Recording, then try Draw on Screenshot again. macOS may require you to relaunch Notie."];
        return;
    }
    NSPoint pointer = NSEvent.mouseLocation;
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *candidate in NSScreen.screens) if (NSPointInRect(pointer, candidate.frame)) { screen = candidate; break; }
    if (!screen) return;
    CGDirectDisplayID displayID = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    self.previousApp = NSWorkspace.sharedWorkspace.frontmostApplication;
    self.capturing = YES;
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES completionHandler:^(SCShareableContent *content, NSError *error) {
        SCDisplay *display = nil;
        for (SCDisplay *candidate in content.displays) if (candidate.displayID == displayID) { display = candidate; break; }
        if (error || !display) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.capturing = NO;
                [self showError:error.localizedDescription ?: @"The selected display could not be captured."];
            });
            return;
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        SCStreamConfiguration *configuration = [SCStreamConfiguration new];
        configuration.width = CGDisplayPixelsWide(displayID);
        configuration.height = CGDisplayPixelsHigh(displayID);
        configuration.showsCursor = NO;
        [SCScreenshotManager captureImageWithFilter:filter configuration:configuration completionHandler:^(CGImageRef image, NSError *captureError) {
            NSImage *snapshot = image ? [[NSImage alloc] initWithCGImage:image size:screen.frame.size] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                self.capturing = NO;
                if (!snapshot) { [self showError:captureError.localizedDescription ?: @"Could not capture this display."]; return; }
                [self showImage:snapshot frame:screen.frame];
            });
        }];
    }];
}
- (void)showImage:(NSImage *)image frame:(NSRect)frame {
    [self.idleTimer invalidate]; self.idleTimer = nil;
    self.captureID = NSUUID.UUID.UUIDString; self.revision = 0;
    self.view = [[NotieDrawingView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    self.view.screenshot = image;
    __weak NotieDrawingCapture *weakSelf = self;
    self.view.strokeBegan = ^{ [weakSelf.idleTimer invalidate]; weakSelf.idleTimer = nil; };
    self.view.strokeEnded = ^{
        NotieDrawingCapture *strongSelf = weakSelf;
        if (!strongSelf) return;
        if ([strongSelf saveDrawing:YES]) [strongSelf scheduleClose];
    };
    self.window = [[NotieDrawingWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    self.window.releasedWhenClosed = NO;
    self.window.level = NSFloatingWindowLevel;
    self.window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.window.contentView = self.view;
    NSButton *close = [NSButton buttonWithTitle:@"Close" target:self action:@selector(close)];
    close.frame = NSMakeRect(frame.size.width - 112, frame.size.height - 65, 88, 32);
    close.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [self.view addSubview:close];
    [NSApp activateIgnoringOtherApps:YES];
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:self.view];
    [self saveDrawing:YES];
}
- (BOOL)saveDrawing:(BOOL)drawing {
    if (!self.view) return NO;
    NSData *png = [self.view png];
    if (!png) { [self showError:@"Could not encode the drawing. It remains open so you can try again."]; return NO; }
    NSURL *directory = DrawingDirectory();
    NSError *error = nil;
    NSDictionary *metadata = @{@"capture_id":self.captureID, @"revision":@(self.revision + 1), @"strokes":@(self.view.strokes.count), @"drawing":@(drawing), @"updated_at":[NSISO8601DateFormatter.new stringFromDate:NSDate.date]};
    NSData *json = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:&error];
    BOOL saved = json && [NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:&error] && [png writeToURL:[directory URLByAppendingPathComponent:@"latest.png"] options:NSDataWritingAtomic error:&error] && [json writeToURL:[directory URLByAppendingPathComponent:@"latest.json"] options:NSDataWritingAtomic error:&error];
    if (!saved) { [self showError:error.localizedDescription ?: @"Could not save your drawing."]; return NO; }
    self.revision += 1;
    return YES;
}
- (void)scheduleClose {
    [self.idleTimer invalidate];
    __weak NotieDrawingCapture *weakSelf = self;
    self.idleTimer = [NSTimer timerWithTimeInterval:self.idleDelay repeats:NO block:^(NSTimer *timer) {
        NotieDrawingCapture *strongSelf = weakSelf;
        if (strongSelf && !strongSelf.view.current) [strongSelf close];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.idleTimer forMode:NSRunLoopCommonModes];
}
- (void)close {
    [self.idleTimer invalidate]; self.idleTimer = nil;
    if (!self.view) return;
    if (self.view.current) { [self.view.strokes addObject:self.view.current]; self.view.current = nil; }
    if (![self saveDrawing:NO]) return;
    [self.window orderOut:nil]; self.window = nil; self.view = nil;
    if (self.previousApp.processIdentifier != NSProcessInfo.processInfo.processIdentifier) [self.previousApp activateWithOptions:0];
    self.previousApp = nil;
}
@end

// Native lifecycle check: PNG export, idle cancellation during a held stroke,
// then automatic dismissal with the final snapshot retained for MCP.
BOOL NotieRunDrawingTests(void) {
    [NSApplication sharedApplication];
    NotieDrawingCapture *capture = [NotieDrawingCapture new];
    capture.idleDelay = 0.08;
    capture.captureID = @"test";
    capture.view = [[NotieDrawingView alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
    capture.view.screenshot = [[NSImage alloc] initWithSize:NSMakeSize(200, 100)];
    NSBezierPath *stroke = [NSBezierPath bezierPath];
    [stroke moveToPoint:NSMakePoint(10, 10)]; [stroke lineToPoint:NSMakePoint(80, 80)];
    [capture.view.strokes addObject:stroke];
    if (![capture saveDrawing:YES]) return NO;
    [capture scheduleClose];
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
    [capture.idleTimer invalidate]; capture.view.current = [NSBezierPath bezierPath];
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.12]];
    if (!capture.view) return NO;
    capture.view.current = nil;
    [capture scheduleClose];
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.12]];
    NSDictionary *metadata = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfURL:[DrawingDirectory() URLByAppendingPathComponent:@"latest.json"]] options:0 error:nil];
    NSImage *saved = [[NSImage alloc] initWithContentsOfURL:[DrawingDirectory() URLByAppendingPathComponent:@"latest.png"]];
    return !capture.view && saved != nil && [metadata[@"strokes"] integerValue] == 1 && [metadata[@"drawing"] isEqual:@NO];
}
