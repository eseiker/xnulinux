#import <AppKit/AppKit.h>
extern int CGSMainConnectionID(void);
extern CGError CGSRegisterNotifyProc(void (*proc)(int, void *, size_t, void *), int type, void *arg);
static void cb(int type, void *d, size_t n, void *a) { printf("notify %d (%zu bytes) %.3f\n", type, n, CFAbsoluteTimeGetCurrent()); fflush(stdout); }
int main(void) { @autoreleasepool { [NSApplication sharedApplication];
  int t[] = {1204, 1327, 1328, 1329, 1400, 1401, 1402, 1508, 1507, 1509};
  for (int i = 0; i < 10; i++) printf("register %d: %d\n", t[i], CGSRegisterNotifyProc(cb, t[i], NULL));
  fflush(stdout);
  [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) { printf("NSWorkspace space change %.3f\n", CFAbsoluteTimeGetCurrent()); fflush(stdout); }];
  [NSApp run]; } }
