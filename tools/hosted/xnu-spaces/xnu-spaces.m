// SPDX-License-Identifier: GPL-2.0-only
// In the hosted macOS, in the user's session: tells Linux which desktop (Space) is shown and how many there are, and
// moves between them as a trackpad's swipe does, so that a Linux desktop's workspaces and these are one row
// (docs/display.md, "One row of workspaces").
//
//   xnu-spaces [DEVICE]        DEVICE: /dev/xnuchan1, whose other end is Linux's /dev/xnu-chan1 (tools/hosted/xnu-view.py)
//
// Lines of ASCII each way. To Linux:
//   spaces INDEX COUNT         the desktop shown, from 0, and how many there are, full-screen apps' included; when Linux
//                              says hello and at each change
//   denied                     macOS does not let this program post events yet (System Settings, Privacy & Security,
//                              Accessibility); "spaces" follows when it does
// From Linux:
//   hello                      it has just opened its end
//   begin, move P, end T V     a swipe: P desktops from where it began (to the next one: positive), and at its end the
//                              desktop it goes to (T: -1, 0 or 1) and how fast (V, desktops a second)
//
// macOS has no public call for either half. The desktops are read by CoreGraphics's private calls. The swipe is the event
// the Dock gets from a trackpad: a private CGEvent (type 30, with one of type 29 after it) whose fields nobody documents.
// Since macOS 27 the Dock takes it only with the HID event it was made from, in the event's field 4205. The fields' numbers
// and that record's layout were worked out by joshuarli/iss (0BSD) and jurplel/InstantSpaceSwitcher (MIT). A macOS
// update can break both halves: this program then says what it did not find, or the Dock does not move.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <unistd.h>

extern int CGSMainConnectionID(void);
extern CFArrayRef CGSCopyManagedDisplaySpaces(int connection);
extern CGError CGSRegisterNotifyProc(void (*proc)(int, void *, size_t, void *), int event, void *arg);
enum { missionControlLeft = 1508 };

enum { fieldType = 55, fieldHIDType = 110, fieldMotion = 123, fieldProgress = 124, fieldPositionX = 125, fieldVelocityX = 129,
       fieldPhase = 132, fieldPhaseToo = 134, fieldFlavor = 138, fieldHIDEvents = 4205 };
enum { eventGesture = 29, eventDockControl = 30 };
enum { hidVelocity = 9, hidDockSwipe = 23 };
enum { motionHorizontal = 1, flavorDock = 3 };
enum { phaseBegan = 1, phaseChanged = 2, phaseEnded = 4, phaseCancelled = 8 };

// What field 4205 holds: IOHIDFamily's queue element, a dock swipe and, at the end of one, its velocity below it.
// Numbers are 16.16.
struct __attribute__((packed)) hidEvent { uint32_t size, type, options; uint8_t depth, reserved[3]; };
struct __attribute__((packed)) hidSwipe {
    uint64_t time, sender;
    uint32_t options, attributes, events;
    struct hidEvent base;
    int32_t x, y, z;
    uint32_t mask;
    uint16_t motion, flavor;
    int32_t progress;
    struct { struct hidEvent base; int32_t x, y, z; } __attribute__((packed)) velocity;
};
_Static_assert(sizeof(struct hidSwipe) == 28 + 40 + 28, "the HID event's layout");

// The part of a swipe's progress by which the Dock moves the desktops, of a desktop's width and the gap beside it.
static const double dockShows = 0.75;

static const char *path = "/dev/xnuchan1";
static int channel = -1;
static dispatch_source_t readable;
static char line[256];
static size_t lineLength;
static BOOL swiping;
static double progress;
static long lastIndex = -1, lastCount = -1;

static void die(const char *what) { fprintf(stderr, "xnu-spaces: %s\n", what); exit(1); }

static int32_t fixed(double v) { return (int32_t)(fmax(-32767, fmin(32767, v)) * 65536); }

// The Dock reads a swipe's sign through the setting: with natural scrolling the next desktop is to the negative side.
static double toNext(void)
{
    Boolean there = false;
    CFPreferencesAppSynchronize(kCFPreferencesAnyApplication);
    Boolean natural = CFPreferencesGetAppBooleanValue(CFSTR("com.apple.swipescrolldirection"), kCFPreferencesAnyApplication, &there);
    return !there || natural ? -1 : 1;
}

static void post(int phase, double velocity)
{
    static double sign;
    if (phase == phaseBegan)
        sign = toNext();
    double p = sign * progress, v = sign * velocity;
    CGEventRef plain = CGEventCreate(NULL), after = CGEventCreate(NULL);
    CGEventSetIntegerValueField(plain, fieldType, eventDockControl);
    CGEventSetIntegerValueField(plain, fieldHIDType, hidDockSwipe);
    CGEventSetIntegerValueField(plain, fieldPhase, phase);
    CGEventSetIntegerValueField(plain, fieldPhaseToo, phase);
    CGEventSetIntegerValueField(plain, fieldMotion, motionHorizontal);
    CGEventSetDoubleValueField(plain, fieldFlavor, flavorDock);
    CGEventSetDoubleValueField(plain, fieldProgress, p);
    if (phase == phaseEnded)
        CGEventSetDoubleValueField(plain, fieldVelocityX, v);
    CGEventSetIntegerValueField(after, fieldType, eventGesture);

    BOOL last = phase == phaseEnded;
    struct hidSwipe hid = {
        .time = mach_absolute_time(), .events = last ? 2 : 1,
        .base = {.size = 40, .type = hidDockSwipe, .options = (uint32_t)phase << 24},
        .motion = motionHorizontal, .flavor = flavorDock, .progress = fixed(p),
        .velocity = {.base = {.size = 28, .type = hidVelocity, .depth = 1}, .x = fixed(v)},
    };
    uint16_t size = last ? sizeof(hid) : sizeof(hid) - sizeof(hid.velocity);
    // a serialized event (version 2) is its fields one after another, each with its size and number, big endian
    NSMutableData *bytes = CFBridgingRelease(CFDataCreateMutableCopy(NULL, 0, (__bridge CFDataRef)CFBridgingRelease(CGEventCreateData(NULL, plain))));
    if (bytes.length < 4 || memcmp(bytes.bytes, "\0\0\0\2", 4))
        die("this macOS serializes an event another way: no swipe can be made");
    uint16_t head[2] = {htons(size), htons(fieldHIDEvents)};
    [bytes appendBytes:head length:sizeof(head)];
    [bytes appendBytes:&hid length:size];
    CGEventRef swipe = CGEventCreateFromData(NULL, (__bridge CFDataRef)bytes);
    if (!swipe)
        die("this macOS does not take the event with its HID event: no swipe can be made");
    CGEventPost(kCGSessionEventTap, swipe);
    CGEventPost(kCGSessionEventTap, after);
    CFRelease(swipe); CFRelease(plain); CFRelease(after);
}

static void say(NSString *text)
{
    const char *s = text.UTF8String;
    // Linux's end is not open, or has just closed: it says hello when it opens again
    if (write(channel, s, strlen(s)) < 0 && errno != EPIPE)
        die([NSString stringWithFormat:@"%s: %s", path, strerror(errno)].UTF8String);
}

// The first display's: the hosted system has one.
static void tellSpaces(BOOL always)
{
    NSArray *displays = CFBridgingRelease(CGSCopyManagedDisplaySpaces(CGSMainConnectionID()));
    NSDictionary *display = displays.firstObject;
    NSArray *spaces = display[@"Spaces"];
    id now = display[@"Current Space"][@"ManagedSpaceID"];
    NSUInteger index = now ? [[spaces valueForKey:@"ManagedSpaceID"] indexOfObject:now] : NSNotFound;
    if (!spaces.count || index == NSNotFound)
        die("this macOS does not say which desktop is shown (CGSCopyManagedDisplaySpaces)");
    if (!always && (long)index == lastIndex && (long)spaces.count == lastCount)
        return;
    lastIndex = index; lastCount = spaces.count;
    say([NSString stringWithFormat:@"spaces %ld %ld\n", lastIndex, lastCount]);
}

static BOOL mayPost;

static void leftMissionControl(int event, void *data, size_t size, void *arg)
{
    if (mayPost)
        tellSpaces(NO);
}

static void hello(void)
{
    if (mayPost)
        tellSpaces(YES);
    else
        say(@"denied\n");
}

static void command(const char *text)
{
    double p, v;
    int target;
    if (!strcmp(text, "hello"))
        hello();
    else if (!mayPost)
        return;
    else if (!strcmp(text, "begin")) {
        progress = 0;
        swiping = YES;
        post(phaseBegan, 0);
    } else if (sscanf(text, "move %lf", &p) == 1 && swiping) {
        progress = p / dockShows;
        post(phaseChanged, 0);
    } else if (sscanf(text, "end %d %lf", &target, &v) == 2 && swiping) {
        swiping = NO;
        // the Dock goes on the way the last move went, however short and however slow: so one more the right way, or,
        // to stay, no end but a cancel
        if (target) {
            progress += target * 0.01;
            post(phaseChanged, 0);
        }
        post(target ? phaseEnded : phaseCancelled, target ? v : 0);
    } else
        fprintf(stderr, "xnu-spaces: not understood: %s\n", text);
}

static void openChannel(void);

static void readChannel(void)
{
    char bytes[4096];
    ssize_t n;
    while ((n = read(channel, bytes, sizeof(bytes))) > 0)
        for (ssize_t i = 0; i < n; i++)
            if (bytes[i] == '\n') {
                line[lineLength] = 0;
                lineLength = 0;
                command(line);
            } else if (lineLength < sizeof(line) - 1)
                line[lineLength++] = bytes[i];
    if (n < 0 && (errno == EAGAIN || errno == EINTR))
        return;
    if (n < 0)
        die([NSString stringWithFormat:@"%s: %s", path, strerror(errno)].UTF8String);
    // Linux closed its end: the stream is over, and a swipe in it goes back
    if (swiping)
        command("end 0 0");
    dispatch_source_cancel(readable);
}

static void openChannel(void)
{
    channel = open(path, O_RDWR | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
    if (channel < 0)
        die([NSString stringWithFormat:@"%s: %s", path, strerror(errno)].UTF8String);
    lineLength = 0;
    readable = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, channel, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(readable, ^{ readChannel(); });
    int fd = channel;
    dispatch_source_set_cancel_handler(readable, ^{ close(fd); openChannel(); });
    dispatch_resume(readable);
    hello();
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc > 1)
            path = argv[1];
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27)
            die("made for macOS 27: an older Dock takes its swipes another way");
        signal(SIGPIPE, SIG_IGN);
        [NSApplication sharedApplication];
        NSApp.activationPolicy = NSApplicationActivationPolicyProhibited;
        // asks the user once, the first time; nothing says when the answer changes, so it is looked at until it is yes
        mayPost = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});
        if (!mayPost)
            [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *timer) {
                if (!(mayPost = AXIsProcessTrusted()))
                    return;
                [timer invalidate];
                hello();
            }];
        [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { if (mayPost) tellSpaces(NO); }];
        // where desktops are added, removed and put in another order
        if (CGSRegisterNotifyProc(leftMissionControl, missionControlLeft, NULL))
            die("this macOS does not say when Mission Control is left (CGSRegisterNotifyProc)");
        openChannel();
        [NSApp run];
    }
    return 0;
}
