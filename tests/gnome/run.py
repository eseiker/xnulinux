#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""The swipe through workspaces and the hosted macOS's desktops, in a real GNOME Shell without a screen: the extension
(tools/gnome/spaces@xnulinux.org), xnu-view.py, and stand-ins for xnu-vt --serve (one black frame) and for xnu-spaces
(a pseudo-terminal in /dev/xnu-chan1's place). The checks are spaces.test.js's.

    dbus-run-session python3 tests/gnome/run.py        gnome-shell, GTK 4 and PyGObject installed; no root needed
"""
import os
import pathlib
import pty
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import tty

REPO = pathlib.Path(__file__).resolve().parents[2]
UUID = 'spaces@xnulinux.org'
W, H = 1280, 720


def frames(server):
    """xnu-vt --serve's end of xnu-view.py: the room for a frame with the memory, and the same frame at each request."""
    peer, _ = server.accept()
    room = W * H * 4
    memory = os.memfd_create('frames')
    os.ftruncate(memory, room)
    socket.send_fds(peer, [struct.pack('<Q', room)], [memory])
    while asked := peer.recv(64):
        if asked == b'n':
            peer.send(struct.pack('<9I', 0, W, H, 0, 0, W, H, W, H))


def spaces(master, state, log):
    """xnu-spaces: writes down what it is told, and says the state whenever the test changes it ("gone": it ends)."""
    was = None
    while True:
        if select.select([master], [], [], 0.05)[0]:
            with open(log, 'ab') as f:
                f.write(os.read(master, 4096))
        now = state.read_text() if state.exists() else None
        if now and now != was:
            was = now
            # a pseudo-terminal's reader sees no end of a stream while its writer is open: no desktops says as much here
            os.write(master, b'spaces %s\n' % (b'0 0' if now == 'gone' else now.encode()))


def main():
    with tempfile.TemporaryDirectory() as t:
        t = pathlib.Path(t)
        env = dict(os.environ, HOME=str(t), XDG_CONFIG_HOME=str(t / 'config'), XDG_DATA_HOME=str(t / 'data'),
                   XDG_RUNTIME_DIR=str(t / 'run'), GSETTINGS_BACKEND='keyfile', LIBGL_ALWAYS_SOFTWARE='1',
                   NO_AT_BRIDGE='1', SPACES_LOG=str(t / 'log'), SPACES_STATE=str(t / 'state'), SPACES_RESULT=str(t / 'result'))
        (t / 'run').mkdir(mode=0o700)
        (t / 'log').write_bytes(b'')
        shutil.copytree(REPO / 'tools/gnome' / UUID, t / 'data/gnome-shell/extensions' / UUID)
        (t / 'config/glib-2.0/settings').mkdir(parents=True)
        (t / 'config/glib-2.0/settings/keyfile').write_text(
            f"[org/gnome/shell]\nenabled-extensions=['{UUID}']\nwelcome-dialog-last-shown-version='999'\n"
            "[org/gnome/mutter]\ndynamic-workspaces=false\n[org/gnome/desktop/wm/preferences]\nnum-workspaces=3\n"
            "[org/gnome/desktop/peripherals/touchpad]\nnatural-scroll=true\n")
        # the Shell does not start without a system bus: one with nothing on it, and nothing it could start
        (t / 'bus.conf').write_text(f'''<busconfig><auth>EXTERNAL</auth><listen>unix:path={t}/bus</listen>
            <policy context="default"><allow user="*"/><allow own="*"/>
            <allow send_destination="*"/><allow receive_sender="*"/></policy></busconfig>''')
        bus = subprocess.Popen(['dbus-daemon', '--nofork', '--nopidfile', f'--config-file={t}/bus.conf'])
        env['DBUS_SYSTEM_BUS_ADDRESS'] = f'unix:path={t}/bus'
        while not (t / 'bus').exists() and bus.poll() is None:
            time.sleep(0.1)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        server.bind(str(t / 'frames'))
        server.listen()
        threading.Thread(target=frames, args=(server,), daemon=True).start()
        master, slave = pty.openpty()
        tty.setraw(slave)
        threading.Thread(target=spaces, args=(master, t / 'state', t / 'log'), daemon=True).start()
        shell = subprocess.Popen(['gnome-shell', '--headless', '--virtual-monitor', f'{W}x{H}', '--force-animations', '--no-x11',
                                  '--wayland-display', 'spaces-test', '--automation-script', str(REPO / 'tests/gnome/spaces.test.js')], env=env)
        while not (t / 'run/spaces-test').exists() and shell.poll() is None:
            time.sleep(0.1)
        view = subprocess.Popen([sys.executable, str(REPO / 'tools/hosted/xnu-view.py'), '--frames', str(t / 'frames'),
                                 '--input', str(t / 'input'), '--spaces', os.ttyname(slave)],
                                env=dict(env, WAYLAND_DISPLAY='spaces-test', GDK_BACKEND='wayland', GSK_RENDERER='cairo'))
        result, end = t / 'result', time.monotonic() + 120
        while not result.exists() and shell.poll() is None and time.monotonic() < end:
            time.sleep(0.1)
        for p in (view, shell, bus):
            p.kill()
            p.wait()
        if not result.exists():
            sys.exit('the Shell ended before the checks did' if time.monotonic() < end else 'no result within two minutes')
        sys.exit(result.read_text() != '0')


if __name__ == '__main__':
    main()
