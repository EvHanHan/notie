#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <EventKit/EventKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <os/log.h>
#import "DrawingCapture.h"

static NSString * const MarkdownFileBookmarkKey = @"MarkdownFileBookmark";
static NSString * const MarkdownFilePathKey = @"MarkdownFilePath";
static NSString * const RecordingsFolderBookmarkKey = @"RecordingsFolderBookmark";
static NSString * const RecordingsFolderPathKey = @"RecordingsFolderPath";
static NSString * const LastRecordingFolderPathKey = @"LastRecordingFolderPath";
static NSString * const LastTranscriptFilePathKey = @"LastTranscriptFilePath";
static NSString * const SaveDestinationKey = @"SaveDestination";
static NSString * const SaveDestinationMarkdown = @"markdown";
static NSString * const SaveDestinationAppleNotes = @"appleNotes";
static NSString * const SaveDestinationAppleReminders = @"appleReminders";
static unichar const ImagePreviewPlaceholderCharacter = 0xFFFC;
typedef BOOL (^NotieTranscriptionCompletion)(BOOL helperSucceeded, NSURL *sessionURL, NSError **outError);

static os_log_t NotieRecordingLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("local.notie", "recording");
    });
    return log;
}

static void NotieLogRecordingMessage(NSString *message) {
    os_log_info(NotieRecordingLog(), "%{public}@", message ?: @"");
}

static void NotieLogRecordingError(NSString *message) {
    os_log_error(NotieRecordingLog(), "%{public}@", message ?: @"");
}

static NSString *NotieRecordingErrorDescription(NSError *error) {
    if (!error) return @"No NSError was supplied.";
    NSString *reason = error.localizedFailureReason.length > 0 ? [NSString stringWithFormat:@" — %@", error.localizedFailureReason] : @"";
    return [NSString stringWithFormat:@"%@ (%@ / %ld)%@", error.localizedDescription ?: @"Unknown error", error.domain ?: @"unknown domain", (long)error.code, reason];
}

@interface SystemAudioRecorder : NSObject
@property (nonatomic, readonly) BOOL recording;
@property (nonatomic, readonly) NSDate *firstBufferDate;
- (BOOL)startWritingToURL:(NSURL *)url error:(NSError **)outError;
- (void)stop;
@end

@implementation SystemAudioRecorder {
    AudioObjectID _tapID;
    AudioObjectID _aggregateID;
    AudioDeviceIOProcID _ioProcID;
    AVAudioFile *_file;
    dispatch_queue_t _queue;
    NSDate *_firstBufferDate;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _tapID = kAudioObjectUnknown;
        _aggregateID = kAudioObjectUnknown;
        _queue = dispatch_queue_create("local.notie.system-audio-tap", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (BOOL)startWritingToURL:(NSURL *)url error:(NSError **)outError {
    if (_recording) return YES;
    CATapDescription *description = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
    description.name = @"Notie system audio tap";
    description.privateTap = YES;
    description.muteBehavior = CATapUnmuted;

    OSStatus status = AudioHardwareCreateProcessTap(description, &_tapID);
    if (status != noErr) {
        if (outError) *outError = [self errorWithCode:status message:[NSString stringWithFormat:@"Could not create system audio tap (OSStatus %d). Allow Notie under Screen & System Audio Recording.", (int)status]];
        NotieLogRecordingError([NSString stringWithFormat:@"Core Audio process tap creation failed: %d", (int)status]);
        return NO;
    }

    AVAudioFormat *format = [self tapFormatWithError:outError];
    if (!format) { [self cleanup]; return NO; }
    NSDictionary *aggregateDescription = @{
        @kAudioAggregateDeviceNameKey: @"Notie system audio",
        @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceIsStackedKey: @NO,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceSubDeviceListKey: @[],
        @kAudioAggregateDeviceTapListKey: @[@{
            @kAudioSubTapUIDKey: description.UUID.UUIDString,
            @kAudioSubTapDriftCompensationKey: @YES
        }]
    };
    status = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggregateDescription, &_aggregateID);
    if (status != noErr) {
        if (outError) *outError = [self errorWithCode:status message:[NSString stringWithFormat:@"Could not create system audio aggregate device (OSStatus %d).", (int)status]];
        NotieLogRecordingError([NSString stringWithFormat:@"Core Audio aggregate device creation failed: %d", (int)status]);
        [self cleanup];
        return NO;
    }

    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @(format.sampleRate),
        AVNumberOfChannelsKey: @(format.channelCount),
        AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO
    };
    NSError *fileError = nil;
    _file = [[AVAudioFile alloc] initForWriting:url settings:settings commonFormat:format.commonFormat interleaved:format.isInterleaved error:&fileError];
    if (!_file) {
        if (outError) *outError = fileError;
        NotieLogRecordingError([NSString stringWithFormat:@"System audio file creation failed: %@", fileError.localizedDescription ?: @"unknown error"]);
        [self cleanup];
        return NO;
    }

    __weak SystemAudioRecorder *weakSelf = self;
    status = AudioDeviceCreateIOProcIDWithBlock(&_ioProcID, _aggregateID, _queue, ^(const AudioTimeStamp *now, const AudioBufferList *inputData, const AudioTimeStamp *inputTime, AudioBufferList *outputData, const AudioTimeStamp *outputTime) {
        SystemAudioRecorder *strongSelf = weakSelf;
        if (!strongSelf || !strongSelf->_file || !inputData) return;
        if (!strongSelf->_firstBufferDate) strongSelf->_firstBufferDate = NSDate.date;
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format bufferListNoCopy:(AudioBufferList *)inputData deallocator:nil];
        if (!buffer) return;
        NSError *writeError = nil;
        [strongSelf->_file writeFromBuffer:buffer error:&writeError];
        if (writeError) NotieLogRecordingError([NSString stringWithFormat:@"System audio write failed: %@", writeError.localizedDescription ?: @"unknown error"]);
    });
    if (status != noErr) {
        if (outError) *outError = [self errorWithCode:status message:[NSString stringWithFormat:@"Could not create system audio IO proc (OSStatus %d).", (int)status]];
        NotieLogRecordingError([NSString stringWithFormat:@"Core Audio IO proc creation failed: %d", (int)status]);
        [self cleanup];
        return NO;
    }
    status = AudioDeviceStart(_aggregateID, _ioProcID);
    if (status != noErr) {
        if (outError) *outError = [self errorWithCode:status message:[NSString stringWithFormat:@"Could not start system audio device (OSStatus %d).", (int)status]];
        NotieLogRecordingError([NSString stringWithFormat:@"Core Audio device start failed: %d", (int)status]);
        [self cleanup];
        return NO;
    }
    _recording = YES;
    NotieLogRecordingMessage([NSString stringWithFormat:@"Core Audio system tap started with format %@.", format]);
    return YES;
}

- (AVAudioFormat *)tapFormatWithError:(NSError **)outError {
    AudioObjectPropertyAddress address = {kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioStreamBasicDescription asbd = {0};
    UInt32 size = sizeof(asbd);
    OSStatus status = AudioObjectGetPropertyData(_tapID, &address, 0, NULL, &size, &asbd);
    AVAudioFormat *format = status == noErr ? [[AVAudioFormat alloc] initWithStreamDescription:&asbd] : nil;
    if (!format && outError) *outError = [self errorWithCode:status message:[NSString stringWithFormat:@"Could not read system audio format (OSStatus %d).", (int)status]];
    if (!format) NotieLogRecordingError([NSString stringWithFormat:@"Core Audio tap format read failed: %d", (int)status]);
    return format;
}

- (NSError *)errorWithCode:(OSStatus)code message:(NSString *)message {
    return [NSError errorWithDomain:@"Notie.CoreAudio" code:code userInfo:@{NSLocalizedDescriptionKey: message ?: @"Core Audio recording failed."}];
}

- (void)stop {
    if (!_recording && _tapID == kAudioObjectUnknown) return;
    _recording = NO;
    if (_ioProcID && _aggregateID != kAudioObjectUnknown) AudioDeviceStop(_aggregateID, _ioProcID);
    [self cleanup];
    NotieLogRecordingMessage(@"Core Audio system tap stopped and cleaned up.");
}

- (void)cleanup {
    if (_ioProcID && _aggregateID != kAudioObjectUnknown) AudioDeviceDestroyIOProcID(_aggregateID, _ioProcID);
    _ioProcID = NULL;
    if (_aggregateID != kAudioObjectUnknown) AudioHardwareDestroyAggregateDevice(_aggregateID);
    _aggregateID = kAudioObjectUnknown;
    if (_tapID != kAudioObjectUnknown) AudioHardwareDestroyProcessTap(_tapID);
    _tapID = kAudioObjectUnknown;
    _file = nil;
}
@end

@interface ScreenMovieRecorder : NSObject <SCStreamOutput, SCStreamDelegate>
@property (nonatomic, readonly) BOOL recording;
@property (nonatomic, readonly) NSDate *firstVideoDate;
@property (nonatomic, copy) void (^failureHandler)(NSError *error);
- (BOOL)startWithDisplay:(SCDisplay *)display outputURL:(NSURL *)outputURL error:(NSError **)outError;
- (void)stopWithCompletion:(void (^)(NSError *error))completion;
@end

@implementation ScreenMovieRecorder {
    SCStream *_stream;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_videoInput;
    AVAssetWriterInput *_audioInput;
    dispatch_queue_t _queue;
    NSDate *_firstVideoDate;
    BOOL _sessionStarted;
    BOOL _stopping;
    BOOL _reportedFailure;
}

- (instancetype)init {
    self = [super init];
    if (self) _queue = dispatch_queue_create("local.notie.screen-movie", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (BOOL)startWithDisplay:(SCDisplay *)display outputURL:(NSURL *)outputURL error:(NSError **)outError {
    NSError *error = nil;
    _writer = [[AVAssetWriter alloc] initWithURL:outputURL fileType:AVFileTypeQuickTimeMovie error:&error];
    if (!_writer) { if (outError) *outError = error; return NO; }
    size_t width = CGDisplayPixelsWide(display.displayID);
    size_t height = CGDisplayPixelsHigh(display.displayID);
    NSDictionary *videoSettings = @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(width), AVVideoHeightKey: @(height), AVVideoCompressionPropertiesKey: @{AVVideoAverageBitRateKey: @(MIN(24000000, MAX(4000000, width * height * 4)))}};
    _videoInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
    _videoInput.expectsMediaDataInRealTime = YES;
    _audioInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @48000, AVNumberOfChannelsKey: @2}];
    _audioInput.expectsMediaDataInRealTime = YES;
    if (![_writer canAddInput:_videoInput] || ![_writer canAddInput:_audioInput]) {
        if (outError) *outError = [NSError errorWithDomain:@"Notie.ScreenRecording" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not configure the screen movie writer."}];
        return NO;
    }
    [_writer addInput:_videoInput];
    [_writer addInput:_audioInput];
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    filter.includeMenuBar = YES;
    SCStreamConfiguration *configuration = [SCStreamConfiguration new];
    configuration.width = width;
    configuration.height = height;
    configuration.pixelFormat = kCVPixelFormatType_32BGRA;
    configuration.minimumFrameInterval = CMTimeMake(1, 60);
    configuration.queueDepth = 6;
    configuration.showsCursor = YES;
    configuration.capturesAudio = YES;
    configuration.sampleRate = 48000;
    configuration.channelCount = 2;
    configuration.excludesCurrentProcessAudio = YES;
    _stream = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:self];
    if (![_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_queue error:&error] || ![_stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:_queue error:&error]) {
        if (outError) *outError = error;
        _stream = nil;
        return NO;
    }
    [_stream startCaptureWithCompletionHandler:^(NSError *captureError) {
        if (captureError) [self reportFailure:captureError];
        else { self->_recording = YES; NotieLogRecordingMessage(@"ScreenCaptureKit stream started successfully."); }
    }];
    return YES;
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
    if (_stopping || !CMSampleBufferDataIsReady(sampleBuffer)) return;
    if (type == SCStreamOutputTypeScreen) {
        CFArrayRef attachmentArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
        NSDictionary *attachments = attachmentArray && CFArrayGetCount(attachmentArray) > 0 ? (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachmentArray, 0) : nil;
        NSNumber *frameStatus = attachments[SCStreamFrameInfoStatus];
        if (!frameStatus || frameStatus.integerValue != SCFrameStatusComplete) return;
        if (!_sessionStarted) {
            if (![_writer startWriting]) { [self reportFailure:_writer.error]; return; }
            [_writer startSessionAtSourceTime:CMSampleBufferGetPresentationTimeStamp(sampleBuffer)];
            _sessionStarted = YES;
            _firstVideoDate = NSDate.date;
        }
        if (_videoInput.readyForMoreMediaData && ![_videoInput appendSampleBuffer:sampleBuffer]) [self reportFailure:_writer.error];
    } else if (type == SCStreamOutputTypeAudio && _sessionStarted) {
        if (_audioInput.readyForMoreMediaData && ![_audioInput appendSampleBuffer:sampleBuffer]) [self reportFailure:_writer.error];
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    if (!_stopping) [self reportFailure:error ?: [NSError errorWithDomain:@"Notie.ScreenRecording" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Screen capture stopped unexpectedly."}]];
}

- (void)reportFailure:(NSError *)error {
    if (_reportedFailure) return;
    _reportedFailure = YES;
    NSError *resolved = error ?: [NSError errorWithDomain:@"Notie.ScreenRecording" code:3 userInfo:@{NSLocalizedDescriptionKey: @"Screen recording failed."}];
    NotieLogRecordingError([NSString stringWithFormat:@"Screen recording stream failed: %@", resolved.localizedDescription]);
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.failureHandler) self.failureHandler(resolved); });
}

- (void)stopWithCompletion:(void (^)(NSError *error))completion {
    _stopping = YES;
    _recording = NO;
    void (^finishWriter)(void) = ^{
        if (!self->_sessionStarted) { if (completion) completion([NSError errorWithDomain:@"Notie.ScreenRecording" code:4 userInfo:@{NSLocalizedDescriptionKey: @"No video frames were captured."}]); return; }
        [self->_videoInput markAsFinished];
        [self->_audioInput markAsFinished];
        [self->_writer finishWritingWithCompletionHandler:^{ if (completion) completion(self->_writer.error); }];
    };
    if (_stream) [_stream stopCaptureWithCompletionHandler:^(NSError *error) { finishWriter(); }];
    else finishWriter();
}
@end

static NSSet<NSString *> *NotieImageFileExtensions(void) {
    static NSSet<NSString *> *extensions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        extensions = [NSSet setWithArray:@[@"png", @"jpg", @"jpeg", @"gif", @"heic", @"tif", @"tiff", @"bmp", @"webp"]];
    });
    return extensions;
}

static NSArray<NSPasteboardType> *NotiePasteboardImageTypes(void) {
    static NSArray<NSPasteboardType> *types;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSPasteboardType> *imageTypes = [NSMutableArray arrayWithArray:NSImage.imageTypes];
        [imageTypes addObjectsFromArray:@[NSPasteboardTypePNG, NSPasteboardTypeTIFF, @"public.jpeg", @"public.heic", @"public.webp", @"com.compuserve.gif"]];
        types = [imageTypes copy];
    });
    return types;
}

@interface CaptureTextView : NSTextView
@property (nonatomic, copy) void (^commandReturnHandler)(void);
@property (nonatomic, copy) void (^escapeHandler)(void);
@property (nonatomic, copy) void (^chooseMarkdownFileHandler)(void);
@property (nonatomic, copy) BOOL (^pasteboardImageHandler)(NSPasteboard *pasteboard);
- (void)resetCaptureStyle;
- (void)resetCaptureTypingAttributes;
@end

@implementation CaptureTextView
- (void)resetCaptureTypingAttributes {
    self.typingAttributes = @{
        NSFontAttributeName: [NSFont systemFontOfSize:22 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: NSColor.labelColor
    };
}

- (void)resetCaptureStyle {
    // Rich text is needed for image attachments, but note text has one fixed style.
    self.font = [NSFont systemFontOfSize:22 weight:NSFontWeightRegular];
    self.textColor = NSColor.labelColor;
    [self resetCaptureTypingAttributes];
}

- (void)keyDown:(NSEvent *)event {
    BOOL commandDown = (event.modifierFlags & NSEventModifierFlagCommand) != 0;
    BOOL commandOnly = (event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == NSEventModifierFlagCommand;
    NSString *characters = event.charactersIgnoringModifiers.lowercaseString ?: @"";
    if (event.keyCode == 36 && commandDown) {
        if (self.commandReturnHandler) self.commandReturnHandler();
        return;
    }
    if (commandOnly && [characters isEqualToString:@"x"]) {
        [self cut:nil];
        return;
    }
    if (commandOnly && [characters isEqualToString:@"c"]) {
        [self copy:nil];
        return;
    }
    if (commandOnly && [characters isEqualToString:@"a"]) {
        [self selectAll:nil];
        return;
    }
    if (event.keyCode == 9 && commandDown) {
        if (self.pasteboardImageHandler && self.pasteboardImageHandler(NSPasteboard.generalPasteboard)) return;
    }
    if (event.keyCode == 31 && commandDown) {
        if (self.chooseMarkdownFileHandler) self.chooseMarkdownFileHandler();
        return;
    }
    if (event.keyCode == 53) {
        if (self.escapeHandler) self.escapeHandler();
        return;
    }
    [super keyDown:event];
}

- (void)paste:(id)sender {
    if (self.pasteboardImageHandler && self.pasteboardImageHandler(NSPasteboard.generalPasteboard)) return;
    NSString *plainText = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
    if (plainText.length > 0) {
        [self insertText:plainText replacementRange:self.selectedRange];
        return;
    }
    [super pasteAsPlainText:sender];
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    return [self pasteboardLooksLikeImage:sender.draggingPasteboard] ? NSDragOperationCopy : [super draggingEntered:sender];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if (self.pasteboardImageHandler && self.pasteboardImageHandler(sender.draggingPasteboard)) return YES;
    return [super performDragOperation:sender];
}

- (BOOL)pasteboardLooksLikeImage:(NSPasteboard *)pasteboard {
    for (NSPasteboardType type in NotiePasteboardImageTypes()) {
        if ([[pasteboard types] containsObject:type]) return YES;
    }
    NSArray<NSURL *> *urls = [pasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    for (NSURL *url in urls) {
        if ([NotieImageFileExtensions() containsObject:url.pathExtension.lowercaseString]) return YES;
    }
    return NO;
}
@end

@interface ClickableTextField : NSTextField
@property (nonatomic, copy) void (^clickHandler)(void);
@end

@implementation ClickableTextField
- (void)mouseDown:(NSEvent *)event {
    if (self.clickHandler) {
        self.clickHandler();
        return;
    }
    [super mouseDown:event];
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.pointingHandCursor];
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSTextViewDelegate>
@property NSStatusItem *statusItem;
@property NSWindow *window;
@property CaptureTextView *textView;
@property NSPopUpButton *destinationPopUp;
@property NSMenuItem *markdownTargetMenuItem;
@property NSMenuItem *openNotesFolderMenuItem;
@property NSMenuItem *recordingsFolderMenuItem;
@property NSMenuItem *openRecordingFolderMenuItem;
@property NSMenuItem *openTranscriptFolderMenuItem;
@property NSView *bottomBar;
@property NSMutableArray<NSDictionary *> *pendingImages;
@property NSMapTable<NSTextAttachment *, NSString *> *attachmentImageIDs;
@property EKEventStore *eventStore;
@property EventHotKeyRef hotKeyRef;
@property EventHotKeyRef drawingHotKeyRef;
@property NotieDrawingCapture *drawingCapture;
@property EventHandlerRef handlerRef;
@property NSMenuItem *recordMenuItem;
@property NSMenuItem *screenRecordMenuItem;
@property NSMenuItem *recordingLogMenuItem;
@property NSMenuItem *transcriptionProgressMenuItem;
@property NSTextField *transcriptionProgressLabel;
@property NSProgressIndicator *transcriptionProgressIndicator;
@property NSMenuItem *transcriptionLogMenuItem;
@property NSMutableArray<NSString *> *transcriptionLogMessages;
@property NSMutableArray<NSString *> *recordingLogMessages;
@property AVAudioEngine *audioEngine;
@property AVAudioMixerNode *microphoneMixer;
@property SystemAudioRecorder *systemAudioRecorder;
@property ScreenMovieRecorder *screenMovieRecorder;
@property AVAudioFile *microphoneFile;
@property NSDate *microphoneFirstBufferDate;
@property NSDate *recordingStartedAt;
@property NSURL *recordingOutputURL;
@property NSURL *recordingFolderURL;
@property NSURL *recordingLogURL;
@property BOOL recording;
@property BOOL screenRecording;
@property dispatch_queue_t recordingQueue;
@property NSMutableSet<NSTask *> *activeTranscriptionTasks;
- (void)showCaptureWindow:(id)sender;
- (void)drawOnScreenshot:(id)sender;
- (void)closeDrawing:(id)sender;
- (void)startTranscriptionForSessionAtURL:(NSURL *)sessionURL;
- (void)startTranscriptionForSessionAtURL:(NSURL *)sessionURL completion:(NotieTranscriptionCompletion)completion;
- (void)chooseAudioFileForTranscription:(id)sender;
- (void)transcribeAudioFileAtURL:(NSURL *)audioURL;
- (void)openRecordingFolder:(id)sender;
- (void)openTranscriptFolder:(id)sender;
- (BOOL)convertAudioAtURL:(NSURL *)inputURL toWAVAtURL:(NSURL *)outputURL duration:(NSTimeInterval *)outDuration error:(NSError **)outError;
- (BOOL)extractAudioFromMediaAtURL:(NSURL *)inputURL toM4AAtURL:(NSURL *)outputURL error:(NSError **)outError;
- (NSArray<NSURL *> *)availableTranscriptURLsForAudioURL:(NSURL *)audioURL;
- (void)showTranscriptionProgressWithMessage:(NSString *)message;
- (void)updateTranscriptionProgressForEvent:(NSString *)event message:(NSString *)message;
- (void)finishTranscriptionProgressSuccessfully:(BOOL)succeeded;
- (void)appendTranscriptionLogMessage:(NSString *)message;
- (void)appendRecordingLogMessage:(NSString *)message;
- (void)toggleScreenRecording:(id)sender;
- (void)startScreenRecording;
- (void)stopScreenRecordingWithError:(NSError *)failure;
@end

static OSStatus HotKeyHandler(EventHandlerCallRef nextHandler, EventRef event, void *userData) {
    AppDelegate *delegate = (__bridge AppDelegate *)userData;
    EventHotKeyID hotKeyID = {0};
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hotKeyID), NULL, &hotKeyID);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (hotKeyID.signature != 'NOTI') return;
        if (hotKeyID.id == 1) [delegate showCaptureWindow:nil];
        if (hotKeyID.id == 3) [delegate drawOnScreenshot:nil];
    });
    return noErr;
}

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    self.pendingImages = [NSMutableArray array];
    self.attachmentImageIDs = [NSMapTable weakToStrongObjectsMapTable];
    self.eventStore = [EKEventStore new];
    self.recordingQueue = dispatch_queue_create("local.notie.recording", DISPATCH_QUEUE_SERIAL);
    self.activeTranscriptionTasks = [NSMutableSet set];
    self.transcriptionLogMessages = [NSMutableArray array];
    self.recordingLogMessages = [NSMutableArray array];
    self.drawingCapture = [NotieDrawingCapture new];
    [self buildMainMenu];
    [self buildStatusItem];
    [self buildWindow];
    [self registerHotKey];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    if (_hotKeyRef) UnregisterEventHotKey(_hotKeyRef);
    if (_drawingHotKeyRef) UnregisterEventHotKey(_drawingHotKeyRef);
    if (_handlerRef) RemoveEventHandler(_handlerRef);
}

- (void)buildMainMenu {
    NSMenu *mainMenu = [NSMenu new];

    NSMenuItem *appMenuItem = [NSMenuItem new];
    [mainMenu addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Notie"];
    appMenuItem.submenu = appMenu;
    [appMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Choose Default Note File…" action:@selector(chooseMarkdownFile:) keyEquivalent:@"o"]];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Quit Notie" action:@selector(quit:) keyEquivalent:@"q"]];

    NSMenuItem *editMenuItem = [NSMenuItem new];
    [mainMenu addItem:editMenuItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    editMenuItem.submenu = editMenu;
    [editMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"]];
    [editMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"]];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"]];
    [editMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"]];
    [editMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"]];
    [editMenu addItem:[[NSMenuItem alloc] initWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"]];

    NSApp.mainMenu = mainMenu;
}

- (void)buildStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *button = self.statusItem.button;
    button.toolTip = @"Notie";
    button.title = @"";
    button.imagePosition = NSImageOnly;

    NSImage *menuBarImage = [NSImage imageNamed:@"MenuBarDuckTemplate"];
    if (!menuBarImage) {
        NSString *menuBarIconPath = [NSBundle.mainBundle pathForResource:@"MenuBarDuckTemplate" ofType:@"png"];
        if (menuBarIconPath.length > 0) {
            menuBarImage = [[NSImage alloc] initWithContentsOfFile:menuBarIconPath];
        }
    }
    if (menuBarImage) {
        menuBarImage.template = YES;
        menuBarImage.size = NSMakeSize(18.0, 18.0);
        button.image = menuBarImage;
    } else {
        button.title = @"✎";
    }

    NSMenu *menu = [NSMenu new];
    self.recordMenuItem = [[NSMenuItem alloc] initWithTitle:@"Record Audio" action:@selector(toggleRecording:) keyEquivalent:@""];
    self.recordMenuItem.target = self;
    [menu addItem:self.recordMenuItem];
    self.screenRecordMenuItem = [[NSMenuItem alloc] initWithTitle:@"Record Screen" action:@selector(toggleScreenRecording:) keyEquivalent:@""];
    self.screenRecordMenuItem.target = self;
    self.screenRecordMenuItem.toolTip = @"Capture the primary display, system audio, and microphone into an MP4 file.";
    [menu addItem:self.screenRecordMenuItem];
    NSMenuItem *transcribeItem = [[NSMenuItem alloc] initWithTitle:@"Transcribe File…" action:@selector(chooseAudioFileForTranscription:) keyEquivalent:@""];
    transcribeItem.target = self;
    [menu addItem:transcribeItem];
    [self buildTranscriptionProgressMenuItem];
    [menu addItem:self.transcriptionProgressMenuItem];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"New Note" action:@selector(showCaptureWindow:) keyEquivalent:@"k"]];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"Save Note" action:@selector(saveNote:) keyEquivalent:@"\r"]];
    NSMenuItem *drawItem = [[NSMenuItem alloc] initWithTitle:@"Draw on Screenshot" action:@selector(drawOnScreenshot:) keyEquivalent:@"d"];
    drawItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption;
    drawItem.target = self;
    [menu addItem:drawItem];
    NSMenuItem *closeDrawingItem = [[NSMenuItem alloc] initWithTitle:@"Close Drawing" action:@selector(closeDrawing:) keyEquivalent:@""];
    closeDrawingItem.target = self;
    [menu addItem:closeDrawingItem];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *foldersItem = [[NSMenuItem alloc] initWithTitle:@"Open Folder" action:nil keyEquivalent:@""];
    NSMenu *foldersMenu = [[NSMenu alloc] initWithTitle:@"Open Folder"];
    foldersItem.submenu = foldersMenu;
    self.openNotesFolderMenuItem = [[NSMenuItem alloc] initWithTitle:@"Notes" action:@selector(openNotesFolder:) keyEquivalent:@""];
    self.openNotesFolderMenuItem.target = self;
    [foldersMenu addItem:self.openNotesFolderMenuItem];
    self.openRecordingFolderMenuItem = [[NSMenuItem alloc] initWithTitle:@"Recordings" action:@selector(openRecordingFolder:) keyEquivalent:@""];
    self.openRecordingFolderMenuItem.target = self;
    [foldersMenu addItem:self.openRecordingFolderMenuItem];
    self.openTranscriptFolderMenuItem = [[NSMenuItem alloc] initWithTitle:@"Transcripts" action:@selector(openTranscriptFolder:) keyEquivalent:@""];
    self.openTranscriptFolderMenuItem.target = self;
    [foldersMenu addItem:self.openTranscriptFolderMenuItem];
    [menu addItem:foldersItem];
    NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Settings" action:nil keyEquivalent:@""];
    NSMenu *settingsMenu = [[NSMenu alloc] initWithTitle:@"Settings"];
    settingsItem.submenu = settingsMenu;
    self.recordingsFolderMenuItem = [[NSMenuItem alloc] initWithTitle:@"Recordings Folder: None" action:@selector(chooseRecordingsFolder:) keyEquivalent:@""];
    self.recordingsFolderMenuItem.target = self;
    [settingsMenu addItem:self.recordingsFolderMenuItem];
    self.markdownTargetMenuItem = [[NSMenuItem alloc] initWithTitle:@"Default Note File: None" action:@selector(chooseMarkdownFile:) keyEquivalent:@"o"];
    self.markdownTargetMenuItem.target = self;
    [settingsMenu addItem:self.markdownTargetMenuItem];
    [settingsMenu addItem:[NSMenuItem separatorItem]];
    [self buildRecordingLogMenuItem];
    [self buildTranscriptionLogMenuItem];
    NSMenuItem *logsItem = [[NSMenuItem alloc] initWithTitle:@"View Logs" action:nil keyEquivalent:@""];
    NSMenu *logsMenu = [[NSMenu alloc] initWithTitle:@"View Logs"];
    logsItem.submenu = logsMenu;
    [logsMenu addItem:self.recordingLogMenuItem];
    [logsMenu addItem:self.transcriptionLogMenuItem];
    [settingsMenu addItem:logsItem];
    [menu addItem:settingsItem];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(quit:) keyEquivalent:@"q"]];
    self.statusItem.menu = menu;

}

- (void)buildTranscriptionProgressMenuItem {
    NSView *progressView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 260, 42)];

    self.transcriptionProgressLabel = [NSTextField labelWithString:@"Preparing transcription…"];
    self.transcriptionProgressLabel.frame = NSMakeRect(10, 21, 240, 17);
    self.transcriptionProgressLabel.font = [NSFont systemFontOfSize:12.0];
    self.transcriptionProgressLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [progressView addSubview:self.transcriptionProgressLabel];

    self.transcriptionProgressIndicator = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(10, 8, 240, 10)];
    self.transcriptionProgressIndicator.style = NSProgressIndicatorStyleBar;
    self.transcriptionProgressIndicator.controlSize = NSControlSizeSmall;
    self.transcriptionProgressIndicator.minValue = 0.0;
    self.transcriptionProgressIndicator.maxValue = 100.0;
    self.transcriptionProgressIndicator.indeterminate = YES;
    [progressView addSubview:self.transcriptionProgressIndicator];

    self.transcriptionProgressMenuItem = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    self.transcriptionProgressMenuItem.view = progressView;
    self.transcriptionProgressMenuItem.hidden = YES;
}

- (void)buildTranscriptionLogMenuItem {
    self.transcriptionLogMenuItem = [[NSMenuItem alloc] initWithTitle:@"Transcription log" action:nil keyEquivalent:@""];
    self.transcriptionLogMenuItem.submenu = [[NSMenu alloc] initWithTitle:@"Transcription log"];
    [self appendTranscriptionLogMessage:@"Waiting for the next transcription."];
}

- (void)buildRecordingLogMenuItem {
    self.recordingLogMenuItem = [[NSMenuItem alloc] initWithTitle:@"Recording log" action:nil keyEquivalent:@""];
    self.recordingLogMenuItem.submenu = [[NSMenu alloc] initWithTitle:@"Recording log"];
    [self appendRecordingLogMessage:@"Waiting for the next recording."];
}

- (void)appendRecordingLogMessage:(NSString *)message {
    if (message.length == 0) return;
    NSString *timestamp = [[NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle] stringByAppendingFormat:@"  %@", message];
    [self.recordingLogMessages addObject:timestamp];
    while (self.recordingLogMessages.count > 16) [self.recordingLogMessages removeObjectAtIndex:0];
    NSMenu *logMenu = self.recordingLogMenuItem.submenu;
    [logMenu removeAllItems];
    for (NSString *entry in self.recordingLogMessages) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:entry action:nil keyEquivalent:@""];
        item.enabled = NO;
        [logMenu addItem:item];
    }
    if (self.recordingLogURL) {
        NSString *fileContents = [[self.recordingLogMessages componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
        [fileContents writeToURL:self.recordingLogURL atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

- (void)appendTranscriptionLogMessage:(NSString *)message {
    if (message.length == 0) return;
    NSString *timestamp = [[NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle] stringByAppendingFormat:@"  %@", message];
    if ([message hasPrefix:@"Downloading transcription model"] && self.transcriptionLogMessages.count > 0 && [self.transcriptionLogMessages.lastObject containsString:@"Downloading transcription model"]) {
        self.transcriptionLogMessages[self.transcriptionLogMessages.count - 1] = timestamp;
    } else {
        [self.transcriptionLogMessages addObject:timestamp];
    }
    while (self.transcriptionLogMessages.count > 8) [self.transcriptionLogMessages removeObjectAtIndex:0];

    NSMenu *logMenu = self.transcriptionLogMenuItem.submenu;
    [logMenu removeAllItems];
    for (NSString *entry in self.transcriptionLogMessages) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:entry action:nil keyEquivalent:@""];
        item.enabled = NO;
        [logMenu addItem:item];
    }
}

- (void)showTranscriptionProgressWithMessage:(NSString *)message {
    self.transcriptionProgressMenuItem.hidden = NO;
    self.transcriptionProgressLabel.stringValue = message;
    self.transcriptionProgressIndicator.indeterminate = YES;
    [self.transcriptionProgressIndicator startAnimation:nil];
    self.statusItem.button.toolTip = [NSString stringWithFormat:@"Transcribing: %@", message];
}

- (void)updateTranscriptionProgressForEvent:(NSString *)event message:(NSString *)message {
    if ([event isEqualToString:@"progress"]) {
        NSInteger percentage = MIN(MAX(message.integerValue, 0), 100);
        self.transcriptionProgressMenuItem.hidden = NO;
        self.transcriptionProgressLabel.stringValue = [NSString stringWithFormat:@"Downloading transcription model — %ld%%", (long)percentage];
        self.transcriptionProgressIndicator.indeterminate = NO;
        self.transcriptionProgressIndicator.doubleValue = percentage;
        [self.transcriptionProgressIndicator stopAnimation:nil];
        self.statusItem.button.toolTip = self.transcriptionProgressLabel.stringValue;
        return;
    }

    [self showTranscriptionProgressWithMessage:message];
}

- (void)finishTranscriptionProgressSuccessfully:(BOOL)succeeded {
    if (self.activeTranscriptionTasks.count != 0) return;
    self.transcriptionProgressMenuItem.hidden = NO;
    [self.transcriptionProgressIndicator stopAnimation:nil];
    self.transcriptionProgressIndicator.indeterminate = NO;
    self.transcriptionProgressIndicator.doubleValue = succeeded ? 100.0 : 0.0;
    self.transcriptionProgressLabel.stringValue = succeeded ? @"Transcript ready" : @"Transcription failed — see transcribe.log";
    self.statusItem.button.toolTip = self.transcriptionProgressLabel.stringValue;
}

- (void)toggleRecording:(id)sender {
    if (self.recording) {
        if (self.screenRecording) [self stopScreenRecordingWithError:nil];
        else [self stopRecording];
    }
    else [self startRecording];
}

- (void)startRecording {
    NotieLogRecordingMessage(@"Record requested from menu bar.");
    NSError *error = nil;
    NSURL *recordingsFolderURL = [self recordingsFolderURLWithError:&error];
    if (!recordingsFolderURL) {
        NotieLogRecordingError([NSString stringWithFormat:@"No recordings folder: %@", error.localizedDescription ?: @"unknown error"]);
        [self showErrorWithTitle:@"Choose a recordings folder first" message:error.localizedDescription ?: @"Select where Notie should save recordings."];
        return;
    }
    NotieLogRecordingMessage([NSString stringWithFormat:@"Recordings folder: %@", recordingsFolderURL.path ?: @"unknown"]);

    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    NotieLogRecordingMessage([NSString stringWithFormat:@"Microphone authorization status: %ld", (long)status]);
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        NotieLogRecordingError(@"Microphone permission is denied or restricted.");
        [self showErrorWithTitle:@"Microphone access is unavailable" message:@"Allow Notie to use the microphone in System Settings > Privacy & Security > Microphone."];
        return;
    }
    void (^continueStarting)(void) = ^{
        dispatch_async(dispatch_get_main_queue(), ^{ [self prepareRecordingWithFolderURL:recordingsFolderURL]; });
    };
    if (status == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            if (granted) continueStarting();
            else dispatch_async(dispatch_get_main_queue(), ^{
                NotieLogRecordingError(@"Microphone permission request was denied.");
                [self showErrorWithTitle:@"Microphone access is required" message:@"Allow Notie to use the microphone to record conversations."];
            });
        }];
    } else {
        continueStarting();
    }
}

- (void)toggleScreenRecording:(id)sender {
    if (self.recording) {
        if (self.screenRecording) [self stopScreenRecordingWithError:nil];
        else [self stopRecording];
    }
    else [self startScreenRecording];
}

- (void)startScreenRecording {
    [self appendRecordingLogMessage:@"Record Screen requested."];
    NSError *error = nil;
    NSURL *recordingsFolderURL = [self recordingsFolderURLWithError:&error];
    if (!recordingsFolderURL) {
        [self appendRecordingLogMessage:[NSString stringWithFormat:@"No recordings folder: %@", NotieRecordingErrorDescription(error)]];
        [self showErrorWithTitle:@"Choose a recordings folder first" message:error.localizedDescription ?: @"Select where Notie should save recordings."];
        return;
    }
    if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) {
        [self appendRecordingLogMessage:@"Screen Recording permission is not granted."];
        [self showErrorWithTitle:@"Screen Recording access is required" message:@"Allow Notie in System Settings > Privacy & Security > Screen Recording, then try again."];
        return;
    }
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        [self appendRecordingLogMessage:@"Microphone permission is not granted."];
        [self showErrorWithTitle:@"Microphone access is unavailable" message:@"Allow Notie to use the microphone in System Settings > Privacy & Security > Microphone."];
        return;
    }
    void (^continueStarting)(void) = ^{ dispatch_async(dispatch_get_main_queue(), ^{ [self prepareScreenRecordingWithFolderURL:recordingsFolderURL]; }); };
    if (status == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            if (granted) continueStarting();
            else dispatch_async(dispatch_get_main_queue(), ^{ [self showErrorWithTitle:@"Microphone access is required" message:@"Allow Notie to use the microphone to record screen recordings."]; });
        }];
    } else {
        continueStarting();
    }
}

- (void)prepareScreenRecordingWithFolderURL:(NSURL *)recordingsFolderURL {
    if (self.recording) return;
    if (![recordingsFolderURL startAccessingSecurityScopedResource]) {
        [self showErrorWithTitle:@"Couldn’t access recordings folder" message:@"Select the recordings folder again and try recording."];
        return;
    }
    NSFileManager *fileManager = NSFileManager.defaultManager;
    NSError *error = nil;
    NSURL *directory = [recordingsFolderURL URLByAppendingPathComponent:@"recordings" isDirectory:YES];
    if (![fileManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:&error]) {
        [recordingsFolderURL stopAccessingSecurityScopedResource];
        [self showErrorWithTitle:@"Couldn’t create recordings folder" message:error.localizedDescription ?: @"Notie could not create the recordings folder."];
        return;
    }
    NSURL *sessionURL = [self uniqueURLInDirectory:directory preferredFilename:[NSString stringWithFormat:@"recording-%@", [self timestampString]] fileManager:fileManager];
    if (![fileManager createDirectoryAtURL:sessionURL withIntermediateDirectories:YES attributes:nil error:&error]) {
        [recordingsFolderURL stopAccessingSecurityScopedResource];
        [self showErrorWithTitle:@"Couldn’t start screen recording" message:error.localizedDescription ?: @"Notie could not create the recording folder."];
        return;
    }

    self.recordingOutputURL = sessionURL;
    self.recordingFolderURL = recordingsFolderURL;
    self.recordingLogURL = [sessionURL URLByAppendingPathComponent:@"recording.log"];
    [self appendRecordingLogMessage:[NSString stringWithFormat:@"Screen recording session: %@", sessionURL.path]];
    self.recordingStartedAt = NSDate.date;
    self.recording = YES;
    self.screenRecording = YES;
    self.recordMenuItem.enabled = NO;
    self.screenRecordMenuItem.enabled = NO;
    self.statusItem.button.toolTip = @"Starting screen recording…";

    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *contentError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (contentError || !content) {
                [self appendRecordingLogMessage:[NSString stringWithFormat:@"SCShareableContent failed: %@", NotieRecordingErrorDescription(contentError)]];
                [self failToStartScreenRecording:contentError ?: [NSError errorWithDomain:@"Notie.ScreenRecording" code:10 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not access the primary display."}]];
                return;
            }
            CGDirectDisplayID mainDisplayID = CGMainDisplayID();
            SCDisplay *primaryDisplay = nil;
            for (SCDisplay *display in content.displays) if (display.displayID == mainDisplayID) { primaryDisplay = display; break; }
            if (!primaryDisplay) {
                [self appendRecordingLogMessage:@"Primary display was not present in SCShareableContent."];
                [self failToStartScreenRecording:[NSError errorWithDomain:@"Notie.ScreenRecording" code:11 userInfo:@{NSLocalizedDescriptionKey: @"The primary display is not available for capture."}]];
                return;
            }
            NSURL *temporaryMovieURL = [self.recordingOutputURL URLByAppendingPathComponent:@"screen-temp.mov"];
            self.screenMovieRecorder = [ScreenMovieRecorder new];
            __weak AppDelegate *weakSelf = self;
            self.screenMovieRecorder.failureHandler = ^(NSError *streamError) {
                AppDelegate *strongSelf = weakSelf;
                if (strongSelf && strongSelf.screenRecording) [strongSelf stopScreenRecordingWithError:streamError];
            };
            NSError *startError = nil;
            if (![self.screenMovieRecorder startWithDisplay:primaryDisplay outputURL:temporaryMovieURL error:&startError]) {
                [self appendRecordingLogMessage:[NSString stringWithFormat:@"ScreenCaptureKit setup failed: %@", NotieRecordingErrorDescription(startError)]];
                [self failToStartScreenRecording:startError];
                return;
            }
            [self appendRecordingLogMessage:[NSString stringWithFormat:@"ScreenCaptureKit configured for %@ × %@; temporary movie: %@", @(CGDisplayPixelsWide(primaryDisplay.displayID)), @(CGDisplayPixelsHigh(primaryDisplay.displayID)), temporaryMovieURL.lastPathComponent]];

            self.audioEngine = [AVAudioEngine new];
            AVAudioInputNode *inputNode = self.audioEngine.inputNode;
            AVAudioFormat *inputFormat = [inputNode outputFormatForBus:0];
            NSURL *microphoneURL = [self.recordingOutputURL URLByAppendingPathComponent:@"mic-temp.wav"];
            NSDictionary *micSettings = @{AVFormatIDKey: @(kAudioFormatLinearPCM), AVSampleRateKey: @(inputFormat.sampleRate), AVNumberOfChannelsKey: @(inputFormat.channelCount), AVLinearPCMBitDepthKey: @32, AVLinearPCMIsFloatKey: @YES, AVLinearPCMIsBigEndianKey: @NO, AVLinearPCMIsNonInterleaved: @NO};
            self.microphoneFirstBufferDate = nil;
            self.microphoneFile = [[AVAudioFile alloc] initForWriting:microphoneURL settings:micSettings error:&startError];
            if (!self.microphoneFile) { [self appendRecordingLogMessage:[NSString stringWithFormat:@"Microphone file setup failed: %@", NotieRecordingErrorDescription(startError)]]; [self failToStartScreenRecording:startError]; return; }
            [inputNode installTapOnBus:0 bufferSize:4096 format:inputFormat block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
                if (!self.microphoneFirstBufferDate) self.microphoneFirstBufferDate = NSDate.date;
                NSError *writeError = nil;
                [self.microphoneFile writeFromBuffer:buffer error:&writeError];
                if (writeError) NotieLogRecordingError([NSString stringWithFormat:@"Screen recording microphone write failed: %@", writeError.localizedDescription]);
            }];
            if (![self.audioEngine startAndReturnError:&startError]) {
                [inputNode removeTapOnBus:0];
                [self appendRecordingLogMessage:[NSString stringWithFormat:@"Microphone engine failed: %@", NotieRecordingErrorDescription(startError)]];
                [self failToStartScreenRecording:startError];
                return;
            }
            self.screenRecordMenuItem.title = @"Stop Screen Recording";
            self.screenRecordMenuItem.enabled = YES;
            self.statusItem.button.toolTip = @"Recording screen and audio…";
            [self appendRecordingLogMessage:@"Microphone engine started; waiting for ScreenCaptureKit video frames."];
            NotieLogRecordingMessage(@"Primary-display screen recording started successfully.");
        });
    }];
}

- (void)failToStartScreenRecording:(NSError *)error {
    NSURL *sessionURL = self.recordingOutputURL;
    NSURL *folderURL = self.recordingFolderURL;
    [self.audioEngine stop];
    [self.audioEngine.inputNode removeTapOnBus:0];
    self.audioEngine = nil;
    self.microphoneFile = nil;
    ScreenMovieRecorder *movieRecorder = self.screenMovieRecorder;
    self.screenMovieRecorder = nil;
    [movieRecorder stopWithCompletion:^(NSError *stopError) {}];
    self.recording = NO;
    self.screenRecording = NO;
    [self appendRecordingLogMessage:[NSString stringWithFormat:@"Screen recording start failed: %@", NotieRecordingErrorDescription(error)]];
    self.recordingOutputURL = nil;
    self.recordingFolderURL = nil;
    self.recordMenuItem.enabled = YES;
    self.screenRecordMenuItem.enabled = YES;
    self.screenRecordMenuItem.title = @"Record Screen";
    [NSFileManager.defaultManager removeItemAtURL:sessionURL error:nil];
    [folderURL stopAccessingSecurityScopedResource];
    self.recordingLogURL = nil;
    NotieLogRecordingError([NSString stringWithFormat:@"Could not start screen recording: %@", error.localizedDescription ?: @"unknown error"]);
    [self showErrorWithTitle:@"Couldn’t start screen recording" message:error.localizedDescription ?: @"Check Screen Recording and Microphone permission, then try again."];
}

- (void)prepareRecordingWithFolderURL:(NSURL *)recordingsFolderURL {
    if (self.recording) return;
    NotieLogRecordingMessage(@"Preparing recording output and audio engine.");
    if (![recordingsFolderURL startAccessingSecurityScopedResource]) {
        NotieLogRecordingError([NSString stringWithFormat:@"Could not access recordings folder: %@", recordingsFolderURL.path ?: @"unknown"]);
        [self showErrorWithTitle:@"Couldn’t access recordings folder" message:@"Select the recordings folder again and try recording."];
        return;
    }
    self.recordingFolderURL = recordingsFolderURL;

    NSFileManager *fileManager = NSFileManager.defaultManager;
    NSURL *directory = [recordingsFolderURL URLByAppendingPathComponent:@"recordings" isDirectory:YES];
    NSError *error = nil;
    if (![fileManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:&error]) {
        NotieLogRecordingError([NSString stringWithFormat:@"Could not create recordings directory %@: %@", directory.path ?: @"unknown", error.localizedDescription ?: @"unknown error"]);
        [recordingsFolderURL stopAccessingSecurityScopedResource];
        self.recordingFolderURL = nil;
        [self showErrorWithTitle:@"Couldn’t create recordings folder" message:error.localizedDescription ?: @"Notie could not create the recordings folder."];
        return;
    }

    NSString *sessionName = [NSString stringWithFormat:@"recording-%@", [self timestampString]];
    NSURL *sessionDirectory = [self uniqueURLInDirectory:directory preferredFilename:sessionName fileManager:fileManager];
    if (![fileManager createDirectoryAtURL:sessionDirectory withIntermediateDirectories:YES attributes:nil error:&error]) {
        NotieLogRecordingError([NSString stringWithFormat:@"Could not create recording session directory: %@", error.localizedDescription ?: @"unknown error"]);
        [recordingsFolderURL stopAccessingSecurityScopedResource];
        self.recordingFolderURL = nil;
        [self showErrorWithTitle:@"Couldn’t start recording" message:error.localizedDescription ?: @"Notie could not create the recording folder."];
        return;
    }
    NSURL *systemURL = [sessionDirectory URLByAppendingPathComponent:@"system.wav"];
    NSURL *microphoneURL = [sessionDirectory URLByAppendingPathComponent:@"mic.wav"];
    NotieLogRecordingMessage([NSString stringWithFormat:@"Recording session directory: %@", sessionDirectory.path ?: @"unknown"]);

    self.systemAudioRecorder = [SystemAudioRecorder new];
    if (![self.systemAudioRecorder startWritingToURL:systemURL error:&error]) {
        [fileManager removeItemAtURL:sessionDirectory error:nil];
        [recordingsFolderURL stopAccessingSecurityScopedResource];
        self.recordingFolderURL = nil;
        [self showErrorWithTitle:@"Couldn’t start system audio recording" message:error.localizedDescription ?: @"Allow Notie under Screen & System Audio Recording and try again."];
        return;
    }

    self.audioEngine = [AVAudioEngine new];
    AVAudioInputNode *inputNode = self.audioEngine.inputNode;
    AVAudioFormat *inputFormat = [inputNode outputFormatForBus:0];
    NSDictionary *micSettings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @(inputFormat.sampleRate),
        AVNumberOfChannelsKey: @(inputFormat.channelCount),
        AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO
    };
    self.microphoneFile = [[AVAudioFile alloc] initForWriting:microphoneURL settings:micSettings error:&error];
    if (!self.microphoneFile) {
        [self.systemAudioRecorder stop];
        [fileManager removeItemAtURL:sessionDirectory error:nil];
        [recordingsFolderURL stopAccessingSecurityScopedResource];
        self.recordingFolderURL = nil;
        [self showErrorWithTitle:@"Couldn’t start microphone recording" message:error.localizedDescription ?: @"Notie could not create the microphone audio file."];
        return;
    }
    [inputNode installTapOnBus:0 bufferSize:4096 format:inputFormat block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        if (!self.microphoneFirstBufferDate) self.microphoneFirstBufferDate = NSDate.date;
        NSError *writeError = nil;
        [self.microphoneFile writeFromBuffer:buffer error:&writeError];
        if (writeError) NotieLogRecordingError([NSString stringWithFormat:@"Microphone audio write failed: %@", writeError.localizedDescription ?: @"unknown error"]);
    }];
    NSError *engineError = nil;
    if (![self.audioEngine startAndReturnError:&engineError]) {
        NotieLogRecordingError([NSString stringWithFormat:@"Microphone audio engine failed to start: %@", engineError.localizedDescription ?: @"unknown error"]);
        [inputNode removeTapOnBus:0];
        [self.systemAudioRecorder stop];
        self.microphoneFile = nil;
        self.audioEngine = nil;
        [fileManager removeItemAtURL:sessionDirectory error:nil];
        [recordingsFolderURL stopAccessingSecurityScopedResource];
        self.recordingFolderURL = nil;
        [self showErrorWithTitle:@"Couldn’t start microphone recording" message:engineError.localizedDescription ?: @"Notie could not start the microphone."];
        return;
    }

    self.recordingOutputURL = sessionDirectory;
    self.microphoneFirstBufferDate = nil;
    self.recordingStartedAt = NSDate.date;
    self.recording = YES;
    self.recordMenuItem.title = @"Stop Recording";
    self.screenRecordMenuItem.enabled = NO;
    self.statusItem.button.toolTip = @"Recording audio…";
    NotieLogRecordingMessage(@"Microphone and Core Audio system recording started successfully.");
}

- (AVAudioPCMBuffer *)convertedBufferFromFile:(AVAudioFile *)file toFormat:(AVAudioFormat *)targetFormat error:(NSError **)outError {
    AVAudioFormat *sourceFormat = file.processingFormat;
    AVAudioFrameCount sourceFrames = (AVAudioFrameCount)file.length;
    AVAudioPCMBuffer *sourceBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:sourceFormat frameCapacity:sourceFrames];
    if (!sourceBuffer || ![file readIntoBuffer:sourceBuffer error:outError]) return nil;
    AVAudioFrameCount targetCapacity = (AVAudioFrameCount)ceil((double)sourceFrames * targetFormat.sampleRate / sourceFormat.sampleRate) + 1;
    AVAudioPCMBuffer *targetBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:targetFormat frameCapacity:targetCapacity];
    AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:sourceFormat toFormat:targetFormat];
    if (!converter) {
        if (outError) *outError = [NSError errorWithDomain:@"Notie" code:31 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not convert one recording track to the merged audio format."}];
        return nil;
    }
    __block BOOL supplied = NO;
    NSError *conversionError = nil;
    AVAudioConverterOutputStatus status = [converter convertToBuffer:targetBuffer error:&conversionError withInputFromBlock:^AVAudioBuffer * _Nullable(AVAudioPacketCount inNumberOfPackets, AVAudioConverterInputStatus *outStatus) {
        if (supplied) {
            *outStatus = AVAudioConverterInputStatus_EndOfStream;
            return nil;
        }
        supplied = YES;
        *outStatus = AVAudioConverterInputStatus_HaveData;
        return sourceBuffer;
    }];
    if (status == AVAudioConverterOutputStatus_Error || conversionError) {
        if (outError) *outError = conversionError ?: [NSError errorWithDomain:@"Notie" code:32 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not convert one recording track."}];
        return nil;
    }
    return targetBuffer;
}

- (BOOL)createMergedRecordingAtURL:(NSURL *)mergedURL microphoneURL:(NSURL *)microphoneURL systemURL:(NSURL *)systemURL microphoneStart:(NSDate *)microphoneStart systemStart:(NSDate *)systemStart error:(NSError **)outError {
    NSError *error = nil;
    AVAudioFile *microphoneFile = [[AVAudioFile alloc] initForReading:microphoneURL error:&error];
    if (!microphoneFile) { if (outError) *outError = error; return NO; }
    AVAudioFile *systemFile = [[AVAudioFile alloc] initForReading:systemURL error:&error];
    if (!systemFile) { if (outError) *outError = error; return NO; }
    double sampleRate = MAX(microphoneFile.processingFormat.sampleRate, systemFile.processingFormat.sampleRate);
    AVAudioFormat *mixFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sampleRate channels:2];
    AVAudioPCMBuffer *microphoneBuffer = [self convertedBufferFromFile:microphoneFile toFormat:mixFormat error:&error];
    if (!microphoneBuffer) { if (outError) *outError = error; return NO; }
    AVAudioPCMBuffer *systemBuffer = [self convertedBufferFromFile:systemFile toFormat:mixFormat error:&error];
    if (!systemBuffer) { if (outError) *outError = error; return NO; }

    NSDate *earliest = [microphoneStart earlierDate:systemStart] ?: NSDate.date;
    AVAudioFramePosition microphoneOffset = (AVAudioFramePosition)MAX(0, round([microphoneStart timeIntervalSinceDate:earliest] * sampleRate));
    AVAudioFramePosition systemOffset = (AVAudioFramePosition)MAX(0, round([systemStart timeIntervalSinceDate:earliest] * sampleRate));
    AVAudioFramePosition totalFrames = MAX(microphoneOffset + microphoneBuffer.frameLength, systemOffset + systemBuffer.frameLength);
    AVAudioPCMBuffer *mergedBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:mixFormat frameCapacity:(AVAudioFrameCount)totalFrames];
    mergedBuffer.frameLength = (AVAudioFrameCount)totalFrames;
    for (NSUInteger channel = 0; channel < 2; channel++) {
        memset(mergedBuffer.floatChannelData[channel], 0, (size_t)totalFrames * sizeof(float));
    }
    AVAudioFrameCount microphoneChannels = microphoneBuffer.format.channelCount;
    AVAudioFrameCount systemChannels = systemBuffer.format.channelCount;
    for (AVAudioFramePosition frame = 0; frame < microphoneBuffer.frameLength; frame++) {
        AVAudioFramePosition destination = microphoneOffset + frame;
        for (NSUInteger channel = 0; channel < 2; channel++) {
            NSUInteger sourceChannel = MIN(channel, microphoneChannels - 1);
            mergedBuffer.floatChannelData[channel][destination] += microphoneBuffer.floatChannelData[sourceChannel][frame];
        }
    }
    for (AVAudioFramePosition frame = 0; frame < systemBuffer.frameLength; frame++) {
        AVAudioFramePosition destination = systemOffset + frame;
        for (NSUInteger channel = 0; channel < 2; channel++) {
            NSUInteger sourceChannel = MIN(channel, systemChannels - 1);
            mergedBuffer.floatChannelData[channel][destination] += systemBuffer.floatChannelData[sourceChannel][frame];
        }
    }

    NSDictionary *settings = @{AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(sampleRate), AVNumberOfChannelsKey: @2};
    AVAudioFile *outputFile = [[AVAudioFile alloc] initForWriting:mergedURL settings:settings commonFormat:mixFormat.commonFormat interleaved:mixFormat.isInterleaved error:&error];
    if (!outputFile || ![outputFile writeFromBuffer:mergedBuffer error:&error]) {
        if (outError) *outError = error ?: [NSError errorWithDomain:@"Notie" code:33 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not write the merged audio file."}];
        return NO;
    }
    return YES;
}

- (void)stopRecording {
    [self stopRecordingWithError:nil];
}

- (void)stopRecordingWithError:(NSError *)failure {
    if (!self.recording && !self.systemAudioRecorder) return;
    NSURL *outputURL = self.recordingOutputURL;
    NSURL *recordingsFolderURL = self.recordingFolderURL;
    NSURL *microphoneURL = [outputURL URLByAppendingPathComponent:@"mic.wav"];
    NSURL *systemURL = [outputURL URLByAppendingPathComponent:@"system.wav"];
    NSDate *microphoneStart = self.microphoneFirstBufferDate ?: self.recordingStartedAt ?: NSDate.date;
    NSDate *systemStart = self.systemAudioRecorder.firstBufferDate ?: self.recordingStartedAt ?: NSDate.date;
    NSDate *recordingStart = self.recordingStartedAt ?: [microphoneStart earlierDate:systemStart];
    self.recording = NO;
    if (failure) NotieLogRecordingError([NSString stringWithFormat:@"Stopping recording because of error: %@", failure.localizedDescription ?: @"unknown error"]);
    else NotieLogRecordingMessage(@"Stopping microphone and Core Audio system recording normally.");
    self.recordMenuItem.title = @"Record Audio";
    self.screenRecordMenuItem.enabled = YES;
    [self.systemAudioRecorder stop];
    self.systemAudioRecorder = nil;
    [self.audioEngine stop];
    [self.audioEngine.inputNode removeTapOnBus:0];
    self.audioEngine = nil;
    self.microphoneFile = nil;
    NSError *mergeError = nil;
    NSURL *mergedURL = [outputURL URLByAppendingPathComponent:@"merged.m4a"];
    BOOL merged = !failure && [self createMergedRecordingAtURL:mergedURL microphoneURL:microphoneURL systemURL:systemURL microphoneStart:microphoneStart systemStart:systemStart error:&mergeError];
    if (merged) {
        NotieLogRecordingMessage([NSString stringWithFormat:@"Merged transcription file saved successfully: %@", mergedURL.path ?: @"unknown"]);
        [self appendTranscriptionLogMessage:@"Audio files prepared."];
    } else if (!failure) {
        NotieLogRecordingError([NSString stringWithFormat:@"Could not create merged transcription file: %@", mergeError.localizedDescription ?: @"unknown error"]);
        [self appendTranscriptionLogMessage:[NSString stringWithFormat:@"Audio merge failed: %@", mergeError.localizedDescription ?: @"unknown error"]];
    }
    self.recordingOutputURL = nil;
    self.recordingFolderURL = nil;
    self.recordingStartedAt = nil;
    [recordingsFolderURL stopAccessingSecurityScopedResource];
    if (failure) {
        [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
        [self appendTranscriptionLogMessage:@"Recording stopped because of an audio error."];
        [self finishTranscriptionProgressSuccessfully:NO];
        [self showErrorWithTitle:@"Recording stopped" message:failure.localizedDescription ?: @"Notie could not capture system audio. Check Screen & System Audio Recording permission in System Settings."];
        return;
    }
    NotieLogRecordingMessage([NSString stringWithFormat:@"Recording saved successfully: %@", outputURL.path ?: @"unknown"]);
    [NSUserDefaults.standardUserDefaults setObject:outputURL.path forKey:LastRecordingFolderPathKey];
    [self updateTargetControls];
    NSUserNotification *notification = [NSUserNotification new];
    notification.title = @"Recording saved";
    notification.informativeText = merged ? [NSString stringWithFormat:@"Merged audio: %@", mergedURL.path ?: @"ready"] : (outputURL.path ?: @"The audio files are ready.");
    [[NSUserNotificationCenter defaultUserNotificationCenter] deliverNotification:notification];

    NSError *metadataError = nil;
    if (![self writeSessionMetadataAtURL:outputURL recordingStart:recordingStart microphoneStart:microphoneStart systemStart:systemStart endedAt:NSDate.date error:&metadataError]) {
        NotieLogRecordingError([NSString stringWithFormat:@"Could not write recording metadata: %@", metadataError.localizedDescription ?: @"unknown error"]);
    }
}

- (void)stopScreenRecordingWithError:(NSError *)failure {
    if (!self.screenRecording) return;
    [self appendRecordingLogMessage:failure ? [NSString stringWithFormat:@"Stopping after capture error: %@", NotieRecordingErrorDescription(failure)] : @"Stop Screen Recording requested."];
    NSURL *sessionURL = self.recordingOutputURL;
    NSURL *folderURL = self.recordingFolderURL;
    NSURL *temporaryMovieURL = [sessionURL URLByAppendingPathComponent:@"screen-temp.mov"];
    NSURL *microphoneURL = [sessionURL URLByAppendingPathComponent:@"mic-temp.wav"];
    NSDate *microphoneStart = self.microphoneFirstBufferDate ?: self.recordingStartedAt ?: NSDate.date;
    NSDate *recordingStart = self.recordingStartedAt ?: microphoneStart;
    ScreenMovieRecorder *movieRecorder = self.screenMovieRecorder;

    self.recording = NO;
    self.screenRecording = NO;
    self.recordMenuItem.enabled = YES;
    self.screenRecordMenuItem.enabled = NO;
    self.screenRecordMenuItem.title = @"Record Screen";
    self.statusItem.button.toolTip = failure ? @"Screen recording stopped" : @"Finalizing screen recording…";
    [self.audioEngine stop];
    [self.audioEngine.inputNode removeTapOnBus:0];
    self.audioEngine = nil;
    self.microphoneFile = nil;
    self.screenMovieRecorder = nil;

    [movieRecorder stopWithCompletion:^(NSError *stopError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *resolvedFailure = failure ?: stopError;
            if (resolvedFailure) {
                [self appendRecordingLogMessage:[NSString stringWithFormat:@"Capture finalization failed: %@", NotieRecordingErrorDescription(resolvedFailure)]];
                [NSFileManager.defaultManager removeItemAtURL:sessionURL error:nil];
                [folderURL stopAccessingSecurityScopedResource];
                self.recordingOutputURL = nil;
                self.recordingFolderURL = nil;
                self.recordingStartedAt = nil;
                self.recordingLogURL = nil;
                self.screenRecordMenuItem.enabled = YES;
                NotieLogRecordingError([NSString stringWithFormat:@"Screen recording stopped without a final video: %@", resolvedFailure.localizedDescription ?: @"unknown error"]);
                [self showErrorWithTitle:@"Screen recording stopped" message:resolvedFailure.localizedDescription ?: @"Notie could not finish the screen recording."];
                return;
            }
            NSDate *videoStart = movieRecorder.firstVideoDate ?: recordingStart;
            [self appendRecordingLogMessage:[NSString stringWithFormat:@"Capture finalized; exporting MP4 (video start %@, mic start %@).", videoStart, microphoneStart]];
            [self exportScreenMovieAtURL:temporaryMovieURL microphoneURL:microphoneURL outputURL:[sessionURL URLByAppendingPathComponent:@"screen-recording.mp4"] microphoneStart:microphoneStart videoStart:videoStart completion:^(NSError *exportError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSURL *finalURL = [sessionURL URLByAppendingPathComponent:@"screen-recording.mp4"];
                    if (exportError) {
                        [self appendRecordingLogMessage:[NSString stringWithFormat:@"MP4 export failed: %@", NotieRecordingErrorDescription(exportError)]];
                        [NSFileManager.defaultManager removeItemAtURL:finalURL error:nil];
                        [folderURL stopAccessingSecurityScopedResource];
                        self.recordingOutputURL = nil;
                        self.recordingFolderURL = nil;
                        self.recordingStartedAt = nil;
                        self.recordingLogURL = nil;
                        self.screenRecordMenuItem.enabled = YES;
                        NotieLogRecordingError([NSString stringWithFormat:@"Screen recording export failed: %@", exportError.localizedDescription ?: @"unknown error"]);
                        [self showErrorWithTitle:@"Couldn’t create MP4" message:[NSString stringWithFormat:@"The temporary recording was kept in %@. %@", sessionURL.path ?: @"the recording folder", exportError.localizedDescription ?: @"Notie could not mix the audio into the video."]];
                        return;
                    }
                    [NSFileManager.defaultManager removeItemAtURL:temporaryMovieURL error:nil];
                    [NSFileManager.defaultManager removeItemAtURL:microphoneURL error:nil];
                    [self appendRecordingLogMessage:@"MP4 export completed; temporary capture files removed."];
                    NSError *metadataError = nil;
                    if (![self writeScreenSessionMetadataAtURL:sessionURL recordingStart:recordingStart videoStart:videoStart microphoneStart:microphoneStart endedAt:NSDate.date error:&metadataError]) {
                        NotieLogRecordingError([NSString stringWithFormat:@"Could not write screen recording metadata: %@", metadataError.localizedDescription ?: @"unknown error"]);
                    }
                    [folderURL stopAccessingSecurityScopedResource];
                    self.recordingOutputURL = nil;
                    self.recordingFolderURL = nil;
                    self.recordingStartedAt = nil;
                    self.recordingLogURL = nil;
                    self.screenRecordMenuItem.enabled = YES;
                    self.statusItem.button.toolTip = @"Screen recording saved";
                    NSUserNotification *notification = [NSUserNotification new];
                    notification.title = @"Screen recording saved";
                    notification.informativeText = finalURL.path ?: @"screen-recording.mp4";
                    [[NSUserNotificationCenter defaultUserNotificationCenter] deliverNotification:notification];
                    NotieLogRecordingMessage([NSString stringWithFormat:@"Screen recording saved successfully: %@", finalURL.path ?: @"unknown"]);
                });
            }];
        });
    }];
}

- (void)exportScreenMovieAtURL:(NSURL *)movieURL microphoneURL:(NSURL *)microphoneURL outputURL:(NSURL *)outputURL microphoneStart:(NSDate *)microphoneStart videoStart:(NSDate *)videoStart completion:(void (^)(NSError *error))completion {
    AVURLAsset *movieAsset = [AVURLAsset URLAssetWithURL:movieURL options:nil];
    AVAssetTrack *videoTrack = [[movieAsset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    AVAssetTrack *systemAudioTrack = [[movieAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    AVURLAsset *microphoneAsset = [AVURLAsset URLAssetWithURL:microphoneURL options:nil];
    AVAssetTrack *microphoneTrack = [[microphoneAsset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!videoTrack) {
        if (completion) completion([NSError errorWithDomain:@"Notie.ScreenRecording" code:20 userInfo:@{NSLocalizedDescriptionKey: @"The screen capture did not contain video."}]);
        return;
    }
    NSError *error = nil;
    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *compositionVideo = [composition addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    CMTimeRange videoRange = CMTimeRangeMake(kCMTimeZero, movieAsset.duration);
    if (![compositionVideo insertTimeRange:videoRange ofTrack:videoTrack atTime:kCMTimeZero error:&error]) { if (completion) completion(error); return; }
    NSMutableArray<AVAudioMixInputParameters *> *audioParameters = [NSMutableArray array];
    if (systemAudioTrack) {
        AVMutableCompositionTrack *systemAudio = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
        if (![systemAudio insertTimeRange:CMTimeRangeMake(kCMTimeZero, movieAsset.duration) ofTrack:systemAudioTrack atTime:kCMTimeZero error:&error]) { if (completion) completion(error); return; }
        [audioParameters addObject:[AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:systemAudio]];
    }
    if (microphoneTrack) {
        NSTimeInterval offsetSeconds = [microphoneStart timeIntervalSinceDate:videoStart];
        CMTime sourceStart = offsetSeconds < 0 ? CMTimeMakeWithSeconds(-offsetSeconds, 600) : kCMTimeZero;
        CMTime destinationStart = offsetSeconds > 0 ? CMTimeMakeWithSeconds(offsetSeconds, 600) : kCMTimeZero;
        CMTime availableDuration = CMTimeSubtract(microphoneAsset.duration, sourceStart);
        if (CMTIME_COMPARE_INLINE(availableDuration, >, kCMTimeZero)) {
            AVMutableCompositionTrack *micAudio = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
            if (![micAudio insertTimeRange:CMTimeRangeMake(sourceStart, availableDuration) ofTrack:microphoneTrack atTime:destinationStart error:&error]) { if (completion) completion(error); return; }
            [audioParameters addObject:[AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:micAudio]];
        }
    }
    [NSFileManager.defaultManager removeItemAtURL:outputURL error:nil];
    AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:composition presetName:AVAssetExportPresetHighestQuality];
    if (!exporter || ![exporter.supportedFileTypes containsObject:AVFileTypeMPEG4]) {
        if (completion) completion([NSError errorWithDomain:@"Notie.ScreenRecording" code:21 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not create an MP4 export session."}]);
        return;
    }
    exporter.outputURL = outputURL;
    exporter.outputFileType = AVFileTypeMPEG4;
    if (audioParameters.count > 0) {
        AVMutableAudioMix *audioMix = [AVMutableAudioMix audioMix];
        audioMix.inputParameters = audioParameters;
        exporter.audioMix = audioMix;
    }
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        NSError *exportError = exporter.status == AVAssetExportSessionStatusCompleted ? nil : (exporter.error ?: [NSError errorWithDomain:@"Notie.ScreenRecording" code:22 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not export the final MP4."}]);
        if (completion) completion(exportError);
    }];
}

- (BOOL)writeScreenSessionMetadataAtURL:(NSURL *)sessionURL recordingStart:(NSDate *)started videoStart:(NSDate *)videoStart microphoneStart:(NSDate *)microphoneStart endedAt:(NSDate *)endedAt error:(NSError **)outError {
    NSDate *earliest = [videoStart earlierDate:microphoneStart];
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    NSDictionary *metadata = @{
        @"started": [formatter stringFromDate:started], @"ended": [formatter stringFromDate:endedAt],
        @"duration_seconds": @((NSInteger)MAX(0, round([endedAt timeIntervalSinceDate:videoStart]))),
        @"files": @{@"video": @"screen-recording.mp4"},
        @"start_offset_ms": @{@"video": @((NSInteger)MAX(0, round([videoStart timeIntervalSinceDate:earliest] * 1000.0))), @"mic": @((NSInteger)MAX(0, round([microphoneStart timeIntervalSinceDate:earliest] * 1000.0)))}
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:metadata options:NSJSONWritingPrettyPrinted error:outError];
    return data && [data writeToURL:[sessionURL URLByAppendingPathComponent:@"meta.json"] options:NSDataWritingAtomic error:outError];
}

- (BOOL)writeSessionMetadataAtURL:(NSURL *)sessionURL recordingStart:(NSDate *)started microphoneStart:(NSDate *)microphoneStart systemStart:(NSDate *)systemStart endedAt:(NSDate *)endedAt error:(NSError **)outError {
    NSDate *earliest = [microphoneStart earlierDate:systemStart];
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    NSDictionary *metadata = @{
        @"started": [formatter stringFromDate:started],
        @"ended": [formatter stringFromDate:endedAt],
        @"duration_seconds": @((NSInteger)MAX(0, round([endedAt timeIntervalSinceDate:started]))),
        @"files": @{@"mic": @"mic.wav", @"system": @"system.wav"},
        @"start_offset_ms": @{
            @"mic": @((NSInteger)MAX(0, round([microphoneStart timeIntervalSinceDate:earliest] * 1000.0))),
            @"system": @((NSInteger)MAX(0, round([systemStart timeIntervalSinceDate:earliest] * 1000.0)))
        }
    };
    NSError *serializationError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:metadata options:NSJSONWritingPrettyPrinted error:&serializationError];
    if (!data) {
        if (outError) *outError = serializationError;
        return NO;
    }
    NSURL *metadataURL = [sessionURL URLByAppendingPathComponent:@"meta.json"];
    if (![data writeToURL:metadataURL options:NSDataWritingAtomic error:outError]) return NO;
    return YES;
}

- (void)startTranscriptionForSessionAtURL:(NSURL *)sessionURL {
    [self startTranscriptionForSessionAtURL:sessionURL completion:nil];
}

- (void)startTranscriptionForSessionAtURL:(NSURL *)sessionURL completion:(NotieTranscriptionCompletion)completion {
    // bundleURL is the .app directory; the helper is packaged at Contents/Helpers.
    NSURL *helperURL = [NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Contents/Helpers/notie-transcriber"];
    NSString *helperPath = helperURL.path;
    if (helperPath.length == 0 || ![[NSFileManager defaultManager] isExecutableFileAtPath:helperPath]) {
        [self appendTranscriptionLogMessage:@"Transcription helper is missing or is not executable."];
        if (completion) completion(NO, nil, nil);
        [self finishTranscriptionProgressSuccessfully:NO];
        NotieLogRecordingError([NSString stringWithFormat:@"Transcription helper is missing or not executable: %@", helperPath ?: @"unknown"]);
        return;
    }
    NSTask *task = [NSTask new];
    task.executableURL = helperURL;
    task.arguments = @[sessionURL.path];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    [self showTranscriptionProgressWithMessage:@"Preparing transcription…"];
    __weak AppDelegate *weakSelf = self;
    pipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = [handle availableData];
        if (data.length == 0) return;
        NSString *output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
        for (NSString *line in [output componentsSeparatedByString:@"\n"]) {
            if (line.length == 0) continue;
            NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
            if (parts.count < 2) continue;
            NSString *event = parts[0];
            NSString *message = parts[1];
            dispatch_async(dispatch_get_main_queue(), ^{
                AppDelegate *strongSelf = weakSelf;
                if (strongSelf) {
                    [strongSelf updateTranscriptionProgressForEvent:event message:message];
                    [strongSelf appendTranscriptionLogMessage:message];
                    NotieLogRecordingMessage([NSString stringWithFormat:@"Transcription: %@", message]);
                }
            });
        }
    };
    task.terminationHandler = ^(NSTask *finishedTask) {
        pipe.fileHandleForReading.readabilityHandler = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            AppDelegate *strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.activeTranscriptionTasks removeObject:finishedTask];
            BOOL succeeded = finishedTask.terminationStatus == 0;
            NSError *completionError = nil;
            if (completion && !completion(succeeded, sessionURL, &completionError)) succeeded = NO;
            if (completionError) {
                [strongSelf appendTranscriptionLogMessage:completionError.localizedDescription ?: @"Could not save the transcript next to the selected audio file."];
                NotieLogRecordingError([NSString stringWithFormat:@"Standalone transcription completion failed: %@", completionError.localizedDescription ?: @"unknown error"]);
                [strongSelf showErrorWithTitle:@"Couldn’t save transcript" message:completionError.localizedDescription ?: @"The audio file was not changed."];
            }
            [strongSelf finishTranscriptionProgressSuccessfully:succeeded];
            NSUserNotification *result = [NSUserNotification new];
            if (succeeded) {
                result.title = @"Transcript ready";
                result.informativeText = completion ? @"The transcript was saved next to the selected audio file." : (sessionURL.path ?: @"The transcript was saved next to the recording.");
                NotieLogRecordingMessage([NSString stringWithFormat:@"Transcript saved successfully: %@", completion ? @"selected audio file" : (sessionURL.path ?: @"unknown")]);
                [strongSelf appendTranscriptionLogMessage:@"Transcript saved successfully."];
            } else {
                result.title = @"Transcription failed";
                result.informativeText = @"The recording was preserved. Check transcribe.log in the recording folder.";
                NotieLogRecordingError([NSString stringWithFormat:@"Transcription failed with status %d for %@", finishedTask.terminationStatus, sessionURL.path ?: @"unknown"]);
                [strongSelf appendTranscriptionLogMessage:[NSString stringWithFormat:@"Helper exited with status %d.", finishedTask.terminationStatus]];
            }
            [[NSUserNotificationCenter defaultUserNotificationCenter] deliverNotification:result];
        });
    };
    NSUserNotification *notification = [NSUserNotification new];
    notification.title = @"Transcription started";
    notification.informativeText = @"Audio is being transcribed locally on this Mac.";
    [[NSUserNotificationCenter defaultUserNotificationCenter] deliverNotification:notification];
    @try {
        NSError *launchError = nil;
        if (![task launchAndReturnError:&launchError]) {
            [self.activeTranscriptionTasks removeObject:task];
            if (completion) completion(NO, nil, nil);
            [self finishTranscriptionProgressSuccessfully:NO];
            [self appendTranscriptionLogMessage:[NSString stringWithFormat:@"Could not start helper: %@", launchError.localizedDescription ?: @"unknown error"]];
            NotieLogRecordingError([NSString stringWithFormat:@"Could not launch transcription helper: %@", launchError.localizedDescription ?: @"unknown error"]);
            return;
        }
        [self.activeTranscriptionTasks addObject:task];
        [self appendTranscriptionLogMessage:@"Transcription helper started."];
    } @catch (NSException *exception) {
        if (completion) completion(NO, nil, nil);
        [self finishTranscriptionProgressSuccessfully:NO];
        [self appendTranscriptionLogMessage:[NSString stringWithFormat:@"Could not start helper: %@", exception.reason ?: @"unknown error"]];
        NotieLogRecordingError([NSString stringWithFormat:@"Could not launch transcription helper: %@", exception.reason ?: @"unknown error"]);
    }
}

- (void)chooseAudioFileForTranscription:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Choose Audio or Video File to Transcribe";
    panel.prompt = @"Transcribe";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.allowedFileTypes = @[@"m4a", @"mp3", @"wav", @"aif", @"aiff", @"caf", @"mp4", @"m4v", @"mov", @"avi", @"mkv", @"webm", @"mpeg", @"mpg", @"3gp", @"3g2"];
    [self positionPanelNearMenuBarWhenShown:panel];
    if ([panel runModal] == NSModalResponseOK && panel.URL) [self transcribeAudioFileAtURL:panel.URL];
}

- (NSArray<NSURL *> *)availableTranscriptURLsForAudioURL:(NSURL *)audioURL {
    NSURL *directory = [audioURL URLByDeletingLastPathComponent];
    NSString *baseName = audioURL.URLByDeletingPathExtension.lastPathComponent;
    NSFileManager *fileManager = NSFileManager.defaultManager;
    for (NSUInteger version = 1; ; version++) {
        NSString *suffix = version == 1 ? @".transcript" : [NSString stringWithFormat:@".transcript-%lu", (unsigned long)version];
        NSURL *markdownURL = [directory URLByAppendingPathComponent:[baseName stringByAppendingFormat:@"%@.md", suffix]];
        NSURL *jsonURL = [directory URLByAppendingPathComponent:[baseName stringByAppendingFormat:@"%@.json", suffix]];
        if (![fileManager fileExistsAtPath:markdownURL.path] && ![fileManager fileExistsAtPath:jsonURL.path]) return @[markdownURL, jsonURL];
    }
}

- (BOOL)extractAudioFromMediaAtURL:(NSURL *)inputURL toM4AAtURL:(NSURL *)outputURL error:(NSError **)outError {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:inputURL options:nil];
    if ([[asset tracksWithMediaType:AVMediaTypeAudio] count] == 0) {
        if (outError) *outError = [NSError errorWithDomain:@"Notie" code:44 userInfo:@{NSLocalizedDescriptionKey: @"The selected video does not contain an audio track."}];
        return NO;
    }

    AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetAppleM4A];
    if (!exportSession) {
        if (outError) *outError = [NSError errorWithDomain:@"Notie" code:45 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not extract audio from the selected video."}];
        return NO;
    }
    exportSession.outputURL = outputURL;
    exportSession.outputFileType = AVFileTypeAppleM4A;
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [exportSession exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(finished);
    }];
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    if (exportSession.status != AVAssetExportSessionStatusCompleted) {
        if (outError) *outError = exportSession.error ?: [NSError errorWithDomain:@"Notie" code:46 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not extract audio from the selected video."}];
        return NO;
    }
    return YES;
}

- (BOOL)convertAudioAtURL:(NSURL *)inputURL toWAVAtURL:(NSURL *)outputURL duration:(NSTimeInterval *)outDuration error:(NSError **)outError {
    NSError *error = nil;
    AVAudioFile *inputFile = [[AVAudioFile alloc] initForReading:inputURL error:&error];
    if (!inputFile) {
        NSURL *extractedAudioURL = [[outputURL URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"extracted-audio.m4a"];
        [[NSFileManager defaultManager] removeItemAtURL:extractedAudioURL error:nil];
        if (![self extractAudioFromMediaAtURL:inputURL toM4AAtURL:extractedAudioURL error:&error]) {
            if (outError) *outError = error ?: [NSError errorWithDomain:@"Notie" code:41 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not decode the selected audio or extract an audio track from the selected video."}];
            return NO;
        }
        inputFile = [[AVAudioFile alloc] initForReading:extractedAudioURL error:&error];
        if (!inputFile) {
            if (outError) *outError = error ?: [NSError errorWithDomain:@"Notie" code:47 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not decode the audio extracted from the selected video."}];
            return NO;
        }
    }
    AVAudioFormat *outputFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:16000 channels:1];
    AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:inputFile.processingFormat toFormat:outputFormat];
    AVAudioFile *outputFile = [[AVAudioFile alloc] initForWriting:outputURL settings:outputFormat.settings commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:&error];
    if (!converter || !outputFile) {
        if (outError) *outError = error ?: [NSError errorWithDomain:@"Notie" code:42 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not prepare the selected audio for transcription."}];
        return NO;
    }

    __block BOOL reachedEnd = NO;
    __block NSError *readError = nil;
    AVAudioFramePosition writtenFrames = 0;
    while (YES) {
        AVAudioPCMBuffer *outputBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:outputFormat frameCapacity:4096];
        AVAudioConverterOutputStatus status = [converter convertToBuffer:outputBuffer error:&error withInputFromBlock:^AVAudioBuffer * _Nullable(AVAudioPacketCount inNumberOfPackets, AVAudioConverterInputStatus *outStatus) {
            if (reachedEnd) {
                *outStatus = AVAudioConverterInputStatus_EndOfStream;
                return nil;
            }
            AVAudioPCMBuffer *inputBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:inputFile.processingFormat frameCapacity:4096];
            if (![inputFile readIntoBuffer:inputBuffer error:&readError] || readError || inputBuffer.frameLength == 0) {
                reachedEnd = YES;
                *outStatus = AVAudioConverterInputStatus_EndOfStream;
                return nil;
            }
            *outStatus = AVAudioConverterInputStatus_HaveData;
            return inputBuffer;
        }];
        if (readError || status == AVAudioConverterOutputStatus_Error) {
            if (outError) *outError = readError ?: error ?: [NSError errorWithDomain:@"Notie" code:43 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not convert the selected audio file."}];
            return NO;
        }
        if (outputBuffer.frameLength > 0) {
            if (![outputFile writeFromBuffer:outputBuffer error:&error]) {
                if (outError) *outError = error;
                return NO;
            }
            writtenFrames += outputBuffer.frameLength;
        }
        if (status == AVAudioConverterOutputStatus_EndOfStream) break;
    }
    if (outDuration) *outDuration = writtenFrames / outputFormat.sampleRate;
    return YES;
}

- (void)transcribeAudioFileAtURL:(NSURL *)audioURL {
    if (![audioURL startAccessingSecurityScopedResource]) {
        [self showErrorWithTitle:@"Couldn’t access audio file" message:@"Choose the audio file again and try transcription."];
        return;
    }
    NSArray<NSURL *> *outputURLs = [self availableTranscriptURLsForAudioURL:audioURL];
    NSURL *markdownURL = outputURLs[0];
    NSURL *jsonURL = outputURLs[1];
    [self showTranscriptionProgressWithMessage:@"Preparing selected media…"];
    [self appendTranscriptionLogMessage:[NSString stringWithFormat:@"Preparing %@ for transcription.", audioURL.lastPathComponent]];
    dispatch_async(self.recordingQueue, ^{
        NSFileManager *fileManager = NSFileManager.defaultManager;
        NSURL *temporaryRoot = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
        NSURL *jobURL = [[temporaryRoot URLByAppendingPathComponent:@"NotieTranscriptions" isDirectory:YES] URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSError *error = nil;
        BOOL prepared = [fileManager createDirectoryAtURL:jobURL withIntermediateDirectories:YES attributes:nil error:&error];
        NSURL *wavURL = [jobURL URLByAppendingPathComponent:@"audio.wav"];
        NSTimeInterval duration = 0;
        if (prepared) prepared = [self convertAudioAtURL:audioURL toWAVAtURL:wavURL duration:&duration error:&error];
        if (prepared) {
            NSDictionary *metadata = @{
                @"duration_seconds": @((NSInteger)MAX(0, round(duration))),
                @"files": @{@"mic": @"audio.wav", @"system": @"system.wav"},
                @"start_offset_ms": @{@"mic": @0, @"system": @0},
                @"speaker_labels": @{@"mic": @"audio"}
            };
            NSData *data = [NSJSONSerialization dataWithJSONObject:metadata options:NSJSONWritingPrettyPrinted error:&error];
            prepared = data && [data writeToURL:[jobURL URLByAppendingPathComponent:@"meta.json"] options:NSDataWritingAtomic error:&error];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!prepared) {
                [fileManager removeItemAtURL:jobURL error:nil];
                [audioURL stopAccessingSecurityScopedResource];
                [self finishTranscriptionProgressSuccessfully:NO];
                NSString *message = error.localizedDescription ?: @"Notie could not decode or convert the selected file.";
                [self appendTranscriptionLogMessage:message];
                NotieLogRecordingError(message);
                [self showErrorWithTitle:@"Couldn’t prepare file" message:message];
                return;
            }
            [self startTranscriptionForSessionAtURL:jobURL completion:^BOOL(BOOL helperSucceeded, NSURL *sessionURL, NSError **outError) {
                BOOL saved = helperSucceeded;
                NSError *copyError = nil;
                if (saved) {
                    NSURL *generatedMarkdownURL = [sessionURL URLByAppendingPathComponent:@"transcript.md"];
                    NSURL *generatedJSONURL = [sessionURL URLByAppendingPathComponent:@"transcript.json"];
                    saved = [fileManager copyItemAtURL:generatedMarkdownURL toURL:markdownURL error:&copyError] && [fileManager copyItemAtURL:generatedJSONURL toURL:jsonURL error:&copyError];
                    if (!saved) {
                        [fileManager removeItemAtURL:markdownURL error:nil];
                        [fileManager removeItemAtURL:jsonURL error:nil];
                    }
                }
                [fileManager removeItemAtURL:jobURL error:nil];
                [audioURL stopAccessingSecurityScopedResource];
                if (!saved && outError) *outError = copyError;
                if (saved) {
                    [NSUserDefaults.standardUserDefaults setObject:markdownURL.path forKey:LastTranscriptFilePathKey];
                    [self updateTargetControls];
                }
                return saved;
            }];
        });
    });
}

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 500, 168);
    self.window = [[NSWindow alloc] initWithContentRect:frame styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable) backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Notie";
    self.window.level = NSFloatingWindowLevel;
    self.window.releasedWhenClosed = NO;
    self.window.backgroundColor = NSColor.windowBackgroundColor;
    [self positionCaptureWindowBottomRight];

    NSView *content = [[NSView alloc] initWithFrame:frame];
    content.wantsLayer = YES;
    content.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;
    self.window.contentView = content;

    self.bottomBar = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 52)];
    self.bottomBar.wantsLayer = YES;
    self.bottomBar.layer.backgroundColor = [NSColor colorWithWhite:0.96 alpha:1.0].CGColor;
    [content addSubview:self.bottomBar];

    NSBox *divider = [[NSBox alloc] initWithFrame:NSMakeRect(0, 52, frame.size.width, 1)];
    divider.boxType = NSBoxSeparator;
    [content addSubview:divider];

    NSScrollView *scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 53, frame.size.width, frame.size.height - 53)];
    scrollView.borderType = NSNoBorder;
    scrollView.drawsBackground = YES;
    scrollView.backgroundColor = NSColor.textBackgroundColor;
    scrollView.hasVerticalScroller = YES;
    scrollView.hasHorizontalScroller = NO;
    scrollView.horizontalScrollElasticity = NSScrollElasticityNone;
    scrollView.autohidesScrollers = YES;
    scrollView.scrollerStyle = NSScrollerStyleOverlay;
    self.textView = [[CaptureTextView alloc] initWithFrame:NSMakeRect(0, 0, scrollView.contentSize.width, scrollView.contentSize.height)];
    [self.textView resetCaptureStyle];
    self.textView.backgroundColor = NSColor.textBackgroundColor;
    self.textView.textContainerInset = NSMakeSize(10, 6);
    self.textView.richText = YES;
    self.textView.importsGraphics = NO;
    self.textView.allowsUndo = YES;
    self.textView.verticallyResizable = YES;
    self.textView.horizontallyResizable = NO;
    self.textView.minSize = NSMakeSize(0, scrollView.contentSize.height);
    self.textView.maxSize = NSMakeSize(scrollView.contentSize.width, CGFLOAT_MAX);
    self.textView.autoresizingMask = NSViewWidthSizable;
    self.textView.delegate = self;
    self.textView.textContainer.containerSize = NSMakeSize(scrollView.contentSize.width - 2 * self.textView.textContainerInset.width, CGFLOAT_MAX);
    self.textView.textContainer.widthTracksTextView = YES;
    __weak AppDelegate *weakSelf = self;
    self.textView.commandReturnHandler = ^{ [weakSelf saveNote:nil]; };
    self.textView.escapeHandler = ^{ [weakSelf.window close]; };
    self.textView.chooseMarkdownFileHandler = ^{ [weakSelf chooseMarkdownFile:nil]; };
    self.textView.pasteboardImageHandler = ^BOOL(NSPasteboard *pasteboard) { return [weakSelf addPendingImagesFromPasteboard:pasteboard]; };
    [self.textView registerForDraggedTypes:@[NSPasteboardTypeFileURL, NSPasteboardTypePNG, NSPasteboardTypeTIFF]];
    scrollView.documentView = self.textView;
    [content addSubview:scrollView];

    self.destinationPopUp = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(12, 10, 180, 32) pullsDown:NO];
    [self.destinationPopUp addItemWithTitle:@"Write to File"];
    [self.destinationPopUp addItemWithTitle:@"Apple Notes"];
    [self.destinationPopUp addItemWithTitle:@"Apple Reminders"];
    [self.destinationPopUp itemAtIndex:0].representedObject = SaveDestinationMarkdown;
    [self.destinationPopUp itemAtIndex:1].representedObject = SaveDestinationAppleNotes;
    [self.destinationPopUp itemAtIndex:2].representedObject = SaveDestinationAppleReminders;
    self.destinationPopUp.target = self;
    self.destinationPopUp.action = @selector(destinationChanged:);
    [self.bottomBar addSubview:self.destinationPopUp];

    NSButton *saveButton = [NSButton buttonWithTitle:@"Save  ⌘ ↩" target:self action:@selector(saveNote:)];
    saveButton.keyEquivalent = @"\r";
    saveButton.frame = NSMakeRect(328, 10, 160, 32);
    [self.bottomBar addSubview:saveButton];
    [self updateTargetControls];
}

- (void)registerHotKey {
    EventHotKeyID hotKeyID;
    hotKeyID.signature = 'NOTI';
    hotKeyID.id = 1;
    EventTypeSpec eventType = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallEventHandler(GetApplicationEventTarget(), HotKeyHandler, 1, &eventType, (__bridge void *)self, &_handlerRef);
    RegisterEventHotKey(kVK_ANSI_K, cmdKey, hotKeyID, GetApplicationEventTarget(), 0, &_hotKeyRef);
    EventHotKeyID drawingID = { 'NOTI', 3 };
    OSStatus drawingStatus = RegisterEventHotKey(kVK_ANSI_D, controlKey | optionKey, drawingID, GetApplicationEventTarget(), 0, &_drawingHotKeyRef);
    if (drawingStatus != noErr) {
        [self showErrorWithTitle:@"Drawing shortcut unavailable" message:@"Another app may be using Control–Option–D. Quit Screen Ink if it is still running, or use Draw on Screenshot from Notie’s menu."];
    }
}

- (void)drawOnScreenshot:(id)sender { [self.drawingCapture capture]; }
- (void)closeDrawing:(id)sender { [self.drawingCapture close]; }

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    if (menuItem.action == @selector(closeDrawing:)) return self.drawingCapture.visible;
    if (menuItem.action == @selector(saveNote:)) return self.window.isVisible;
    if (menuItem == self.recordMenuItem || menuItem == self.screenRecordMenuItem ||
        menuItem == self.openNotesFolderMenuItem || menuItem == self.openRecordingFolderMenuItem ||
        menuItem == self.openTranscriptFolderMenuItem) return menuItem.enabled;
    return YES;
}

#if 0 // Standalone screenshot capture removed.
- (void)registerScreenshotHotKey {
    if (self.screenshotHotKeyRef || !self.recording) return;
    EventHotKeyID hotKeyID;
    hotKeyID.signature = 'NOTI';
    hotKeyID.id = 2;
    OSStatus status = RegisterEventHotKey(kVK_ANSI_S, cmdKey | shiftKey, hotKeyID, GetApplicationEventTarget(), 0, &_screenshotHotKeyRef);
    if (status != noErr) {
        NotieLogRecordingError([NSString stringWithFormat:@"Could not register the recording screenshot shortcut (OSStatus %d).", (int)status]);
        [self appendTranscriptionLogMessage:@"Screenshot shortcut unavailable for this recording."];
    } else {
        NotieLogRecordingMessage(@"Recording screenshot shortcut registered: Command-Shift-S.");
    }
}

- (void)unregisterScreenshotHotKey {
    if (!self.screenshotHotKeyRef) return;
    UnregisterEventHotKey(self.screenshotHotKeyRef);
    self.screenshotHotKeyRef = NULL;
    NotieLogRecordingMessage(@"Recording screenshot shortcut unregistered.");
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    if (menuItem.action == @selector(takeRecordingScreenshot)) {
        return self.recording && !self.screenshotCaptureInProgress;
    }
    return YES;
}

- (void)takeRecordingScreenshot {
    if (!self.recording || !self.recordingOutputURL || self.screenshotCaptureInProgress) return;

    if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) {
        NotieLogRecordingError(@"Screen Recording permission is required to take recording screenshots.");
        [self showErrorWithTitle:@"Screen Recording access is required" message:@"Allow Notie in System Settings > Privacy & Security > Screen Recording, then press Command-Shift-S again. Audio recording will continue."];
        return;
    }

    NSURL *sessionURL = self.recordingOutputURL;
    NSString *name = [NSString stringWithFormat:@"screenshot-%@.png", [self timestampString]];
    NSURL *destinationURL = [self uniqueURLInDirectory:sessionURL preferredFilename:name fileManager:NSFileManager.defaultManager];
    self.screenshotCaptureInProgress = YES;
    self.statusItem.button.toolTip = @"Capturing screenshot…";
    NotieLogRecordingMessage([NSString stringWithFormat:@"Recording screenshot requested: %@", destinationURL.path ?: @"unknown"]);

    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *content, NSError *contentError) {
        if (contentError || !content) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.screenshotCaptureInProgress = NO;
                NotieLogRecordingError([NSString stringWithFormat:@"Could not get screen content for screenshot: %@", contentError.localizedDescription ?: @"unknown error"]);
                [self showErrorWithTitle:@"Couldn’t take screenshot" message:contentError.localizedDescription ?: @"Notie could not access the primary display. Audio recording will continue."];
            });
            return;
        }

        CGDirectDisplayID mainDisplayID = CGMainDisplayID();
        SCDisplay *primaryDisplay = nil;
        for (SCDisplay *display in content.displays) {
            if (display.displayID == mainDisplayID) {
                primaryDisplay = display;
                break;
            }
        }
        if (!primaryDisplay) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.screenshotCaptureInProgress = NO;
                NotieLogRecordingError(@"The primary display was not available for screenshot capture.");
                [self showErrorWithTitle:@"Couldn’t take screenshot" message:@"Notie could not find the primary display. Audio recording will continue."];
            });
            return;
        }

        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:primaryDisplay excludingWindows:@[]];
        SCStreamConfiguration *configuration = [SCStreamConfiguration new];
        configuration.width = CGDisplayPixelsWide(mainDisplayID);
        configuration.height = CGDisplayPixelsHigh(mainDisplayID);
        configuration.showsCursor = NO;
        [SCScreenshotManager captureImageWithFilter:filter configuration:configuration completionHandler:^(CGImageRef image, NSError *captureError) {
            NSError *writeError = nil;
            if (!captureError && image) {
                NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:image];
                NSData *pngData = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                if (!pngData || ![pngData writeToURL:destinationURL options:NSDataWritingAtomic error:&writeError]) {
                    if (!writeError) writeError = [NSError errorWithDomain:@"Notie" code:34 userInfo:@{NSLocalizedDescriptionKey: @"Notie could not encode the screenshot as a PNG."}];
                }
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                self.screenshotCaptureInProgress = NO;
                if (captureError || !image || writeError) {
                    NSError *error = captureError ?: writeError;
                    NotieLogRecordingError([NSString stringWithFormat:@"Recording screenshot failed: %@", error.localizedDescription ?: @"unknown error"]);
                    [self showErrorWithTitle:@"Couldn’t take screenshot" message:error.localizedDescription ?: @"Notie could not capture the primary display. Audio recording will continue."];
                    return;
                }
                NotieLogRecordingMessage([NSString stringWithFormat:@"Recording screenshot saved: %@", destinationURL.path ?: @"unknown"]);
                if (self.recording) self.statusItem.button.toolTip = [NSString stringWithFormat:@"Screenshot saved: %@", destinationURL.lastPathComponent ?: @"ready"];
                [self flashPrimaryDisplayForScreenshot];
                NSUserNotification *notification = [NSUserNotification new];
                notification.title = @"Screenshot saved";
                notification.informativeText = destinationURL.path ?: @"Saved in the recording folder.";
                [[NSUserNotificationCenter defaultUserNotificationCenter] deliverNotification:notification];
            });
        }];
    }];
}

- (void)flashPrimaryDisplayForScreenshot {
    CGDirectDisplayID mainDisplayID = CGMainDisplayID();
    NSScreen *screen = nil;
    for (NSScreen *candidate in NSScreen.screens) {
        NSNumber *screenNumber = candidate.deviceDescription[@"NSScreenNumber"];
        if (screenNumber.unsignedIntValue == mainDisplayID) {
            screen = candidate;
            break;
        }
    }
    screen = screen ?: NSScreen.mainScreen;
    if (!screen) return;

    NSWindow *flashWindow = self.screenshotFlashWindow;
    if (!flashWindow) {
        flashWindow = [[NSWindow alloc] initWithContentRect:screen.frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO screen:screen];
        flashWindow.opaque = NO;
        flashWindow.backgroundColor = NSColor.whiteColor;
        flashWindow.ignoresMouseEvents = YES;
        flashWindow.level = NSStatusWindowLevel;
        flashWindow.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
        self.screenshotFlashWindow = flashWindow;
    }
    [flashWindow setFrame:screen.frame display:NO];
    flashWindow.alphaValue = 0.28;
    [flashWindow orderFrontRegardless];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.24;
        flashWindow.animator.alphaValue = 0.0;
    } completionHandler:^{
        [flashWindow orderOut:nil];
        flashWindow.alphaValue = 1.0;
    }];
}

#endif

- (void)showCaptureWindow:(id)sender {
    [NSApp activateIgnoringOtherApps:YES];
    [self positionCaptureWindowBottomRight];
    [self.window makeKeyAndOrderFront:nil];
    self.textView.string = @"";
    [self.textView resetCaptureStyle];
    [self.pendingImages removeAllObjects];
    [self.attachmentImageIDs removeAllObjects];
    [self updateTargetControls];
    [self.window makeFirstResponder:self.textView];
}

- (void)positionCaptureWindowBottomRight {
    NSScreen *screen = self.window.screen ?: NSScreen.mainScreen;
    NSRect visibleFrame = screen.visibleFrame;
    NSRect frame = self.window.frame;
    CGFloat margin = 24.0;
    frame.origin.x = NSMaxX(visibleFrame) - frame.size.width - margin;
    frame.origin.y = NSMinY(visibleFrame) + margin;
    [self.window setFrame:frame display:YES];
}

- (void)destinationChanged:(id)sender {
    NSString *destination = self.destinationPopUp.selectedItem.representedObject ?: SaveDestinationMarkdown;
    [NSUserDefaults.standardUserDefaults setObject:destination forKey:SaveDestinationKey];
    [self updateTargetControls];
    [self refocusCaptureWindow];
}

- (BOOL)addPendingImagesFromPasteboard:(NSPasteboard *)pasteboard {
    NSArray<NSURL *> *urls = [pasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSUInteger addedCount = 0;
    for (NSURL *url in urls) {
        if (![NotieImageFileExtensions() containsObject:url.pathExtension.lowercaseString]) {
            continue;
        }
        NSImage *image = [[NSImage alloc] initWithContentsOfURL:url];
        if (!image) {
            continue;
        }
        NSString *imageID = NSUUID.UUID.UUIDString;
        NSString *name = url.lastPathComponent ?: @"image";
        [self.pendingImages addObject:@{@"url": url, @"name": name, @"id": imageID}];
        [self insertImagePreview:image name:name imageID:imageID];
        addedCount++;
    }

    if (addedCount == 0) {
        NSImage *image = [self imageFromPasteboard:pasteboard];
        if (image) {
            NSString *name = [NSString stringWithFormat:@"screenshot-%@.png", [self timestampString]];
            NSString *imageID = NSUUID.UUID.UUIDString;
            [self.pendingImages addObject:@{@"image": image, @"name": name, @"id": imageID}];
            [self insertImagePreview:image name:name imageID:imageID];
            addedCount++;
        }
    }

    if (addedCount == 0) {
        return NO;
    }
    [self updateTargetControls];
    [self refocusCaptureWindow];
    return YES;
}

- (NSImage *)imageFromPasteboard:(NSPasteboard *)pasteboard {
    NSImage *image = [[NSImage alloc] initWithPasteboard:pasteboard];
    if (image) {
        return image;
    }

    for (NSPasteboardItem *item in pasteboard.pasteboardItems) {
        for (NSPasteboardType type in NotiePasteboardImageTypes()) {
            NSData *data = [item dataForType:type];
            if (data.length == 0) continue;
            image = [[NSImage alloc] initWithData:data];
            if (image) {
                return image;
            }
        }
    }
    return nil;
}

- (void)insertImagePreview:(NSImage *)image name:(NSString *)name imageID:(NSString *)imageID {
    NSMutableAttributedString *insertion = [[NSMutableAttributedString alloc] initWithString:@"\n" attributes:self.textView.typingAttributes];
    NSTextAttachment *attachment = [NSTextAttachment new];
    attachment.image = [self previewImageForImage:image ?: [self placeholderImageWithName:name]];
    [self.attachmentImageIDs setObject:imageID forKey:attachment];
    [insertion appendAttributedString:[NSAttributedString attributedStringWithAttachment:attachment]];
    [insertion appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:self.textView.typingAttributes]];
    NSRange replacementRange = self.textView.selectedRange;
    NSDictionary *typingAttributes = self.textView.typingAttributes;
    [self.textView.textStorage replaceCharactersInRange:replacementRange withAttributedString:insertion];
    self.textView.selectedRange = NSMakeRange(replacementRange.location + insertion.length, 0);
    self.textView.typingAttributes = typingAttributes;
}

- (NSImage *)placeholderImageWithName:(NSString *)name {
    NSSize size = NSMakeSize(240, 48);
    NSImage *image = [[NSImage alloc] initWithSize:size];
    [image lockFocus];
    [[NSColor colorWithWhite:0.92 alpha:1.0] setFill];
    NSRectFill(NSMakeRect(0, 0, size.width, size.height));
    NSDictionary *attributes = @{NSFontAttributeName: [NSFont systemFontOfSize:13], NSForegroundColorAttributeName: NSColor.secondaryLabelColor};
    [[NSString stringWithFormat:@"Image: %@", name] drawInRect:NSMakeRect(12, 15, size.width - 24, 18) withAttributes:attributes];
    [image unlockFocus];
    return image;
}

- (NSImage *)previewImageForImage:(NSImage *)image {
    CGFloat maximumWidth = 360.0;
    CGFloat maximumHeight = 180.0;
    NSSize imageSize = image.size;
    if (imageSize.width <= 0 || imageSize.height <= 0) return image;
    CGFloat scale = MIN(1.0, MIN(maximumWidth / imageSize.width, maximumHeight / imageSize.height));
    NSSize previewSize = NSMakeSize(floor(imageSize.width * scale), floor(imageSize.height * scale));
    NSImage *preview = [[NSImage alloc] initWithSize:previewSize];
    [preview lockFocus];
    [image drawInRect:NSMakeRect(0, 0, previewSize.width, previewSize.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0 respectFlipped:YES hints:@{NSImageHintInterpolation: @(NSImageInterpolationHigh)}];
    [preview unlockFocus];
    return preview;
}

- (void)chooseMarkdownFile:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Choose Markdown File";
    panel.prompt = @"Use This File";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = YES;
    panel.allowedFileTypes = @[@"md", @"markdown", @"txt"];

    NSURL *currentURL = [self currentMarkdownFileURL];
    if (currentURL) {
        panel.directoryURL = currentURL;
        panel.nameFieldStringValue = currentURL.lastPathComponent ?: @"";
    }
    [self positionPanelNearMenuBarWhenShown:panel];

    NSInteger response = [panel runModal];
    if (response != NSModalResponseOK) return;

    NSURL *fileURL = panel.URL;
    NSError *error = nil;
    NSData *bookmark = [fileURL bookmarkDataWithOptions:NSURLBookmarkCreationWithSecurityScope includingResourceValuesForKeys:nil relativeToURL:nil error:&error];
    if (!bookmark) {
        [self showErrorWithTitle:@"Couldn’t save Markdown file" message:error.localizedDescription ?: @"The selected file could not be remembered."];
        return;
    }

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:bookmark forKey:MarkdownFileBookmarkKey];
    [defaults setObject:fileURL.path forKey:MarkdownFilePathKey];
    [self updateTargetControls];
}

- (void)chooseRecordingsFolder:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Choose Recordings Folder";
    panel.prompt = @"Use This Folder";
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = YES;

    NSURL *currentURL = [self currentRecordingsFolderURL];
    if (currentURL) panel.directoryURL = currentURL;
    [self positionPanelNearMenuBarWhenShown:panel];

    NSInteger response = [panel runModal];
    if (response != NSModalResponseOK) return;

    NSURL *folderURL = panel.URL;
    NSError *error = nil;
    NSData *bookmark = [folderURL bookmarkDataWithOptions:NSURLBookmarkCreationWithSecurityScope includingResourceValuesForKeys:nil relativeToURL:nil error:&error];
    if (!bookmark) {
        [self showErrorWithTitle:@"Couldn’t save recordings folder" message:error.localizedDescription ?: @"The selected folder could not be remembered."];
        return;
    }

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:bookmark forKey:RecordingsFolderBookmarkKey];
    [defaults setObject:folderURL.path forKey:RecordingsFolderPathKey];
    [self updateTargetControls];
}

- (void)openNotesFolder:(id)sender {
    NSURL *fileURL = [self currentMarkdownFileURL];
    if (!fileURL) return;
    BOOL scoped = [fileURL startAccessingSecurityScopedResource];
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[fileURL]];
    if (scoped) [fileURL stopAccessingSecurityScopedResource];
}

- (void)openRecordingFolder:(id)sender {
    NSString *lastRecordingPath = [NSUserDefaults.standardUserDefaults stringForKey:LastRecordingFolderPathKey];
    NSURL *lastRecordingURL = lastRecordingPath.length > 0 ? [NSURL fileURLWithPath:lastRecordingPath isDirectory:YES] : nil;
    if (lastRecordingURL && [[NSFileManager defaultManager] fileExistsAtPath:lastRecordingURL.path]) {
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[lastRecordingURL]];
        return;
    }

    NSURL *recordingsFolderURL = [self currentRecordingsFolderURL];
    if (!recordingsFolderURL) {
        [self showErrorWithTitle:@"No recording folder yet" message:@"Choose a recordings folder first, then record audio."];
        return;
    }
    NSURL *sessionsURL = [recordingsFolderURL URLByAppendingPathComponent:@"recordings" isDirectory:YES];
    NSURL *folderToOpen = [[NSFileManager defaultManager] fileExistsAtPath:sessionsURL.path] ? sessionsURL : recordingsFolderURL;
    [[NSWorkspace sharedWorkspace] openURL:folderToOpen];
}

- (void)openTranscriptFolder:(id)sender {
    NSString *transcriptPath = [NSUserDefaults.standardUserDefaults stringForKey:LastTranscriptFilePathKey];
    if (transcriptPath.length == 0) {
        [self showErrorWithTitle:@"No transcript yet" message:@"Transcribe an audio or video file first."];
        return;
    }
    NSURL *transcriptURL = [NSURL fileURLWithPath:transcriptPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:transcriptURL.path]) {
        [self showErrorWithTitle:@"Transcript not found" message:@"The most recent transcript was moved or deleted. Transcribe another file to update this menu item."];
        return;
    }
    [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[transcriptURL]];
}

- (void)positionPanelNearMenuBarWhenShown:(NSPanel *)panel {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSScreen *screen = NSScreen.mainScreen;
        NSRect visibleFrame = screen.visibleFrame;
        NSRect panelFrame = panel.frame;
        CGFloat margin = 24.0;
        CGFloat statusItemCenterX = NSMidX(self.statusItem.button.window.frame);
        panelFrame.origin.x = MIN(MAX(NSMinX(visibleFrame) + margin, statusItemCenterX - (panelFrame.size.width / 2.0)), NSMaxX(visibleFrame) - panelFrame.size.width - margin);
        panelFrame.origin.y = NSMaxY(visibleFrame) - panelFrame.size.height - margin;
        [panel setFrame:panelFrame display:YES animate:NO];
    });
}

- (void)saveNote:(id)sender {
    NSString *body = [[self plainBodyText] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSArray<NSDictionary *> *visibleImages = [self visiblePendingImages];
    NSString *destination = [self selectedSaveDestination];
    NSString *reminderTitle = [self reminderTitleForBody:body];
    if (([destination isEqualToString:SaveDestinationAppleReminders] && reminderTitle.length == 0) || (body.length == 0 && visibleImages.count == 0)) {
        NSBeep();
        return;
    }

    if ([destination isEqualToString:SaveDestinationAppleReminders]) {
        [self createAppleReminderWithTitle:reminderTitle completion:^(BOOL saved, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (saved) {
                    [self completeSuccessfulSaveWithTitle:@"Saved to Apple Reminders" informativeText:reminderTitle];
                } else {
                    [self showErrorWithTitle:@"Couldn’t save to Apple Reminders" message:error.localizedDescription ?: @"Unknown error."];
                }
            });
        }];
        return;
    }

    NSError *error = nil;
    BOOL saved = [destination isEqualToString:SaveDestinationAppleNotes] ? [self createAppleNoteWithBody:body images:visibleImages error:&error] : [self appendEntryWithBody:body images:visibleImages error:&error];
    if (saved) {
        NSString *notificationTitle = [destination isEqualToString:SaveDestinationAppleNotes] ? @"Saved to Apple Notes" : @"Saved to Markdown";
        NSString *informativeText = [destination isEqualToString:SaveDestinationAppleNotes] ? [self appleNoteTitleForBody:body images:visibleImages] : [self targetDescription];
        [self completeSuccessfulSaveWithTitle:notificationTitle informativeText:informativeText];
    } else {
        NSString *title = [destination isEqualToString:SaveDestinationAppleNotes] ? @"Couldn’t save to Apple Notes" : @"Couldn’t save to Markdown";
        [self showErrorWithTitle:title message:error.localizedDescription ?: @"Unknown error."];
    }
}

- (void)completeSuccessfulSaveWithTitle:(NSString *)title informativeText:(NSString *)informativeText {
    [self.window close];
    [self.pendingImages removeAllObjects];
    NSUserNotification *notification = [NSUserNotification new];
    notification.title = title;
    notification.informativeText = informativeText;
    [[NSUserNotificationCenter defaultUserNotificationCenter] deliverNotification:notification];
}

- (NSString *)plainBodyText {
    NSMutableString *body = [self.textView.string mutableCopy] ?: [NSMutableString string];
    NSString *placeholder = [NSString stringWithCharacters:&ImagePreviewPlaceholderCharacter length:1];
    [body replaceOccurrencesOfString:placeholder withString:@"" options:0 range:NSMakeRange(0, body.length)];
    return body;
}

- (NSArray<NSDictionary *> *)visiblePendingImages {
    NSSet<NSString *> *visibleImageIDs = [self visibleImageIDs];
    NSMutableArray<NSDictionary *> *visibleImages = [NSMutableArray array];
    for (NSDictionary *imageInfo in self.pendingImages) {
        NSString *imageID = imageInfo[@"id"];
        if (imageID && [visibleImageIDs containsObject:imageID]) [visibleImages addObject:imageInfo];
    }
    return visibleImages;
}

- (NSSet<NSString *> *)visibleImageIDs {
    NSMutableSet<NSString *> *imageIDs = [NSMutableSet set];
    NSAttributedString *text = self.textView.textStorage;
    [text enumerateAttribute:NSAttachmentAttributeName inRange:NSMakeRange(0, text.length) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (![value isKindOfClass:NSTextAttachment.class]) return;
        NSString *imageID = [self.attachmentImageIDs objectForKey:value];
        if (imageID) [imageIDs addObject:imageID];
    }];
    return imageIDs;
}

- (NSUInteger)visibleImageCount {
    return [self visiblePendingImages].count;
}

- (void)textDidChange:(NSNotification *)notification {
    [self.textView resetCaptureStyle];
    [self updateTargetControls];
}

- (void)textViewDidChangeSelection:(NSNotification *)notification {
    // AppKit derives typing attributes from the selection, including attachments.
    [self.textView resetCaptureTypingAttributes];
}

- (void)refocusCaptureWindow {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSApp activateIgnoringOtherApps:YES];
        [self.window makeKeyAndOrderFront:nil];
        [self.window makeFirstResponder:self.textView];
    });
}

- (void)updateTargetControls {
    NSString *path = [NSUserDefaults.standardUserDefaults stringForKey:MarkdownFilePathKey];
    NSString *recordingsFolderPath = [NSUserDefaults.standardUserDefaults stringForKey:RecordingsFolderPathKey];
    NSString *destination = [self selectedSaveDestination];
    if ([destination isEqualToString:SaveDestinationAppleNotes]) {
        [self.destinationPopUp selectItemWithTitle:@"Apple Notes"];
    } else if ([destination isEqualToString:SaveDestinationAppleReminders]) {
        [self.destinationPopUp selectItemWithTitle:@"Apple Reminders"];
    } else {
        [self.destinationPopUp selectItemWithTitle:@"Write to File"];
    }
    NSString *targetTitle = path.length > 0 ? [NSString stringWithFormat:@"Default Note File: %@", path.lastPathComponent] : @"Default Note File: None";
    self.openNotesFolderMenuItem.enabled = path.length > 0 && [NSFileManager.defaultManager fileExistsAtPath:path];
    self.openNotesFolderMenuItem.toolTip = path.length > 0 ? path : @"Choose a default note file in Settings first.";
    self.markdownTargetMenuItem.title = targetTitle;
    self.markdownTargetMenuItem.toolTip = path.length > 0 ? path : @"Click to choose the default Markdown file.";
    NSString *recordingsFolderTitle = recordingsFolderPath.length > 0 ? [NSString stringWithFormat:@"Recordings Folder: %@", recordingsFolderPath.lastPathComponent] : @"Recordings Folder: None";
    self.recordingsFolderMenuItem.title = recordingsFolderTitle;
    self.recordingsFolderMenuItem.toolTip = recordingsFolderPath.length > 0 ? recordingsFolderPath : @"Click to choose where recordings are saved.";
    NSString *lastRecordingPath = [NSUserDefaults.standardUserDefaults stringForKey:LastRecordingFolderPathKey];
    BOOL hasRecording = lastRecordingPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:lastRecordingPath];
    self.openRecordingFolderMenuItem.enabled = hasRecording || recordingsFolderPath.length > 0;
    self.openRecordingFolderMenuItem.toolTip = hasRecording ? lastRecordingPath : (recordingsFolderPath.length > 0 ? [recordingsFolderPath stringByAppendingPathComponent:@"recordings"] : @"Record audio first, or choose where recordings are saved.");
    NSString *transcriptPath = [NSUserDefaults.standardUserDefaults stringForKey:LastTranscriptFilePathKey];
    BOOL hasTranscript = transcriptPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:transcriptPath];
    self.openTranscriptFolderMenuItem.enabled = hasTranscript;
    self.openTranscriptFolderMenuItem.toolTip = hasTranscript ? transcriptPath : @"Transcribe an audio or video file first.";
}

- (NSString *)selectedSaveDestination {
    NSString *destination = [NSUserDefaults.standardUserDefaults stringForKey:SaveDestinationKey];
    if ([destination isEqualToString:SaveDestinationAppleNotes]) return SaveDestinationAppleNotes;
    if ([destination isEqualToString:SaveDestinationAppleReminders]) return SaveDestinationAppleReminders;
    return SaveDestinationMarkdown;
}

- (NSString *)reminderTitleForBody:(NSString *)body {
    NSArray<NSString *> *parts = [body componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSString *> *cleanParts = [NSMutableArray array];
    for (NSString *part in parts) {
        if (part.length > 0) [cleanParts addObject:part];
    }
    return [cleanParts componentsJoinedByString:@" "];
}

- (void)refreshEventStore {
    self.eventStore = [EKEventStore new];
}

- (void)createAppleReminderWithTitle:(NSString *)title completion:(void (^)(BOOL saved, NSError *error))completion {
    if (!self.eventStore) [self refreshEventStore];

    void (^saveReminder)(void) = ^{
        [self refreshEventStore];
        EKCalendar *calendar = [self.eventStore defaultCalendarForNewReminders];
        if (!calendar) {
            NSError *error = [NSError errorWithDomain:@"Notie" code:6 userInfo:@{NSLocalizedDescriptionKey: @"No default Reminders list is available."}];
            completion(NO, error);
            return;
        }

        EKReminder *reminder = [EKReminder reminderWithEventStore:self.eventStore];
        reminder.title = title;
        reminder.calendar = calendar;
        NSError *error = nil;
        BOOL saved = [self.eventStore saveReminder:reminder commit:YES error:&error];
        completion(saved, error);
    };

    EKAuthorizationStatus status = [EKEventStore authorizationStatusForEntityType:EKEntityTypeReminder];
    BOOL hasAccess = NO;
    if (@available(macOS 14.0, *)) {
        hasAccess = status == EKAuthorizationStatusFullAccess || status == EKAuthorizationStatusWriteOnly;
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        hasAccess = status == EKAuthorizationStatusAuthorized;
#pragma clang diagnostic pop
    }

    if (hasAccess) {
        saveReminder();
        return;
    }

    if (status == EKAuthorizationStatusDenied || status == EKAuthorizationStatusRestricted) {
        NSError *error = [NSError errorWithDomain:@"Notie" code:7 userInfo:@{NSLocalizedDescriptionKey: @"Notie does not have permission to add reminders. Allow Reminders access in System Settings."}];
        completion(NO, error);
        return;
    }

    EKEventStoreRequestAccessCompletionHandler requestCompletion = ^(BOOL granted, NSError *error) {
        if (!granted) {
            NSError *permissionError = error ?: [NSError errorWithDomain:@"Notie" code:8 userInfo:@{NSLocalizedDescriptionKey: @"Notie does not have permission to add reminders. Allow Reminders access in System Settings."}];
            completion(NO, permissionError);
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshEventStore];
            saveReminder();
        });
    };

    if (@available(macOS 14.0, *)) {
        [self.eventStore requestFullAccessToRemindersWithCompletion:requestCompletion];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [self.eventStore requestAccessToEntityType:EKEntityTypeReminder completion:requestCompletion];
#pragma clang diagnostic pop
    }
}

- (BOOL)createAppleNoteWithBody:(NSString *)body images:(NSArray<NSDictionary *> *)images error:(NSError **)outError {
    NSString *title = [self appleNoteTitleForBody:body images:images];
    NSString *html = [self appleNoteHTMLForBody:body];
    BOOL hasBodyText = [[body stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] length] > 0;
    NSString *scriptTitle = hasBodyText ? nil : title;
    NSError *attachmentError = nil;
    NSArray<NSURL *> *attachmentURLs = [self appleNoteAttachmentURLsForImages:images error:&attachmentError];
    if (!attachmentURLs && images.count > 0) {
        if (outError) *outError = attachmentError;
        return NO;
    }

    NSString *scriptSource = [self appleNoteScriptSourceWithTitle:scriptTitle html:html attachmentURLs:attachmentURLs includeDefaultFolder:YES];
    NSAppleScript *script = [[NSAppleScript alloc] initWithSource:scriptSource];
    NSDictionary *errorInfo = nil;
    [script executeAndReturnError:&errorInfo];
    if (!errorInfo || [self appleScriptErrorLooksLikeCompletedSave:errorInfo]) {
        [self removeAppleNoteTemporaryAttachments:attachmentURLs];
        return YES;
    }

    NSInteger errorNumber = [errorInfo[NSAppleScriptErrorNumber] integerValue];
    if (errorNumber != -1728 && errorNumber != -10004) {
        [self removeAppleNoteTemporaryAttachments:attachmentURLs];
        if (outError) *outError = [self errorFromAppleScriptErrorInfo:errorInfo fallback:@"Apple Notes could not create the note."];
        return NO;
    }

    NSString *fallbackSource = [self appleNoteScriptSourceWithTitle:scriptTitle html:html attachmentURLs:attachmentURLs includeDefaultFolder:NO];
    NSAppleScript *fallbackScript = [[NSAppleScript alloc] initWithSource:fallbackSource];
    NSDictionary *fallbackErrorInfo = nil;
    [fallbackScript executeAndReturnError:&fallbackErrorInfo];
    [self removeAppleNoteTemporaryAttachments:attachmentURLs];
    if (!fallbackErrorInfo || [self appleScriptErrorLooksLikeCompletedSave:fallbackErrorInfo]) return YES;
    if (outError) *outError = [self errorFromAppleScriptErrorInfo:fallbackErrorInfo fallback:@"Apple Notes could not create the note."];
    return NO;
}

- (BOOL)appleScriptErrorLooksLikeCompletedSave:(NSDictionary *)errorInfo {
    NSInteger errorNumber = [errorInfo[NSAppleScriptErrorNumber] integerValue];
    if (errorNumber == -1712) return YES;
    NSString *message = [errorInfo[NSAppleScriptErrorMessage] lowercaseString] ?: @"";
    return [message containsString:@"user canceled"] || [message containsString:@"handler failed"];
}

- (NSError *)errorFromAppleScriptErrorInfo:(NSDictionary *)errorInfo fallback:(NSString *)fallback {
    NSString *message = errorInfo[NSAppleScriptErrorMessage] ?: fallback;
    NSInteger code = [errorInfo[NSAppleScriptErrorNumber] integerValue];
    return [NSError errorWithDomain:@"Notie" code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

- (NSString *)appleNoteTitleForBody:(NSString *)body images:(NSArray<NSDictionary *> *)images {
    NSArray<NSString *> *lines = [body componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSString *line in lines) {
        NSString *trimmedLine = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmedLine.length > 0) return [self truncatedString:trimmedLine maximumLength:80];
    }
    if (images.count == 1) return @"Notie image";
    if (images.count > 1) return [NSString stringWithFormat:@"Notie images (%lu)", (unsigned long)images.count];
    return @"Notie note";
}

- (NSString *)appleNoteHTMLForBody:(NSString *)body {
    NSMutableString *html = [NSMutableString stringWithString:@"<html><body>"];
    NSString *trimmedBody = [body stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmedBody.length > 0) {
        NSArray<NSString *> *paragraphs = [trimmedBody componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
        for (NSString *paragraph in paragraphs) {
            NSString *trimmedParagraph = [paragraph stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmedParagraph.length == 0) continue;
            [html appendFormat:@"<p>%@</p>", [self htmlEscapedString:trimmedParagraph]];
        }
    }
    [html appendString:@"</body></html>"];
    return html;
}

- (NSString *)appleNoteScriptSourceWithTitle:(NSString *)title html:(NSString *)html attachmentURLs:(NSArray<NSURL *> *)attachmentURLs includeDefaultFolder:(BOOL)includeDefaultFolder {
    NSMutableString *script = [NSMutableString stringWithString:@"tell application \"Notes\"\nwith timeout of 120 seconds\n"];
    NSString *target = includeDefaultFolder ? @" at folder \"Notes\" of default account" : @"";
    if (title.length > 0) {
        [script appendFormat:@"set createdNote to make new note%@ with properties {name:%@, body:%@}\n", target, [self appleScriptLiteralForString:title], [self appleScriptLiteralForString:html]];
    } else {
        [script appendFormat:@"set createdNote to make new note%@ with properties {body:%@}\n", target, [self appleScriptLiteralForString:html]];
    }
    if (attachmentURLs.count > 0) {
        [script appendString:@"tell createdNote\n"];
        for (NSURL *attachmentURL in attachmentURLs) {
            [script appendFormat:@"make new attachment at end of attachments with data (POSIX file %@)\n", [self appleScriptLiteralForString:attachmentURL.path ?: @""]];
        }
        [script appendString:@"end tell\n"];
    }
    [script appendString:@"end timeout\nend tell"];
    return script;
}

- (NSArray<NSURL *> *)appleNoteAttachmentURLsForImages:(NSArray<NSDictionary *> *)images error:(NSError **)outError {
    if (images.count == 0) return @[];

    NSFileManager *fileManager = NSFileManager.defaultManager;
    NSString *directoryName = [NSString stringWithFormat:@"notie-notes-%@", NSUUID.UUID.UUIDString];
    NSURL *directoryURL = [self appleNoteAttachmentStagingRootURL];
    directoryURL = [directoryURL URLByAppendingPathComponent:directoryName isDirectory:YES];
    if (![fileManager createDirectoryAtURL:directoryURL withIntermediateDirectories:YES attributes:nil error:outError]) {
        return nil;
    }

    NSMutableArray<NSURL *> *attachmentURLs = [NSMutableArray arrayWithCapacity:images.count];
    for (NSDictionary *imageInfo in images) {
        NSURL *savedURL = [self savePendingImage:imageInfo toDirectory:directoryURL fileManager:fileManager error:outError];
        if (!savedURL) {
            [self removeAppleNoteTemporaryAttachments:attachmentURLs];
            [fileManager removeItemAtURL:directoryURL error:nil];
            return nil;
        }
        [attachmentURLs addObject:savedURL];
    }
    return attachmentURLs;
}

- (NSURL *)appleNoteAttachmentStagingRootURL {
    NSArray<NSURL *> *urls = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask];
    NSURL *cachesURL = urls.firstObject ?: [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    return [[cachesURL URLByAppendingPathComponent:@"Notie" isDirectory:YES] URLByAppendingPathComponent:@"AppleNotesAttachments" isDirectory:YES];
}

- (void)removeAppleNoteTemporaryAttachments:(NSArray<NSURL *> *)attachmentURLs {
    if (attachmentURLs.count == 0) return;
    NSURL *directoryURL = attachmentURLs.firstObject.URLByDeletingLastPathComponent;
    [NSFileManager.defaultManager removeItemAtURL:directoryURL error:nil];
}

- (NSString *)appleNotesDescription {
    NSUInteger imageCount = [self visibleImageCount];
    if (imageCount == 1) return @"New Apple note • 1 image name";
    if (imageCount > 1) return [NSString stringWithFormat:@"New Apple note • %lu image names", (unsigned long)imageCount];
    return @"New Apple note";
}

- (NSString *)truncatedString:(NSString *)string maximumLength:(NSUInteger)maximumLength {
    if (string.length <= maximumLength) return string;
    return [[string substringToIndex:maximumLength - 1] stringByAppendingString:@"…"];
}

- (NSString *)htmlEscapedString:(NSString *)string {
    NSMutableString *escaped = [string mutableCopy] ?: [NSMutableString string];
    [escaped replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, escaped.length)];
    return escaped;
}

- (NSString *)appleScriptLiteralForString:(NSString *)string {
    NSMutableString *literal = [NSMutableString stringWithString:@"\""];
    NSArray<NSString *> *parts = [string componentsSeparatedByString:@"\""];
    for (NSUInteger index = 0; index < parts.count; index++) {
        NSString *part = parts[index];
        NSMutableString *escapedPart = [part mutableCopy] ?: [NSMutableString string];
        [escapedPart replaceOccurrencesOfString:@"\\" withString:@"\\\\" options:0 range:NSMakeRange(0, escapedPart.length)];
        [literal appendString:escapedPart];
        if (index + 1 < parts.count) [literal appendString:@"\\\""];
    }
    [literal appendString:@"\""];
    return literal;
}

- (BOOL)appendEntryWithBody:(NSString *)body images:(NSArray<NSDictionary *> *)images error:(NSError **)outError {
    NSURL *fileURL = [self markdownFileURLWithError:outError];
    if (!fileURL) return NO;

    BOOL hasSecurityScope = [fileURL startAccessingSecurityScopedResource];
    BOOL isDirectory = NO;
    NSFileManager *fileManager = NSFileManager.defaultManager;
    if (![fileManager fileExistsAtPath:fileURL.path isDirectory:&isDirectory]) {
        [fileManager createFileAtPath:fileURL.path contents:nil attributes:nil];
    }
    if (isDirectory) {
        if (hasSecurityScope) [fileURL stopAccessingSecurityScopedResource];
        if (outError) *outError = [NSError errorWithDomain:@"Notie" code:3 userInfo:@{NSLocalizedDescriptionKey: @"The selected Markdown target is a folder, not a file."}];
        return NO;
    }

    NSMutableArray<NSString *> *imagePaths = [NSMutableArray array];
    if (images.count > 0) {
        NSURL *assetsDirectory = [self assetsDirectoryForMarkdownURL:fileURL];
        if (![fileManager fileExistsAtPath:assetsDirectory.path]) {
            if (![fileManager createDirectoryAtURL:assetsDirectory withIntermediateDirectories:YES attributes:nil error:outError]) {
                if (hasSecurityScope) [fileURL stopAccessingSecurityScopedResource];
                return NO;
            }
        }
        for (NSDictionary *imageInfo in images) {
            NSURL *savedURL = [self savePendingImage:imageInfo toDirectory:assetsDirectory fileManager:fileManager error:outError];
            if (!savedURL) {
                if (hasSecurityScope) [fileURL stopAccessingSecurityScopedResource];
                return NO;
            }
            [imagePaths addObject:[self markdownPathForImageURL:savedURL relativeToMarkdownURL:fileURL]];
        }
    }

    NSFileHandle *fileHandle = [NSFileHandle fileHandleForWritingToURL:fileURL error:outError];
    if (!fileHandle) {
        if (hasSecurityScope) [fileURL stopAccessingSecurityScopedResource];
        return NO;
    }

    @try {
        [fileHandle seekToEndOfFile];
        unsigned long long length = fileHandle.offsetInFile;
        NSString *entry = [self markdownBulletForBody:body imagePaths:imagePaths needsLeadingNewline:(length > 0)];
        NSData *data = [entry dataUsingEncoding:NSUTF8StringEncoding];
        [fileHandle writeData:data];
        [fileHandle closeFile];
    } @catch (NSException *exception) {
        [fileHandle closeFile];
        if (hasSecurityScope) [fileURL stopAccessingSecurityScopedResource];
        if (outError) *outError = [NSError errorWithDomain:@"Notie" code:4 userInfo:@{NSLocalizedDescriptionKey: exception.reason ?: @"The Markdown file could not be written."}];
        return NO;
    }

    if (hasSecurityScope) [fileURL stopAccessingSecurityScopedResource];
    return YES;
}

- (NSURL *)assetsDirectoryForMarkdownURL:(NSURL *)markdownURL {
    NSString *baseName = markdownURL.URLByDeletingPathExtension.lastPathComponent ?: @"notie";
    return [markdownURL.URLByDeletingLastPathComponent URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-assets", baseName] isDirectory:YES];
}

- (NSURL *)savePendingImage:(NSDictionary *)imageInfo toDirectory:(NSURL *)directoryURL fileManager:(NSFileManager *)fileManager error:(NSError **)outError {
    NSString *preferredName = imageInfo[@"name"] ?: @"image.png";
    NSURL *destinationURL = [self uniqueURLInDirectory:directoryURL preferredFilename:preferredName fileManager:fileManager];

    NSURL *sourceURL = imageInfo[@"url"];
    if (sourceURL) {
        if ([fileManager copyItemAtURL:sourceURL toURL:destinationURL error:outError]) return destinationURL;
        return nil;
    }

    NSImage *image = imageInfo[@"image"];
    CGImageRef cgImage = [image CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cgImage) {
        if (outError) *outError = [NSError errorWithDomain:@"Notie" code:5 userInfo:@{NSLocalizedDescriptionKey: @"The pasted image could not be converted to PNG."}];
        return nil;
    }
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:cgImage];
    NSData *pngData = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (![pngData writeToURL:destinationURL options:NSDataWritingAtomic error:outError]) return nil;
    return destinationURL;
}

- (NSURL *)uniqueURLInDirectory:(NSURL *)directoryURL preferredFilename:(NSString *)preferredName fileManager:(NSFileManager *)fileManager {
    NSString *baseName = preferredName.stringByDeletingPathExtension.length > 0 ? preferredName.stringByDeletingPathExtension : @"image";
    NSString *extensionSuffix = preferredName.pathExtension.length > 0 ? [@"." stringByAppendingString:preferredName.pathExtension] : @"";
    NSURL *candidate = [directoryURL URLByAppendingPathComponent:[baseName stringByAppendingString:extensionSuffix]];
    NSUInteger suffix = 2;
    while ([fileManager fileExistsAtPath:candidate.path]) {
        candidate = [directoryURL URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%lu%@", baseName, (unsigned long)suffix, extensionSuffix]];
        suffix++;
    }
    return candidate;
}

- (NSString *)markdownPathForImageURL:(NSURL *)imageURL relativeToMarkdownURL:(NSURL *)markdownURL {
    NSString *directoryName = imageURL.URLByDeletingLastPathComponent.lastPathComponent ?: @"";
    NSString *fileName = imageURL.lastPathComponent ?: @"image.png";
    return [NSString stringWithFormat:@"%@/%@", [self percentEncodedPathComponent:directoryName], [self percentEncodedPathComponent:fileName]];
}

- (NSString *)percentEncodedPathComponent:(NSString *)component {
    NSString *encoded = [component stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    return encoded ?: component;
}

- (NSString *)timestampString {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateFormat = @"yyyyMMdd-HHmmss";
    return [formatter stringFromDate:NSDate.date];
}

- (NSString *)markdownBulletForBody:(NSString *)body imagePaths:(NSArray<NSString *> *)imagePaths needsLeadingNewline:(BOOL)needsLeadingNewline {
    NSArray<NSString *> *lines = [body componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    NSMutableArray<NSString *> *cleanLines = [NSMutableArray array];
    for (NSString *line in lines) {
        NSString *trimmedLine = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (trimmedLine.length > 0) [cleanLines addObject:trimmedLine];
    }
    NSString *joinedBody = [cleanLines componentsJoinedByString:@" "];
    NSString *prefix = needsLeadingNewline ? @"\n" : @"";
    NSMutableString *entry = [NSMutableString stringWithString:prefix];
    if (joinedBody.length > 0) {
        [entry appendFormat:@"- %@\n", joinedBody];
        for (NSString *path in imagePaths) [entry appendFormat:@"  ![](%@)\n", path];
    } else if (imagePaths.count > 0) {
        [entry appendFormat:@"- ![](%@)\n", imagePaths.firstObject];
        for (NSUInteger index = 1; index < imagePaths.count; index++) [entry appendFormat:@"  ![](%@)\n", imagePaths[index]];
    } else {
        [entry appendString:@"- \n"];
    }
    return entry;
}

- (NSURL *)markdownFileURLWithError:(NSError **)outError {
    NSData *bookmark = [NSUserDefaults.standardUserDefaults objectForKey:MarkdownFileBookmarkKey];
    if (bookmark) {
        BOOL stale = NO;
        NSError *error = nil;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:NSURLBookmarkResolutionWithSecurityScope relativeToURL:nil bookmarkDataIsStale:&stale error:&error];
        if (url && !stale) return url;
    }

    NSString *path = [NSUserDefaults.standardUserDefaults stringForKey:MarkdownFilePathKey];
    if (path.length > 0) return [NSURL fileURLWithPath:path];

    if (outError) *outError = [NSError errorWithDomain:@"Notie" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Choose a Markdown file first."}];
    return nil;
}

- (NSURL *)recordingsFolderURLWithError:(NSError **)outError {
    NSData *bookmark = [NSUserDefaults.standardUserDefaults objectForKey:RecordingsFolderBookmarkKey];
    if (bookmark) {
        BOOL stale = NO;
        NSError *error = nil;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:NSURLBookmarkResolutionWithSecurityScope relativeToURL:nil bookmarkDataIsStale:&stale error:&error];
        if (url && !stale) return url;
        if (outError) *outError = error ?: [NSError errorWithDomain:@"Notie" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Select the recordings folder again."}];
        return nil;
    }

    if (outError) *outError = [NSError errorWithDomain:@"Notie" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Choose a recordings folder first."}];
    return nil;
}

- (NSURL *)currentMarkdownFileURL {
    NSString *path = [NSUserDefaults.standardUserDefaults stringForKey:MarkdownFilePathKey];
    if (path.length == 0) return nil;
    return [NSURL fileURLWithPath:path];
}

- (NSURL *)currentRecordingsFolderURL {
    NSString *path = [NSUserDefaults.standardUserDefaults stringForKey:RecordingsFolderPathKey];
    if (path.length == 0) return nil;
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

- (NSString *)targetDescription {
    NSString *path = [NSUserDefaults.standardUserDefaults stringForKey:MarkdownFilePathKey];
    if (path.length == 0) return @"No Markdown file selected.";
    NSString *filename = path.lastPathComponent.length > 0 ? path.lastPathComponent : path;
    NSUInteger imageCount = [self visibleImageCount];
    if (imageCount == 1) return [NSString stringWithFormat:@"%@ • 1 image", filename];
    if (imageCount > 1) return [NSString stringWithFormat:@"%@ • %lu images", filename, (unsigned long)imageCount];
    return filename;
}

- (void)showErrorWithTitle:(NSString *)title message:(NSString *)message {
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = message;
    alert.alertStyle = NSAlertStyleWarning;
    [alert runModal];
}

- (void)closeWindow:(id)sender { [self.window close]; }
- (void)quit:(id)sender { [NSApp terminate:nil]; }
@end

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        if ([NSProcessInfo.processInfo.arguments containsObject:@"--test-drawing"]) {
            if (!NSProcessInfo.processInfo.environment[@"NOTIE_DRAWING_DIRECTORY"].length) {
                fprintf(stderr, "Set NOTIE_DRAWING_DIRECTORY to a temporary directory for tests.\n");
                return 2;
            }
            BOOL passed = NotieRunDrawingTests();
            puts(passed ? "Drawing lifecycle checks passed" : "Drawing lifecycle checks failed");
            return passed ? 0 : 1;
        }
        NSApplication *app = [NSApplication sharedApplication];
        AppDelegate *delegate = [AppDelegate new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
