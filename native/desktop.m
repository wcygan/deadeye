// The Blood UI host owns this window, the Metal view and the event loop.
// AppKit delivers file drops to a registered ancestor of the hit view.
#import <AppKit/AppKit.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

extern void *blood_mac_nswindow(uint64_t host);

// Finder may send its first open-documents event during finishLaunching,
// before the UI host hands the application its window.
static NSMutableArray<NSData *> *documents;
static id launchObserver;
static __weak NSWindow *reviewWindow;

// Blood UI 0.0.19 drains AppKit before it returns to Blood. Its text input
// queue can only retain 16 commits per poll. Yield the nonblocking drain
// after eight key presses, leaving subsequent events (including releases)
// in AppKit, in order. Keep the system's text composition and key handling.
@interface DeadeyeApplication : NSApplication
@end
@implementation DeadeyeApplication {
    NSUInteger _keyCount;
}
- (NSEvent *)nextEventMatchingMask:(NSEventMask)mask untilDate:(NSDate *)date
                            inMode:(NSRunLoopMode)mode dequeue:(BOOL)dequeue {
    BOOL draining = dequeue && mask == NSEventMaskAny && [mode isEqualToString:NSDefaultRunLoopMode];
    if (draining && _keyCount >= 8 && [date isEqualToDate:NSDate.distantPast]) {
        _keyCount = 0;
        return nil;
    }
    NSEvent *event = [super nextEventMatchingMask:mask untilDate:date inMode:mode dequeue:dequeue];
    if (draining) {
        if (!event) _keyCount = 0;
        else if (event.type == NSEventTypeKeyDown && reviewWindow && event.window == reviewWindow) ++_keyCount;
    }
    return event;
}
@end

static void enqueueFile(NSMutableArray<NSData *> *out, NSURL *url) {
    if (!url.isFileURL || !url.path.isAbsolutePath) return;
    NSData *path = [url.path dataUsingEncoding:NSUTF8StringEncoding];
    if (path.length && path.length <= 16384) [out addObject:path];
}

@interface DeadeyeDocuments : NSObject
@end

@implementation DeadeyeDocuments
+ (void)open:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    NSAppleEventDescriptor *items = [event paramDescriptorForKeyword:keyDirectObject];
    for (NSInteger i = 1; i <= items.numberOfItems; ++i) {
        enqueueFile(documents, [items descriptorAtIndex:i].fileURLValue);
    }
    if (items.numberOfItems == 0) enqueueFile(documents, items.fileURLValue);
}
+ (void)install {
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:self
        andSelector:@selector(open:reply:) forEventClass:kCoreEventClass andEventID:kAEOpenDocuments];
}
@end

void deye_documents(void) {
    @autoreleasepool {
        [DeadeyeApplication sharedApplication];
        documents = [NSMutableArray array];
        launchObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSApplicationWillFinishLaunchingNotification object:nil queue:nil
            usingBlock:^(NSNotification *n) { (void)n; [DeadeyeDocuments install]; }];
    }
}

void deye_start_error(const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSAlert *alert = [NSAlert new];
        alert.alertStyle = NSAlertStyleCritical;
        alert.messageText = @"Deadeye couldn’t open";
        alert.informativeText = [[NSString alloc] initWithBytes:bytes length:length
            encoding:NSUTF8StringEncoding] ?: @"Check the application data folder.";
        [alert addButtonWithTitle:@"Close"];
        [alert runModal];
    }
}

@interface DeadeyeDropTarget : NSView
@property(nonatomic,strong) NSMutableArray<NSData *> *paths;
@property(nonatomic) BOOL hovering;
@end

@implementation DeadeyeDropTarget
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    self.hovering = [sender.draggingPasteboard canReadObjectForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    return self.hovering ? NSDragOperationCopy : NSDragOperationNone;
}
- (void)draggingExited:(id<NSDraggingInfo>)sender { self.hovering = NO; }
- (void)draggingEnded:(id<NSDraggingInfo>)sender { self.hovering = NO; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    self.hovering = NO;
    NSArray *urls = [sender.draggingPasteboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
    NSUInteger before = self.paths.count;
    for (NSURL *url in urls) enqueueFile(self.paths, url);
    return self.paths.count != before;
}
@end

static __weak DeadeyeDropTarget *target;

uint64_t deye_setup(uint64_t host) {
    @autoreleasepool {
        NSWindow *window = (__bridge NSWindow *)blood_mac_nswindow(host);
        if (!window) return 0;
        NSView *original = window.contentView;
        NSResponder *responder = window.firstResponder;
        DeadeyeDropTarget *root = [[DeadeyeDropTarget alloc] initWithFrame:original.frame];
        root.wantsLayer = YES;
        root.paths = documents ?: [NSMutableArray array];
        if (launchObserver) {
            [NSNotificationCenter.defaultCenter removeObserver:launchObserver];
            launchObserver = nil;
            [DeadeyeDocuments install];
        }
        // Preserve direct sibling ordering for Blood's hit testing and IME.
        NSArray *views = original.subviews.copy;
        window.contentView = root;
        for (NSView *view in views) [root addSubview:view];
        [root registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        [window makeFirstResponder:responder];
        window.tabbingMode = NSWindowTabbingModeDisallowed;
        window.movableByWindowBackground = NO;
        reviewWindow = window;
        target = root;
        return 1;
    }
}

uint64_t deye_hovering(void) { return target.hovering; }

uint64_t deye_drop(uint8_t *out, size_t capacity) {
    @autoreleasepool {
        NSData *item = target.paths.firstObject;
        if (!item || item.length > capacity) return 0;
        memcpy(out, item.bytes, item.length);
        [target.paths removeObjectAtIndex:0];
        return item.length;
    }
}

// An advisory lock excludes a second editor, including a second CLI import.
// The child worker does not inherit it. The kernel releases it after a crash.
int32_t deye_lock(const uint8_t *bytes, size_t length) {
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
        if (!path.length) return -1;
        umask(0077);
        int fd = open(path.fileSystemRepresentation, O_CREAT|O_RDWR|O_NOFOLLOW|O_CLOEXEC, 0600);
        if (fd < 0) return -1;
        if (flock(fd, LOCK_EX|LOCK_NB) != 0) { close(fd); return -1; }
        return fd;
    }
}
void deye_unlock(int32_t fd) { if (fd >= 0) close(fd); }

uint64_t deye_cwd(uint8_t *out, size_t n) {
    return getcwd((char *)out, n) ? strlen((char *)out) : 0;
}
