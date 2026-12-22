#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""On the Asahi host, as root, while the hosted macOS runs: click.py ~/xnuvm/host/run/input. Whether the hosted system's
picture, its windows and the clicks agree about where things are. Pink boxes come up in macOS: hands off until they have
gone, then click on the black dot of each of the five that follow, in the viewer to be looked at."""
import http.server
import json
import os
import socket
import struct
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.realpath(__file__))
XNU_VT = os.path.join(HERE, '..', '..', 'hosted', 'xnu-vt', 'xnu-vt')
FRAMES = '/run/xnu-click.frames'
ADDRESS, PORT = '192.168.77.1', 8097
said = {}


def frame():
    """The hosted system's desktop as the viewers get it: width, height, BGRA, and its place on the display."""
    server = subprocess.Popen([XNU_VT, '--serve', FRAMES], stderr=subprocess.PIPE, text=True)
    try:
        for line in server.stderr:
            if 'frames at' in line:
                break
        else:
            sys.exit('xnu-vt --serve ended at once')
        with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as s:
            s.settimeout(5)
            s.connect(FRAMES)
            size, fds, _, _ = socket.recv_fds(s, 8, 1)
            s.send(b'n')
            slot, w, h, *place = struct.unpack('<9I', s.recv(36))
            return w, h, os.pread(fds[0], w * h * 4, slot * struct.unpack('<Q', size)[0]), place
    finally:
        server.terminate()
        server.wait()


def pink(w, h, pixels, x):
    """The runs of pink in a column: first row, the row after the last."""
    runs = []
    for y in range(h):
        b, g, r = pixels[(y * w + x) * 4:(y * w + x) * 4 + 3]
        if r > 180 and b > 180 and g < 130:
            if runs and runs[-1][1] == y:
                runs[-1][1] = y + 1
            else:
                runs.append([y, y + 1])
    return runs


def click(boxes):
    with open(sys.argv[1], 'ab', buffering=0) as out:
        def send(*events):
            for event in events:
                out.write(struct.pack('<HHi', *event))
            time.sleep(0.15)
        x = int((boxes['left'] + boxes['wide'] / 2) / boxes['w'] * 32767)
        for top in boxes['tops']:
            send((3, 0, x), (3, 1, int((top + boxes['high'] / 2) / boxes['h'] * 32767)), (0, 0, 0))
            send((1, 0x110, 1), (0, 0, 0))
            send((1, 0x110, 0), (0, 0, 0))


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(os.path.join(HERE, 'click-guest.js'), encoding='utf-8') as f:
            body = f.read().replace('URL', f'http://{ADDRESS}:{PORT}').encode()
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self):
        name = self.path.strip('/')
        body = self.rfile.read(int(self.headers['Content-Length'])).decode()
        said[name] = body if name == 'end' else json.loads(body)
        if name == 'boxes':
            w, h, pixels, place = frame()
            said['picture'] = w, h, place, pink(w, h, pixels, int((said[name]['left'] + 20) * w / said[name]['w']))
            click(said[name])
            print('now click on the black dot in each of the five boxes, one after the other', flush=True)
        self.send_response(200)
        self.send_header('Content-Length', '0')
        self.end_headers()

    def log_message(self, *args):
        pass


def places(points):
    return ' '.join('none' if p is None else f'{p[0]:.1f},{p[1]:.1f}' for p in points)


def main():
    if len(sys.argv) != 2 or os.geteuid():
        sys.exit('sudo python3 click.py ~/xnuvm/host/run/input')
    if not os.access(XNU_VT, os.X_OK):
        sys.exit(f'no {XNU_VT}: make -C it first')
    subprocess.run(['bash', os.path.join(HERE, '..', 'host', 'net.sh')], check=True)
    server = http.server.HTTPServer((ADDRESS, PORT), Handler)
    url = f'http://{ADDRESS}:{PORT}'
    with open('/dev/xnu-chan0', 'w') as console:
        console.write('ifconfig en0 inet 192.168.77.2 netmask 255.255.255.0 up\n')
        console.flush()
        console.write(f'curl -s --retry 5 --retry-connrefused {url}/s -o /tmp/click.js; U=$(stat -f %u /dev/console); rm -f /tmp/click.json; '
                      'launchctl asuser $U sudo -u "#$U" osascript -l JavaScript /tmp/click.js > /tmp/click.txt 2>&1; '
                      f'curl -s -T /tmp/click.txt {url}/end\n')
    while 'end' not in said:
        server.handle_request()
    if 'clicks' not in said:
        sys.exit(f'the hosted system said: {said["end"]}')
    boxes, (w, h, place, runs) = said['boxes'], said['picture']
    k = boxes['h'] / h
    middle = [(boxes['left'] + boxes['wide'] / 2, top + boxes['high'] / 2) for top in boxes['tops']]
    print(f'screen {boxes["w"]} x {boxes["h"]} @{boxes["scale"]}, notch {boxes["notch"]}, picture {w} x {h}, '
          'at {0},{1} {2} x {3} of {4} x {5}'.format(*place))
    print('boxes put at:  ' + ' '.join(f'{top}-{top + boxes["high"]}' for top in boxes['tops']))
    print('macOS says:    ' + ' '.join(f'{top}-{top + boxes["high"]}' for top in boxes['placed']))
    print('in the picture:' + ''.join(f' {a * k:.1f}-{b * k:.1f}' for a, b in runs))
    print('under a point: ' + ' '.join('none' if u is None else f'{u[0]}-{u[1]}' for u in boxes['under']))
    print('dots at:       ' + places(middle))
    print('clicks sent:   ' + places(said['clicks']['sent']))
    print('your clicks:   ' + places(said['clicks']['aimed']))


main()
