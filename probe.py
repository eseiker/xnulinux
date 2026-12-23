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
shot('start')
swipe('next-held', .25, .3, 1, 2, hold=1)
swipe('next-held2', .5, .5, -1, -2, hold=1)
def custom(name, lines, wait=1.5):
    was = state
    for l in lines: send(l); pump(1 / 60)
    pump(wait); print(f'{name}: {was} -> {state}', flush=True)
up = ['begin'] + ['move %f' % (i * .02) for i in range(1, 16)]
def home():
    while state[0] != 1: custom('home', ['begin', 'move %f' % (.2 if state[0] < 1 else -.2), 'end 1 %f' % (3 if state[0] < 1 else -3)])
for name, l in (('v-4', up + ['end 0 -4']), ('v-30', up + ['end 0 -30']), ('cancel', up + ['cancel']), ('back to 0, end', up + ['move 0', 'end 0 0']),
                ('back to 0, end v-1', up + ['move 0', 'end 0 -1']), ('back to 0.01, end', up + ['move .01', 'end 0 0']), ('back .1 v-1', up + ['move .2', 'move .1', 'end 0 -1']),
                ('back below 0', up + ['move -.001', 'end 0 0']), ('back below 0 v', up + ['move -.001', 'end 0 -1'])):
    home(); custom(name, l)
a.kill()
