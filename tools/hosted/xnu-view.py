#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""The hosted macOS in a window on the Linux desktop: its screen, and the keyboard and pointer while the window has them.

    xnu-view.py --frames SOCKET [--input /var/tmp/xnu-input] [--spaces /dev/xnu-chan1] [--window]
                [--mode native|native@2|WIDTHxHEIGHT[@2]]

The screen comes from xnu-vt --serve (root, tools/hosted/xnu-vt), at the socket --frames: it puts a frame into memory this
program can read when this program asks for one, which it does each time it has drawn the one before. So each frame of the
hosted system's is drawn at the desktop's next refresh, by the desktop's GPU, and none is made while the window is not
seen. Input goes where xnu-input.py's does: Linux evdev records appended to xnu.ko's input_in, the keys by the keyboard's
own codes (GTK's hardware keycode is the evdev code plus 8), the pointer as absolute positions inside the picture.

--mode asks for a display mode: native is as many pixels as the window has full screen, so that none is scaled, and @2 twice
the density. native is asked for once the window is full screen, and again where that has another size (another monitor).

Full screen unless --window; F11 changes it. On a desktop with workspaces the window is one more window: move it to
a workspace of its own and the desktop's shortcut for switching workspaces goes between the two systems. While the
window has the keyboard the desktop's shortcuts are the hosted system's (the Super key is its Command key), except
Super+Alt+Left and Super+Alt+Right, which give them back to the desktop: GNOME's shortcut to the next workspace.

--spaces joins the hosted system's desktops (Spaces) to the desktop's workspaces, for a swipe that goes through both: at
that device is the program in the hosted system that knows and moves them (tools/hosted/xnu-spaces, which has the lines
they speak), and the desktop's end is on the session bus, org.xnulinux.View.Spaces, which the GNOME extension of
tools/gnome uses. One process has the device at a time.
"""
import argparse
import os
import re
import socket
import struct
import sys

import gi
gi.require_version('Gdk', '4.0')
gi.require_version('Graphene', '1.0')
gi.require_version('Gsk', '4.0')
gi.require_version('Gtk', '4.0')
from gi.repository import Gdk, Gio, GLib, Graphene, Gsk, Gtk  # noqa: E402

EV_SYN, EV_KEY, EV_REL, EV_ABS = 0, 1, 2, 3
BUTTONS = {1: 0x110, 2: 0x112, 3: 0x111}	# GDK's button numbers: left, middle, right


class Screen(Gtk.Widget):
    """The hosted system's frames, as xnu-vt --serve hands them over."""

    def __init__(self, path):
        super().__init__(focusable=True, hexpand=True, vexpand=True)
        self.w, self.h = 0, 0	# the desktop's size, from the frame: all the display's, or less (a notch's rows left out)
        self.box = (0, 0, 1.0)	# where the desktop is in the window: x, y, scale
        self.texture = None
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.server.connect(path)
        size, fds, _, _ = socket.recv_fds(self.server, 8, 1)
        self.room, = struct.unpack('<Q', size)
        self.slots = GLib.MappedFile.new_from_fd(fds[0], False).get_bytes()
        os.close(fds[0])
        GLib.unix_fd_add_full(GLib.PRIORITY_DEFAULT, self.server.fileno(), GLib.IOCondition.IN | GLib.IOCondition.HUP, self.frame)
        self.ask()

    def ask(self):
        self.server.send(b'n')
        self.asked = True

    def mode(self, text):
        self.server.send(b'm' + text.encode())

    def frame(self, *_):
        said = self.server.recv(36)
        if not said:
            sys.exit('xnu-view: the hosted system gives no more frames')
        slot, w, h, self.x, self.y, self.w, self.h, *self.display = struct.unpack('<9I', said)
        self.asked = False
        # BGRA in memory; what is under the picture is black, so that its alpha changes nothing
        pixels = GLib.Bytes.new_from_bytes(self.slots, slot * self.room, w * h * 4)
        self.texture = Gdk.MemoryTexture.new(w, h, Gdk.MemoryFormat.B8G8R8A8_PREMULTIPLIED, pixels, w * 4)
        self.queue_draw()
        return True

    def do_snapshot(self, snapshot):
        width, height = self.get_width(), self.get_height()
        black = Gdk.RGBA()
        black.alpha = 1
        snapshot.append_color(black, Graphene.Rect().init(0, 0, width, height))
        if not self.texture:
            return
        across, down = self.display
        scale = min(width / across, height / down)
        x, y = (width - across * scale) / 2 + self.x * scale, (height - down * scale) / 2 + self.y * scale
        self.box = (x, y, scale)
        snapshot.append_scaled_texture(self.texture, Gsk.ScalingFilter.LINEAR, Graphene.Rect().init(x, y, self.w * scale, self.h * scale))
        if not self.asked:
            self.ask()


class Spaces:
    """The hosted system's desktops, between its xnu-spaces and the session bus. Count is 0 while it has said none."""

    NAME, PATH = 'org.xnulinux.View.Spaces', '/org/xnulinux/view'
    XML = f'''<node><interface name="{NAME}">
      <property name="Index" type="i" access="read"/>
      <property name="Count" type="i" access="read"/>
      <method name="Begin"/>
      <method name="Move"><arg type="d" name="progress" direction="in"/></method>
      <method name="End"><arg type="i" name="target" direction="in"/><arg type="d" name="speed" direction="in"/></method>
    </interface></node>'''

    def __init__(self, bus, path):
        self.bus, self.path = bus, path
        self.index = self.count = 0
        interface = Gio.DBusNodeInfo.new_for_xml(self.XML).interfaces[0]
        bus.register_object(self.PATH, interface, self.call, lambda *a: self.properties()[a[4]])
        self.open()

    def open(self):
        self.fd = os.open(self.path, os.O_RDWR | os.O_NONBLOCK | os.O_CLOEXEC | os.O_NOCTTY)
        self.said = b''
        GLib.unix_fd_add_full(GLib.PRIORITY_DEFAULT, self.fd, GLib.IOCondition.IN | GLib.IOCondition.HUP, self.read)
        self.say('hello')	# to an xnu-spaces that was there first; one that comes later speaks by itself

    def say(self, line):
        try:
            os.write(self.fd, line.encode() + b'\n')
        except BrokenPipeError:
            pass	# no xnu-spaces there now

    def read(self, fd, _):
        try:
            said = os.read(fd, 4096)
        except BlockingIOError:
            return True
        if not said:	# the hosted end closed: this stream is over, and the next one wants the device opened again
            os.close(fd)
            self.set(0, 0)
            self.open()
            return False
        *lines, self.said = (self.said + said).split(b'\n')
        for line in lines:
            match line.split():
                case [b'spaces', index, count]:
                    self.set(int(index), int(count))
                case [b'denied']:
                    print('xnu-view: macOS does not let xnu-spaces move its desktops yet: System Settings, Privacy & '
                          'Security, Accessibility there', file=sys.stderr)
                case _:
                    print(f'xnu-view: not understood from xnu-spaces: {line}', file=sys.stderr)
        return True

    def properties(self):
        return {'Index': GLib.Variant('i', self.index), 'Count': GLib.Variant('i', self.count)}

    def set(self, index, count):
        self.index, self.count = index, count
        self.bus.emit_signal(None, self.PATH, 'org.freedesktop.DBus.Properties', 'PropertiesChanged',
                             GLib.Variant('(sa{sv}as)', (self.NAME, self.properties(), [])))

    def call(self, bus, sender, path, interface, method, args, invocation):
        match method, args.unpack():
            case 'Begin', _:
                self.say('begin')
            case 'Move', (progress,):
                self.say(f'move {progress:.5f}')
            case 'End', (target, speed):
                self.say(f'end {target} {speed:.3f}')
        invocation.return_value(None)


class View(Gtk.ApplicationWindow):
    def __init__(self, app, a):
        super().__init__(application=app, title='macOS (xnulinux)')
        self.out = open(a.input, 'ab', buffering=0)
        self.down = set()	# the keys and buttons held, released when the window loses the keyboard
        # the desktop's own cursor stays: the hosted system's is not in the picture
        area = Screen(a.frames)
        self.set_child(area)
        self.area = area

        keys = Gtk.EventControllerKey()
        keys.connect('key-pressed', self.key, 1)
        keys.connect('key-released', self.key, 0)
        self.add_controller(keys)
        motion = Gtk.EventControllerMotion()
        motion.connect('motion', self.motion)
        area.add_controller(motion)
        click = Gtk.GestureClick(button=0)
        click.connect('pressed', self.button, 1)
        click.connect('released', self.button, 0)
        area.add_controller(click)
        scroll = Gtk.EventControllerScroll(flags=Gtk.EventControllerScrollFlags.VERTICAL)
        scroll.connect('scroll', self.scroll)
        area.add_controller(scroll)
        self.connect('notify::is-active', self.active)
        self.mode, self.native = a.mode, None
        if a.mode and not a.mode.startswith('native'):
            area.mode(a.mode)
        elif a.mode:
            self.connect('realize', lambda _: self.get_surface().connect('layout', self.layout))
        if not a.window:
            self.fullscreen()

    def layout(self, surface, width, height):
        if not self.is_fullscreen():
            return
        # whole points at twice the density
        size = tuple(round(n * surface.get_scale()) // 2 * 2 for n in (width, height))
        if size != self.native:
            self.native = size
            self.area.mode('%dx%d' % size + self.mode[len('native'):])

    # --- input
    def ev(self, t, c, v):
        self.out.write(struct.pack('<HHi', t, c, v))

    def syn(self):
        self.ev(EV_SYN, 0, 0)

    def key(self, ctl, keyval, keycode, state, value):
        if value and keyval == Gdk.KEY_F11:
            self.unfullscreen() if self.is_fullscreen() else self.fullscreen()
            return True
        code = keycode - 8
        if code <= 0:
            return False
        both = Gdk.ModifierType.SUPER_MASK | Gdk.ModifierType.ALT_MASK
        if value and keyval in (Gdk.KEY_Left, Gdk.KEY_Right) and state & both == both:
            # the desktop's own way to another workspace: its shortcuts back (the next press, or this one's repeat,
            # is the desktop's), and the two keys held go up in the hosted system
            self.grab(False)
            self.release()
            return True
        (self.down.add if value else self.down.discard)(code)
        self.ev(EV_KEY, code, value)
        self.syn()
        return True

    def motion(self, ctl, px, py):
        w, h = self.area.w, self.area.h
        if w < 2 or h < 2:
            return		# no picture yet: nowhere to point
        x, y, scale = self.area.box
        mx = min(max((px - x) / scale, 0), w - 1)
        my = min(max((py - y) / scale, 0), h - 1)
        self.ev(EV_ABS, 0, int(mx * 32767 / (w - 1)))
        self.ev(EV_ABS, 1, int(my * 32767 / (h - 1)))
        self.syn()

    def button(self, gesture, n, px, py, value):
        code = BUTTONS.get(gesture.get_current_button())
        if code is None:
            return
        self.area.grab_focus()
        self.motion(None, px, py)
        (self.down.add if value else self.down.discard)(code)
        self.ev(EV_KEY, code, value)
        self.syn()

    def scroll(self, ctl, dx, dy):
        step = int(max(-127, min(127, round(-dy))))	# XnuInput's wheel is one signed byte a report
        if step:
            self.ev(EV_REL, 8, step)
            self.syn()
        return True

    def grab(self, on):
        """The desktop's shortcuts (the Super key's among them) to this window while it has the keyboard, or back."""
        surface = self.get_surface()
        if surface is None:
            return
        if on:
            surface.inhibit_system_shortcuts(None)	# the desktop may ask once whether the window may
        else:
            surface.restore_system_shortcuts()

    def release(self):
        for code in sorted(self.down):	# keys held when the desktop takes the keyboard: the hosted system sees them go up
            self.ev(EV_KEY, code, 0)
        if self.down:
            self.syn()
        self.down.clear()

    def active(self, *_):
        self.grab(self.is_active())
        if not self.is_active():
            self.release()


def main():
    p = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    p.add_argument('--frames', required=True)
    p.add_argument('--input', default='/var/tmp/xnu-input')
    p.add_argument('--spaces')
    p.add_argument('--window', action='store_true')
    p.add_argument('--mode')
    a = p.parse_args()
    if a.mode and not re.fullmatch(r'(native|\d+x\d+)(@[12])?', a.mode):
        sys.exit(f'xnu-view: --mode {a.mode}: native or WIDTHxHEIGHT, and @2 for twice the density')
    if not os.path.exists(a.frames):
        sys.exit(f'xnu-view: no {a.frames}: is xnu-vt --serve {a.frames} running, as root?')
    app = Gtk.Application(application_id='org.xnulinux.view')
    app.connect('activate', lambda app: View(app, a).present())
    if a.spaces:
        app.connect('startup', lambda app: setattr(app, 'spaces', Spaces(app.get_dbus_connection(), a.spaces)))
    return app.run([sys.argv[0]])


if __name__ == '__main__':
    sys.exit(main())
