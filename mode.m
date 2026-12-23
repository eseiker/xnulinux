#import <AppKit/AppKit.h>
int main(int c, char **v) { NSArray *m = CFBridgingRelease(CGDisplayCopyAllDisplayModes(CGMainDisplayID(), NULL)); int w = c > 1 ? atoi(v[1]) : 0;
  for (id x in m) { CGDisplayModeRef d = (__bridge CGDisplayModeRef)x; if (!w) printf("%zux%zu ", CGDisplayModeGetWidth(d), CGDisplayModeGetHeight(d));
    if (w && CGDisplayModeGetWidth(d) == w) { CGDisplayConfigRef k; CGBeginDisplayConfiguration(&k); CGConfigureDisplayWithDisplayMode(k, CGMainDisplayID(), d, NULL); printf("set %d: %d\n", w, CGCompleteDisplayConfiguration(k, kCGConfigureForSession)); return 0; } } printf("\n"); }
