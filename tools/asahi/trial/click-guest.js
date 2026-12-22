// SPDX-License-Identifier: GPL-2.0-only
// In the hosted macOS, as the user at the console (click.py sends it there): boxes at places it knows. What WindowServer has
// under each point, where click.py's own clicks land, and where a person's do who aims at the dots.
ObjC.import('AppKit')
const me = Application.currentApplication()
me.includeStandardAdditions = true
const app = $.NSApplication.sharedApplication
app.setActivationPolicy(1)
app.finishLaunching
const screen = $.NSScreen.screens.objectAtIndex(0), W = screen.frame.size.width, H = screen.frame.size.height
const WIDE = 200, HIGH = 40, LEFT = 200, TOPS = [0, 100, 400, 700, H - HIGH]

function box(left, top, wide, high, color, through) {
    const w = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer($.NSMakeRect(left, H - top - high, wide, high), 0, 2, false)
    w.setReleasedWhenClosed(false)
    w.setHasShadow(false)
    w.setLevel(1000)
    w.setBackgroundColor(color)
    w.setIgnoresMouseEvents(through)
    w.orderFrontRegardless
    return w
}

// The next press of the button in one of the boxes, as points from the screen's top left; null after so many seconds.
function press(seconds) {
    const e = app.nextEventMatchingMaskUntilDateInModeDequeue(2, $.NSDate.dateWithTimeIntervalSinceNow(seconds), 'kCFRunLoopDefaultMode', true)
    if (e.isNil()) return null
    const p = e.locationInWindow, f = e.window.isNil() ? {origin: {x: 0, y: 0}} : e.window.frame
    return [f.origin.x + p.x, H - f.origin.y - p.y]
}

function put(name, what) {
    $(JSON.stringify(what)).writeToFileAtomicallyEncodingError('/tmp/click.json', true, 4, null)
    me.doShellScript('/usr/bin/curl -sS -T /tmp/click.json URL/' + name)
}

const pink = $.NSColor.colorWithSRGBRedGreenBlueAlpha(1, 0, 1, 1), black = $.NSColor.blackColor
const boxes = TOPS.map(top => box(LEFT, top, WIDE, HIGH, pink, false))
press(1)
const under = boxes.map(() => null), numbers = boxes.map(b => b.windowNumber)
for (let y = 0; y < H; y++) {
    const i = numbers.indexOf($.NSWindow.windowNumberAtPointBelowWindowWithWindowNumber($.NSMakePoint(LEFT + 20, H - y - 0.5), 0))
    if (i >= 0) under[i] = [under[i] ? under[i][0] : y, y + 1]
}
put('boxes', {w: W, h: H, scale: screen.backingScaleFactor, notch: screen.safeAreaInsets.top, left: LEFT, wide: WIDE, high: HIGH, tops: TOPS,
              placed: boxes.map(b => H - b.frame.origin.y - b.frame.size.height), under: under})
const sent = TOPS.map(() => press(2))
boxes.forEach(b => b.orderOut(null))
const aimed = TOPS.map(top => {
    const b = box(LEFT, top, WIDE, HIGH, pink, false), dot = box(LEFT + WIDE / 2 - 3, top + HIGH / 2 - 3, 6, 6, black, true)
    const at = press(60)
    dot.orderOut(null)
    b.orderOut(null)
    return at
})
put('clicks', {sent: sent, aimed: aimed})
