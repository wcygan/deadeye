// The Blood UI host owns this window, the Metal view and the event loop.
// AppKit delivers file drops to a registered ancestor of the hit view.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <sys/file.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <time.h>

// Narrow, PII-free resource snapshot aligned with the process CPU clock.
// Bit flags in valid_mask explicitly mark which counters the OS populated.
typedef struct {
    uint64_t user_cpu_ns;
    uint64_t sys_cpu_ns;
    uint64_t process_cpu_ns;
    uint64_t minor_faults;
    uint64_t major_faults;
    uint64_t inblock_ops;
    uint64_t oublock_ops;
    uint64_t voluntary_ctx_switches;
    uint64_t involuntary_ctx_switches;
    uint64_t max_rss_bytes;
    uint32_t valid_mask;
    uint32_t reserved;
} DeyeResourceSnapshot;

uint32_t deye_resource_snapshot(DeyeResourceSnapshot *out) {
    if (!out) return 0;
    *out = (DeyeResourceSnapshot){0};
    uint32_t mask = 0;

    struct timespec t;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &t) == 0) {
        out->process_cpu_ns = (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
        mask |= (1u << 0);
    }

    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) == 0) {
        out->user_cpu_ns = (uint64_t)ru.ru_utime.tv_sec * 1000000000ull + (uint64_t)ru.ru_utime.tv_usec * 1000ull;
        out->sys_cpu_ns = (uint64_t)ru.ru_stime.tv_sec * 1000000000ull + (uint64_t)ru.ru_stime.tv_usec * 1000ull;
        mask |= (1u << 1);
        out->minor_faults = (uint64_t)(ru.ru_minflt >= 0 ? ru.ru_minflt : 0);
        mask |= (1u << 2);
        out->major_faults = (uint64_t)(ru.ru_majflt >= 0 ? ru.ru_majflt : 0);
        mask |= (1u << 3);
        out->inblock_ops = (uint64_t)(ru.ru_inblock >= 0 ? ru.ru_inblock : 0);
        mask |= (1u << 4);
        out->oublock_ops = (uint64_t)(ru.ru_oublock >= 0 ? ru.ru_oublock : 0);
        mask |= (1u << 5);
        out->voluntary_ctx_switches = (uint64_t)(ru.ru_nvcsw >= 0 ? ru.ru_nvcsw : 0);
        mask |= (1u << 6);
        out->involuntary_ctx_switches = (uint64_t)(ru.ru_nivcsw >= 0 ? ru.ru_nivcsw : 0);
        mask |= (1u << 7);
#ifdef __APPLE__
        out->max_rss_bytes = (uint64_t)(ru.ru_maxrss >= 0 ? ru.ru_maxrss : 0);
#else
        out->max_rss_bytes = (uint64_t)(ru.ru_maxrss >= 0 ? ru.ru_maxrss : 0) * 1024ull;
#endif
        mask |= (1u << 8);
    }

    out->valid_mask = mask;
    return mask;
}

// AppKit presentation can block on the display for an entire refresh.
// Preserve wall latency separately from CPU consumed by the UI thread.
uint64_t deye_thread_cpu_ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t) != 0) return 0;
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

uint64_t deye_process_cpu_ns(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &t) != 0) return 0;
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

// Only the CPU brand is queried. Blood checks the exact family and suffix
// before any text can enter a report.
uint64_t deye_cpu_brand(uint8_t *out, size_t capacity) {
    size_t n = capacity;
    if (!out || !n || sysctlbyname("machdep.cpu.brand_string", out, &n, NULL, 0) ||
        n == 0 || n > capacity || out[n - 1] != 0) return 0;
    return n - 1;
}

// The caller owns this read-only file mapping. A best-effort hint never
// changes what is hashed or whether an import may proceed.
static void advise_pages(int32_t fd, const uint8_t *data, size_t start, size_t end) {
    const size_t window = 8u * 1024u * 1024u;
    for (size_t pos = start; pos < end;) {
        size_t n = MIN(end - pos, window);
        struct radvisory adv = { .ra_offset = (off_t)pos, .ra_count = (int)n };
        if (fcntl(fd, F_RDADVISE, &adv) < 0) {
            (void)madvise((void *)(data + pos), end - pos, MADV_WILLNEED);
            return;
        }
        pos += n;
    }
}

// Probe seven interior pages. On a miss, prefetch a bounded prefix
// before the hash and parser streams start. Return zero when done.
uint64_t deye_mmap_begin(int32_t fd, const uint8_t *data, size_t length) {
    const size_t page = (size_t)getpagesize();
    if (length < 8 * page || (uintptr_t)data % page != 0) return 0;
    const size_t pages = length / page;
    for (size_t i = 1; i < 8; ++i) {
        char state = 0;
        if (mincore((void *)(data + (i * pages / 8) * page), page, &state) ||
            !(state & MINCORE_INCORE)) {
            const size_t head = MIN(length, 48u * 1024u * 1024u);
            advise_pages(fd, data, 0, head);
            return head < length ? head : 0;
        }
    }
    return 0;
}

void deye_mmap_finish(int32_t fd, const uint8_t *data, size_t length, uint64_t offset) {
    advise_pages(fd, data, offset, length);
}

// Best-effort APFS extent preallocation for a newly created staging file.
// Reduces extent-tree lock contention when multiple workers write multi-MB
// replay caches concurrently; never affects durability or visibility.
void deye_preallocate(int32_t fd, uint64_t length) {
    if (fd < 0 || length < 65536u || length > (uint64_t)INT64_MAX) return;
    fstore_t fs = {
        .fst_flags = F_ALLOCATEALL,
        .fst_posmode = F_PEOFPOSMODE,
        .fst_offset = 0,
        .fst_length = (off_t)length,
    };
    (void)fcntl(fd, F_PREALLOCATE, &fs);
}

extern void *blood_mac_nswindow(uint64_t host);
typedef void (*DeyeDesktopPostPass)(void *, void *, void *, void *, uint32_t, uint32_t, float);
extern void blood_mac_set_post_pass(uint64_t host, DeyeDesktopPostPass fn, void *context);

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
    NSUInteger _drainEvents;
    uint64_t _drainStartNs;
}
static uint64_t deye_uptime_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}
- (NSEvent *)nextEventMatchingMask:(NSEventMask)mask untilDate:(NSDate *)date
                            inMode:(NSRunLoopMode)mode dequeue:(BOOL)dequeue {
    BOOL draining = dequeue && mask == NSEventMaskAny && [mode isEqualToString:NSDefaultRunLoopMode];
    BOOL nonblocking = draining && [date isEqualToDate:NSDate.distantPast];
    if (nonblocking) {
        if (_keyCount >= 8 || (_drainEvents > 0 && (deye_uptime_ns() - _drainStartNs) >= 4000000ull)) {
            _keyCount = 0;
            _drainEvents = 0;
            _drainStartNs = 0;
            return nil;
        }
        if (_drainEvents == 0) _drainStartNs = deye_uptime_ns();
    } else if (draining) {
        _drainEvents = 0;
        _drainStartNs = 0;
    }
    NSEvent *event = [super nextEventMatchingMask:mask untilDate:date inMode:mode dequeue:dequeue];
    if (draining) {
        if (!event) {
            _keyCount = 0;
            _drainEvents = 0;
            _drainStartNs = 0;
        } else {
            if (nonblocking) ++_drainEvents;
            if (event.type == NSEventTypeKeyDown && reviewWindow && event.window == reviewWindow) ++_keyCount;
        }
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
static __weak CAMetalLayer *metalLayer;
static id occlusionObserver;
static id closeObserver;
static id<MTLCommandBuffer> lastUiCommand;
static uint64_t liveHostHandle;
static BOOL clearedWhileOccluded;
static BOOL needsRedraw;

static id gPlaybackActivity = nil;

static void track_ui_command(void *context, void *device, void *command, void *targetTex,
                             uint32_t width, uint32_t height, float scale) {
    (void)context; (void)device; (void)targetTex; (void)width; (void)height; (void)scale;
    lastUiCommand = (__bridge id<MTLCommandBuffer>)command;
}

static void clear_live_window_hooks(void) {
    if (occlusionObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:occlusionObserver];
        occlusionObserver = nil;
    }
    if (closeObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:closeObserver];
        closeObserver = nil;
    }
    if (liveHostHandle) {
        blood_mac_set_post_pass(liveHostHandle, NULL, NULL);
        liveHostHandle = 0;
    }
    lastUiCommand = nil;
    metalLayer = nil;
    clearedWhileOccluded = NO;
    needsRedraw = NO;
}

static CAMetalLayer *find_metal_layer(NSView *v) {
    if (!v) return nil;
    if ([v.layer isKindOfClass:[CAMetalLayer class]]) return (CAMetalLayer *)v.layer;
    for (CALayer *sl in v.layer.sublayers) {
        if ([sl isKindOfClass:[CAMetalLayer class]]) return (CAMetalLayer *)sl;
    }
    for (NSView *sv in v.subviews) {
        CAMetalLayer *ml = find_metal_layer(sv);
        if (ml) return ml;
    }
    return nil;
}

uint64_t deye_display_period_ns(uint64_t host) {
    @autoreleasepool {
        NSWindow *window = host ? (__bridge NSWindow *)blood_mac_nswindow(host) : nil;
        NSScreen *screen = window ? window.screen : nil;
        if (!screen) screen = [NSScreen mainScreen];
        NSInteger fps = screen ? screen.maximumFramesPerSecond : 60;
        if (fps < 60) fps = 60;
        if (fps > 240) fps = 240;
        return 1000000000ull / (uint64_t)fps;
    }
}

void deye_set_playback_activity(uint64_t active) {
    @autoreleasepool {
        if (active) {
            if (!gPlaybackActivity) {
                gPlaybackActivity = [[NSProcessInfo processInfo]
                    beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep |
                                              NSActivityLatencyCritical)
                                      reason:@"Deadeye live replay playback"];
            }
        } else if (gPlaybackActivity) {
            [[NSProcessInfo processInfo] endActivity:gPlaybackActivity];
            gPlaybackActivity = nil;
            lastUiCommand = nil;
        }
    }
}

uint64_t deye_take_redraw(void) {
    if (!needsRedraw) return 0;
    needsRedraw = NO;
    return 1;
}

void deye_prepare_present(uint64_t host) {
    @autoreleasepool {
        NSWindow *window = reviewWindow;
        if (!window && host) window = (__bridge NSWindow *)blood_mac_nswindow(host);
        CAMetalLayer *ml = metalLayer;
        if (!ml && window) {
            ml = find_metal_layer(window.contentView);
            metalLayer = ml;
        }
        if (!ml) return;
        if (ml.displaySyncEnabled) ml.displaySyncEnabled = NO;
        if (window && !(window.occlusionState & NSWindowOcclusionStateVisible)) {
            // WindowServer stops draining CAImageQueue when a window transitions
            // to occluded. Clearing layer.contents detaches pinned IOSurfaces
            // and draining the prior UI command buffer prevents all 3 drawables
            // from filling the queue and blocking nextDrawable for 1.0 s.
            ml.contents = nil;
            clearedWhileOccluded = YES;
            id<MTLCommandBuffer> prev = lastUiCommand;
            if (prev && prev.status != MTLCommandBufferStatusCompleted &&
                prev.status != MTLCommandBufferStatusError) {
                [prev waitUntilCompleted];
            }
            lastUiCommand = nil;
        } else {
            clearedWhileOccluded = NO;
        }
    }
}

uint64_t deye_setup(uint64_t host) {
    @autoreleasepool {
        NSWindow *window = (__bridge NSWindow *)blood_mac_nswindow(host);
        if (!window) return 0;
        clear_live_window_hooks();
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
        // Deadeye paces frames explicitly to the screen refresh period. Disabling
        // CAMetalLayer displaySync prevents QuartzCore's nextDrawable scanout wait
        // (WindowServer still composites tear-free), and detaching layer contents
        // on occlusion prevents WindowServer's stalled CAImageQueue from blocking
        // nextDrawable for 1.0 s when covered, hidden, or on another Space.
        CAMetalLayer *ml = find_metal_layer(root);
        if (ml) {
            ml.displaySyncEnabled = NO;
            metalLayer = ml;
        }
        liveHostHandle = host;
        blood_mac_set_post_pass(host, track_ui_command, NULL);
        occlusionObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSWindowDidChangeOcclusionStateNotification
                        object:window
                         queue:nil
                    usingBlock:^(NSNotification *n) {
                        NSWindow *w = (NSWindow *)n.object;
                        CAMetalLayer *layer = metalLayer;
                        if (!w || !layer) return;
                        if (!(w.occlusionState & NSWindowOcclusionStateVisible)) {
                            if (gPlaybackActivity || lastUiCommand) {
                                layer.contents = nil;
                                clearedWhileOccluded = YES;
                            }
                        } else if (clearedWhileOccluded) {
                            clearedWhileOccluded = NO;
                            needsRedraw = YES;
                        }
                    }];
        closeObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSWindowWillCloseNotification
                        object:window
                         queue:nil
                    usingBlock:^(NSNotification *n) {
                        (void)n;
                        clear_live_window_hooks();
                    }];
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
