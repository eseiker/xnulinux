import os, pty, subprocess, sys, time, tty, select
import base64
def shot(n):
    if 'v' in n and 'held' not in n: return
    subprocess.run(['screencapture','-x','-t','jpg',f'shots/{n}.jpg'])
    if 'held' in n or n == 'start':
        subprocess.run(['sips','-Z','700','-s','formatOptions','45',f'shots/{n}.jpg'],stdout=subprocess.DEVNULL)
        print('IMG', n, base64.b64encode(open(f'shots/{n}.jpg','rb').read()).decode(), flush=True)
os.makedirs('shots', exist_ok=True)
m, s = pty.openpty(); tty.setraw(m); tty.setraw(s)
a = subprocess.Popen(['./xnu-spaces', os.ttyname(s)])
state = None
def pump(t):
    global state
    end = time.time() + t
    while time.time() < end:
        r, _, _ = select.select([m], [], [], max(0, end - time.time()))
        if r:
            for l in os.read(m, 4096).decode().splitlines():
                print('   <', l, flush=True)
                if l.startswith('spaces'): state = tuple(map(int, l.split()[1:]))
def send(l): os.write(m, (l + '\n').encode())
def swipe(name, to, t, target, v, hold=0):
    was = state
    send('begin'); n = max(2, int(t * 60))
    for i in range(1, n + 1): send('move %f' % (to * i / n)); pump(1 / 60)
    if hold: pump(hold); shot(name + '-held')
    send('end %d %f' % (target, v)); pump(0.15); shot(name + '-after150ms'); pump(1.5)
    print(f'{name}: to {to} target {target} v {v}: {was} -> {state}', flush=True)
pump(3); send('hello'); pump(1); print('state', state, 'agent', a.poll(), flush=True)
if a.poll() is not None or not state or state[1] < 3: sys.exit('no state')

import struct
def where():
    # how far the menu bar has gone to the left, of a desktop's width with the gap beside it: the gap is the black in its row
    t = time.time(); subprocess.run(['screencapture','-x','-t','bmp','/tmp/s.bmp'])
    d = open('/tmp/s.bmp','rb').read(); off, = struct.unpack('<I', d[10:14]); w, h = struct.unpack('<ii', d[18:26]); bits, = struct.unpack('<H', d[28:30])
    n = bits // 8; row = (w * n + 3) // 4 * 4; y = 3; y = y if h < 0 else h - 1 - y
    line = d[off + y * row: off + y * row + w * n]; dark = [x for x in range(w) if max(line[x*n:x*n+3]) < 40]
    return t, w, (dark[0], dark[-1], len(dark)) if dark else None
def held(p):
    for l in ['begin'] + ['move %f' % (p * i / 10) for i in range(1, 11)]: send(l); pump(1 / 60)
    pump(.6); _, w, g = where(); print(f'  held {p}: width {w} gap {g} ' + (f'moved {(w - g[0]) / w if p > 0 else g[1] / w:.3f}' if g else ''), flush=True)
def track(name, t0):
    out = []
    for _ in range(7): t, w, g = where(); out.append(f'{(t - t0) * 1000:.0f}ms {g[0] if g else "-"}')
    print(f'  {name}:', ' | '.join(out), flush=True); pump(.5)
def home():
    while state[0] != 1:
        k = 1 if state[0] < 1 else -1
        for l in ['begin', 'move %f' % (.2 * k), 'end %d %f' % (k, 3 * k)]: send(l); pump(1/60)
        pump(1.5)
def measure():
    home()
    for p in (.1, .25, .5, .75, 1, 1.3, -.5): held(p); send('end 0 0'); pump(1)
    for t, v in ((0, 0), (1, .5), (1, 4), (1, 20)):
        home(); held(.3); t0 = time.time(); send(f'end {t} {v}'); track(f'end {t} {v}', t0); print('  state', state, flush=True)
    home(); held(.6); send('move .5'); pump(.1); send('end 1 1'); pump(1.5); print('  back a little, then on: ', state, flush=True)
    home(); held(.6); send('move .7'); pump(.1); send('end 0 0'); pump(1.5); print('  on, then stay: ', state, flush=True)
measure()
subprocess.run(['./mode']); 
if subprocess.run(['./mode', os.environ.get('WIDTH', '1920')]).returncode == 0:
    pump(3); print('state', state); measure()
a.kill()
