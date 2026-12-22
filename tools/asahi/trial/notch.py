#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""On the Asahi host, as root, while the hosted macOS runs: notch.py OUTPUT. Has the hosted system's console run
notch-guest.sh, and writes what it said and this boot's display lines of the kernel log to OUTPUT."""
import http.server
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.realpath(__file__))
ADDRESS, PORT = '192.168.77.1', 8097
answer = None


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(os.path.join(HERE, 'notch-guest.sh'), 'rb') as f:
            body = f.read()
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        print('the hosted system has the script; a few minutes', flush=True)

    def do_PUT(self):
        global answer
        answer = self.rfile.read(int(self.headers['Content-Length']))
        self.send_response(200)
        self.send_header('Content-Length', '0')
        self.end_headers()

    def log_message(self, *args):
        pass


def main():
    if len(sys.argv) != 2 or os.geteuid():
        sys.exit('sudo python3 notch.py OUTPUT')
    subprocess.run(['bash', os.path.join(HERE, '..', 'host', 'net.sh')], check=True)
    server = http.server.HTTPServer((ADDRESS, PORT), Handler)
    url = f'http://{ADDRESS}:{PORT}'
    with open('/dev/xnu-chan0', 'w') as console:
        console.write('ifconfig en0 inet 192.168.77.2 netmask 255.255.255.0 up\n')
        console.flush()
        console.write(f'curl -s --retry 5 --retry-connrefused {url}/s -o /tmp/notch.sh && sh /tmp/notch.sh > /tmp/notch.txt 2>&1; '
                      f'curl -s -T /tmp/notch.txt {url}/out\n')
    print('asked the hosted console', flush=True)
    while answer is None:
        server.handle_request()
    kernel = subprocess.run(['journalctl', '-k', '--since', '-120min', '--no-pager', '-o', 'short'], capture_output=True, check=True).stdout
    with open(sys.argv[1], 'wb') as out:
        out.write(answer)
        out.write(b'== the host\'s kernel log\n')
        out.write(b'\n'.join(l for l in kernel.split(b'\n') if b'XnuDisplay' in l or b'panic' in l or b'WindowServer' in l))
    print(f'{sys.argv[1]}: {os.path.getsize(sys.argv[1])} bytes')


main()
