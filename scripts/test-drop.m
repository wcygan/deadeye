// Real AppKit window and private pasteboard, with direct drag callbacks.
// Finder routing, the Blood event loop and demo parsing still need a live check.
#import <AppKit/AppKit.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern void deye_documents(void);
extern uint64_t deye_setup(uint64_t host);
extern uint64_t deye_hovering(void);
extern uint64_t deye_drop(uint8_t *out, size_t capacity);

#define CHECK(...) do { \
    if (!(__VA_ARGS__)) [NSException raise:@"DropTest" format:@"Line %d failed (%s)", __LINE__, #__VA_ARGS__]; \
} while (0)

// The host handle in this executable is a borrowed pointer to our own window.
void *blood_mac_nswindow(uint64_t host) { return (void *)(uintptr_t)host; }

@interface TestView : NSView
@end
@implementation TestView
- (BOOL)acceptsFirstResponder { return YES; }
@end

// Supply only the NSDraggingInfo selectors used by the destination.
@interface TestDrag : NSObject
@property(nonatomic, strong) NSPasteboard *draggingPasteboard;
@end
@implementation TestDrag
- (NSDragOperation)draggingSourceOperationMask { return NSDragOperationCopy; }
@end

static void expectPath(NSURL *url) {
    NSData *expected = [url.path dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t buffer[16385];
    memset(buffer, 0xa5, sizeof(buffer));
    CHECK(expected.length > 0 && expected.length < sizeof(buffer));
    // A short read must leave the queued path intact for a retry.
    CHECK(deye_drop(buffer, expected.length - 1) == 0);
    CHECK(buffer[0] == 0xa5);
    CHECK(deye_drop(buffer, expected.length) == expected.length);
    CHECK(memcmp(buffer, expected.bytes, expected.length) == 0);
    CHECK(buffer[expected.length] == 0xa5);
}

static void deliver(NSView *root, id<NSDraggingInfo> drag) {
    CHECK([root draggingEntered:drag] == NSDragOperationCopy && deye_hovering());
    // AppKit's inherited draggingUpdated: requires a live drag session.
    if ([root respondsToSelector:@selector(prepareForDragOperation:)]) {
        CHECK([root prepareForDragOperation:drag]);
    }
    CHECK([root performDragOperation:drag] && !deye_hovering());
    if ([root respondsToSelector:@selector(concludeDragOperation:)]) {
        [root concludeDragOperation:drag];
    }
    [root draggingEnded:drag];
    CHECK(!deye_hovering());
}

static void exerciseDrops(NSView *root, NSPasteboard *board, NSURL *file, NSURL *folder) {
    TestDrag *source = [TestDrag new];
    source.draggingPasteboard = board;
    id<NSDraggingInfo> drag = (id)source;
    NSURL *web = [NSURL URLWithString:@"https://example.invalid/replay.dem"];
    uint8_t buffer[16384];
    CHECK(!deye_hovering() && deye_drop(buffer, sizeof(buffer)) == 0);
    for (id unsupported in @[@"some text", web]) {
        [board clearContents];
        CHECK([board writeObjects:@[unsupported]]);
        CHECK([root draggingEntered:drag] == NSDragOperationNone);
        CHECK(!deye_hovering() && ![root performDragOperation:drag]);
        CHECK(deye_drop(buffer, sizeof(buffer)) == 0);
    }

    [board clearContents];
    CHECK([board writeObjects:@[file, web, folder]]);
    CHECK([root draggingEntered:drag] == NSDragOperationCopy && deye_hovering());
    [root draggingExited:drag];
    CHECK(!deye_hovering() && deye_drop(buffer, sizeof(buffer)) == 0);
    CHECK([root draggingEntered:drag] == NSDragOperationCopy && deye_hovering());
    [root draggingEnded:drag];
    CHECK(!deye_hovering() && deye_drop(buffer, sizeof(buffer)) == 0);

    deliver(root, drag);
    [board clearContents];
    CHECK([board writeObjects:@[file]]);
    deliver(root, drag);
    [board clearContents];
    // Keep the order within and across drops, excluding the web URL.
    expectPath(file);
    expectPath(folder);
    expectPath(file);
    CHECK(deye_drop(buffer, sizeof(buffer)) == 0);
}

// Exercise the private event queue in this test process. The events are
// removed here and are never sent to a window or to another application.
static void checkKeyBatches(NSWindow *window) {
    NSString *text = @"Check the flash timing and the gap to the next defender.";
    NSEventType sequence[] = {NSEventTypeKeyDown, NSEventTypeKeyUp};
    for (NSUInteger i = 0; i < text.length; ++i) {
        NSString *ch = [text substringWithRange:NSMakeRange(i, 1)];
        for (int j = 0; j < 2; ++j) {
            NSEvent *event = [NSEvent keyEventWithType:sequence[j] location:NSZeroPoint modifierFlags:0
                timestamp:0 windowNumber:window.windowNumber context:nil characters:ch
                charactersIgnoringModifiers:ch isARepeat:NO keyCode:0];
            CHECK(event.window == window);
            [NSApp postEvent:event atStart:NO];
        }
    }
    NSUInteger i = 0;
    for (NSUInteger batch = 0; batch < 100 && i < text.length * 2; ++batch) {
        NSUInteger keys = 0;
        NSEvent *event;
        while ((event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantPast
                              inMode:NSDefaultRunLoopMode dequeue:YES])) {
            if (event.type != NSEventTypeKeyDown && event.type != NSEventTypeKeyUp) continue;
            CHECK(event.type == sequence[i % 2]);
            CHECK([event.characters isEqualToString:[text substringWithRange:NSMakeRange(i / 2, 1)]]);
            if (event.type == NSEventTypeKeyDown) ++keys;
            ++i;
        }
        CHECK(keys <= 16);
    }
    CHECK(i == text.length * 2);
}

static void checkBridge(NSPasteboard *board, NSURL *file, NSURL *folder) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(-10000, -10000, 640, 480)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    NSView *original = window.contentView;
    original.wantsLayer = YES;
    NSView *back = [[NSView alloc] initWithFrame:original.bounds];
    TestView *front = [[TestView alloc] initWithFrame:original.bounds];
    front.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [original addSubview:back];
    [original addSubview:front];
    NSPoint point = NSMakePoint(300, 200);
    CHECK([window makeFirstResponder:front] && window.firstResponder == front);
    CHECK([original hitTest:point] == front && !window.visible);
    CHECK(deye_setup(0) == 0);
    CHECK(deye_setup((uintptr_t)(__bridge void *)window) == 1);
    NSView *root = window.contentView;
    CHECK([root.registeredDraggedTypes containsObject:NSPasteboardTypeFileURL]);
    CHECK([root.subviews isEqualToArray:@[back, front]]);
    CHECK([root hitTest:point] == front && window.firstResponder == front);
    [window setContentSize:NSMakeSize(800, 600)];
    CHECK([root hitTest:NSMakePoint(730, 530)] == front);
    exerciseDrops(root, board, file, folder);
    checkKeyBatches(window);
    CHECK(window.firstResponder == front && !window.visible);
    [window close];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3) return 2;
        deye_documents();
        [NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyProhibited];
        NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
        @try {
            checkBridge(board, [NSURL fileURLWithPath:@(argv[1]) isDirectory:NO],
                        [NSURL fileURLWithPath:@(argv[2]) isDirectory:YES]);
        } @catch (NSException *e) {
            fprintf(stderr, "%s\n", e.reason.UTF8String);
            return 1;
        } @finally {
            [board releaseGlobally];
        }
        puts("Passed AppKit file and folder drop, hover cancellation, UTF-8 queue, focus, hit testing and rapid key input.");
        return 0;
    }
}
