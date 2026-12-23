#import <AppKit/AppKit.h>
int main(int c, char **v) { CGRect b = CGDisplayBounds(CGMainDisplayID()); CGPoint p = {b.size.width * atof(v[1]), b.size.height * atof(v[2])};
  printf("click %.0f %.0f of %.0f %.0f\n", p.x, p.y, b.size.width, b.size.height);
  int t[] = {kCGEventMouseMoved, kCGEventLeftMouseDown, kCGEventLeftMouseUp};
  for (int i = 0; i < 3; i++) { CGEventRef e = CGEventCreateMouseEvent(NULL, t[i], p, kCGMouseButtonLeft); CGEventPost(kCGHIDEventTap, e); usleep(150000); } }
