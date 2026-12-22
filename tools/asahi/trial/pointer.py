#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""On the Asahi host, as root, while the hosted macOS runs: pointer.py ~/xnuvm/host/run/input. Moves the hosted pointer to
places it knows and prints where macOS has it. Nothing else may move it for 20 seconds."""
import http.server
import json
import os
import struct
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.realpath(__file__))
ADDRESS, PORT = '192.168.77.1', 8097
FULL = 32767
PLACES = [(0.3, y) for y in (0.9, 0, 0.01, 0.02, 0.03, 0.04, 0.06, 0.1, 0.25, 0.5, 0.75, 0.95, 1)] + [(x, 0.6) for x in (0, 0.1, 0.7, 1)]
answer = None


def walk(path):
    time.sleep(4)   # osascript is up
    with open(path, 'ab', buffering=0) as out:
        for x, y in PLACES:
            out.write(struct.pack('<HHiHHiHHi', 3, 0, int(x * FULL), 3, 1, int(y * FULL), 0, 0, 0))
            time.sleep(0.5)


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(os.path.join(HERE, 'pointer-guest.sh'), 'rb') as f:
            body = f.read()
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        threading.Thread(target=walk, args=(sys.argv[1],)).start()
        print('the pointer moves by itself now: hands off for 20 seconds', flush=True)

    def do_PUT(self):
        global answer
        answer = self.rfile.read(int(self.headers['Content-Length'])).decode()
        self.send_response(200)
        self.send_header('Content-Length', '0')
        self.end_headers()

    def log_message(self, *args):
        pass


def main():
    if len(sys.argv) != 2 or os.geteuid():
        sys.exit('sudo python3 pointer.py ~/xnuvm/host/run/input')
    subprocess.run(['bash', os.path.join(HERE, '..', 'host', 'net.sh')], check=True)
    server = http.server.HTTPServer((ADDRESS, PORT), Handler)
    url = f'http://{ADDRESS}:{PORT}'
    with open('/dev/xnu-chan0', 'w') as console:
        console.write('ifconfig en0 inet 192.168.77.2 netmask 255.255.255.0 up\n')
        console.flush()
        console.write(f'curl -s --retry 5 --retry-connrefused {url}/s -o /tmp/pointer.sh && sh /tmp/pointer.sh > /tmp/pointer.txt 2>&1; '
                      f'curl -s -T /tmp/pointer.txt {url}/out\n')
    while answer is None:
        server.handle_request()
    try:
        (_, w, h, scale, top), *seen = json.loads(answer)
    except ValueError:
        sys.exit(f'the hosted system said: {answer}')
    print(f'screen {w} x {h} @{scale}, notch {top}')
    print('macOS has it at: ' + ' '.join(f'{x:.1f},{y:.1f}' for x, y in seen))
    print('it was sent to:  ' + ' '.join(f'{x * w:.1f},{y * h:.1f}' for x, y in PLACES))


main()
