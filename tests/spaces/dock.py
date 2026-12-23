#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""xnu-spaces with a real Dock, on a macOS 27 with a session at its screen and a black desktop picture, whose terminal may
control the computer (a GitHub runner is so): desktops are added, and swiped through as Linux asks for it. A
pseudo-terminal is /dev/xnuchan1.

    python3 tests/spaces/dock.py tools/hosted/xnu-spaces/xnu-spaces        adds desktops to the session: not for one in use
"""
import os
import pty
import select
import struct
import subprocess
import sys
import tempfile
import time
import tty

failed = 0
spaces = None	# (index, count), as xnu-spaces said last


def check(what, ok, more=''):
    global failed
    print(f'ok    {what}' if ok else f'FAIL  {what}: {more}', flush=True)
    failed += not ok


def until(condition, seconds=15):
    """Reads what xnu-spaces says until the condition holds; False when it has not in that time."""
    global spaces
    end = time.monotonic() + seconds
    while not condition():
        if time.monotonic() > end:
            return False
        if select.select([channel], [], [], 0.1)[0]:
            for line in os.read(channel, 4096).decode().splitlines():
                print('      <', line)
                if line == 'denied':
                    sys.exit('macOS does not let xnu-spaces post events here')
                spaces = tuple(int(n) for n in line.split()[1:])
    return True


def say(line):
    os.write(channel, line.encode() + b'\n')


def swipe(to):
    say('begin')
    for i in range(1, 11):
        say(f'move {to * i / 10}')
        time.sleep(1 / 60)


def moved():
    """How far the desktop shown is to the left, in desktops: by the gap between two desktops' menu bars, black, 64 points."""
    with tempfile.NamedTemporaryFile(suffix='.bmp') as f:
        subprocess.run(['screencapture', '-x', '-t', 'bmp', f.name], check=True)
        d = f.read()
    start, = struct.unpack('<I', d[10:14])
    w, h, _, bits = struct.unpack('<iiHH', d[18:30])
    n = bits // 8
    row = start + (3 if h < 0 else h - 4) * ((w * n + 3) // 4 * 4)
    dark = [x for x in range(w) if max(d[row + x * n:row + x * n + 3]) < 40]
    return (w - dark[0]) / (w + 64) if dark else 0


ADD = """
ObjC.import('AppKit');
const {width, height} = $.NSScreen.mainScreen.frame.size;
for (const type of [$.kCGEventMouseMoved, $.kCGEventLeftMouseDown, $.kCGEventLeftMouseUp]) {
    $.CGEventPost($.kCGHIDEventTap, $.CGEventCreateMouseEvent(null, type, {x: width * 0.974, y: height * 0.133}, 0));
    delay(type === $.kCGEventMouseMoved ? 1.5 : 0.2);	// the row opens under the pointer
}
delay(1);
Application('System Events').keyCode(53);
"""	# the + at the right end of Mission Control's row, and Escape


def add_desktop():
    subprocess.run(['/System/Applications/Mission Control.app/Contents/MacOS/Mission Control'], check=True)
    time.sleep(2)	# its animation: nothing says when it is over
    subprocess.run(['osascript', '-l', 'JavaScript', '-e', ADD], check=True, stdout=subprocess.DEVNULL)


def main():
    global channel
    channel, end = pty.openpty()
    tty.setraw(end)
    agent = subprocess.Popen([sys.argv[1], os.ttyname(end)])
    check('it says the desktops when it starts', until(lambda: spaces), 'nothing')
    while spaces and spaces[1] < 3:
        count = spaces[1]
        add_desktop()
        if not until(lambda: spaces[1] > count):
            said = spaces
            say('hello')
            until(lambda: spaces != said, 2)
            check('a desktop added in Mission Control is said', False, f'{said}, and when asked {spaces}')
            break
    else:
        check('a desktop added in Mission Control is said', True)
        time.sleep(1)
        swipe(0.5)
        time.sleep(0.5)
        far = moved()
        check('the desktops follow the swipe', 0.47 < far < 0.53, far)
        say('end 0 0')
        time.sleep(1.5)
        far = moved()
        check('a swipe that is to stay goes back', far == 0 and spaces[0] == 0, (far, spaces))
        for what, to, last, target in (('on to the next desktop', 0.3, 0.3, 1), ('and the next, after a move back', 0.6, 0.5, 1),
                                       ('back to the one before', -0.3, -0.3, -1), ('and the first', -0.2, -0.2, -1)):
            goal = spaces[0] + target
            swipe(to)
            say(f'move {last}')
            say(f'end {target} {3 * target}')
            check(what, until(lambda: spaces[0] == goal), spaces)
            time.sleep(0.5)
    check('it still runs', agent.poll() is None, agent.poll())
    agent.kill()
    print(f'{failed} checks failed' if failed else 'all checks passed')
    sys.exit(failed != 0)


if __name__ == '__main__':
    main()
