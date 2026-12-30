// A monitor that isn't there: macOS's virtual display, as display tools make
// them, for testing how Hop takes monitors coming and going. It lasts as long
// as this program, which ends when told to (SIGTERM), when its parent ends,
// or when its input closes, so a test that stops halfway leaves no monitor.
//
//   vdisplay WIDTH HEIGHT [SCALE]     size in points; SCALE 2 for Retina
//
// Prints the display's id once macOS has it, then waits.
//
// Built by Scripts/drive.sh: xcrun clang -fobjc-arc -framework Foundation
// -framework CoreGraphics. CGVirtualDisplay is outside Apple's public
// interface, so its classes are declared here as macOS has them.

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain) dispatch_queue_t queue;
@property (copy) NSString *name;
@property unsigned int maxPixelsWide;
@property unsigned int maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property unsigned int productID;
@property unsigned int vendorID;
@property unsigned int serialNum;
@property CGPoint whitePoint;
@property CGPoint redPrimary;
@property CGPoint greenPrimary;
@property CGPoint bluePrimary;
@property (copy) void (^terminationHandler)(id, id);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI;
@property (retain) NSArray<CGVirtualDisplayMode *> *modes;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly) CGDirectDisplayID displayID;
@end

static void quit(int signal) { _exit(0); }

/// Held for the life of the program: letting it go removes the monitor.
static CGVirtualDisplay *held;

static BOOL parse_bounded(const char *s, long min_val, long max_val, unsigned int *out) {
    if (!s || *s == '\0') return NO;
    char *end = NULL;
    errno = 0;
    long v = strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v < min_val || v > max_val) return NO;
    *out = (unsigned int)v;
    return YES;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: vdisplay WIDTH HEIGHT [SCALE]\n");
            return 2;
        }
        unsigned int width = 0, height = 0, scale = 1;
        if (!parse_bounded(argv[1], 320, 16384, &width) ||
            !parse_bounded(argv[2], 240, 16384, &height) ||
            (argc > 3 && (!parse_bounded(argv[3], 1, 2, &scale)))) {
            fprintf(stderr, "vdisplay: size must be 320..16384 x 240..16384 points, at scale 1 or 2\n");
            return 2;
        }
        signal(SIGTERM, quit);
        signal(SIGINT, quit);

        CGVirtualDisplayDescriptor *descriptor = [[CGVirtualDisplayDescriptor alloc] init];
        descriptor.queue = dispatch_get_main_queue();
        descriptor.name = [NSString stringWithFormat:@"Hop Test %ux%u@%ux", width, height, scale];
        descriptor.maxPixelsWide = width * scale;
        descriptor.maxPixelsHigh = height * scale;
        // About 110 points per inch, as an ordinary monitor.
        descriptor.sizeInMillimeters = CGSizeMake(25.4 * width / 110.0, 25.4 * height / 110.0);
        descriptor.productID = 0x4850;
        descriptor.vendorID = 0x484f;
        // One size and scale is always the same monitor, since macOS remembers
        // each one it has seen, and slows down once it knows hundreds. A side
        // fits in 15 bits and the scale in 2, so no two share a number.
        descriptor.serialNum = width << 17 | height << 2 | scale;
        descriptor.whitePoint = CGPointMake(0.3125, 0.3291);
        descriptor.redPrimary = CGPointMake(0.6797, 0.3203);
        descriptor.greenPrimary = CGPointMake(0.2559, 0.6983);
        descriptor.bluePrimary = CGPointMake(0.1494, 0.0557);
        descriptor.terminationHandler = ^(id a, id b) { _exit(0); };

        CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:descriptor];
        if (!display || display.displayID == 0) {
            fprintf(stderr, "vdisplay: macOS made no display (it takes one of each size and scale at a time)\n");
            return 1;
        }
        CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
        settings.hiDPI = scale == 2 ? 1 : 0;
        settings.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:width * scale height:height * scale refreshRate:60]];
        if (![display applySettings:settings]) {
            fprintf(stderr, "vdisplay: macOS took no mode\n");
            return 1;
        }
        held = display;
        printf("%u\n", display.displayID);
        fflush(stdout);

        // Gone with whoever started it.
        pid_t parent = getppid();
        dispatch_source_t watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)parent, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
        dispatch_source_set_event_handler(watch, ^{ _exit(0); });
        dispatch_resume(watch);
        if (getppid() != parent || getppid() == 1) _exit(0);
        dispatch_source_t input = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(input, ^{
            char buffer[64];
            if (read(STDIN_FILENO, buffer, sizeof buffer) <= 0) _exit(0);
        });
        dispatch_resume(input);
        dispatch_main();
    }
}
