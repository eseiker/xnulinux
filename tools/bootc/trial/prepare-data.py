#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""home-partition.sh's, as root: the trial's jobs in a mounted Data volume, and the user's home put where it is tried.

    prepare-data.py DATA HOMEVOL|- WAY PHASE TOKEN UUID|- WAIT

DATA has the user xnu (tools/hosted/gui-user.py). HOMEVOL: the mounted volume for the home, whose UUID is given. In PHASE
first the home moves there; in PHASE second what is there stays, and the new system's own empty home goes. WAY: control
(the home stays), volume (it is /Volumes/XnuHome/xnu), users (the volume is mounted over /Users). WAIT: how many seconds
the virtual machine waits for the login.
"""
import os, plistlib, shutil, subprocess, sys

data, vol, way, phase, token, uuid, wait = sys.argv[1:]
here = os.path.dirname(os.path.abspath(__file__))
trial = data + '/Library/xnutrial'
if not os.path.isfile(data + '/private/var/db/dslocal/nodes/Default/users/xnu.plist'):
    sys.exit('prepare-data.py: %s is no Data volume with the user xnu' % data)


def write(path, text, mode):
    with open(path, 'wb') as f:
        f.write(text)
    os.chown(path, 0, 0)
    os.chmod(path, mode)


def job(path, label, script, **more):
    write(path, plistlib.dumps({'Label': label, 'ProgramArguments': ['/bin/bash', '/Library/xnutrial/' + script],
                                'RunAtLoad': True, **more}), 0o644)


os.makedirs(trial + '/out')
os.chown(trial, 0, 0)
os.chmod(trial, 0o755)
os.chmod(trial + '/out', 0o1777)
for f in ('guest-daemon.sh', 'guest-agent.sh'):
    write(trial + '/' + f, open(os.path.join(here, f), 'rb').read(), 0o755)
write(trial + '/env', ('WAY=%s\nPHASE=%s\nTOKEN=%s\nHOME_UUID=%s\nWAIT=%d\n' % (way, phase, token, uuid, int(wait))).encode(), 0o644)
os.makedirs(data + '/Library/LaunchDaemons', exist_ok=True)
os.makedirs(data + '/Library/LaunchAgents', exist_ok=True)
job(data + '/Library/LaunchDaemons/xnutrial.daemon.plist', 'xnutrial.daemon', 'guest-daemon.sh')
job(data + '/Library/LaunchAgents/xnutrial.agent.plist', 'xnutrial.agent', 'guest-agent.sh', LimitLoadToSessionType='Aqua')
if way == 'control':
    sys.exit()

home = data + '/Users/xnu'
if phase == 'first':
    # (ditto: macOS's copy, with everything a file has there)
    subprocess.run(['ditto', home, vol + '/xnu'], check=True)
    if way == 'users':
        os.makedirs(vol + '/Shared')
        os.chmod(vol + '/Shared', 0o1777)
elif not os.path.isdir(vol + '/xnu'):
    sys.exit('prepare-data.py: the partition that was carried over has no home in it')
shutil.rmtree(home)  # a login that ends up in the system's own home then shows
if way == 'volume':
    p = data + '/private/var/db/dslocal/nodes/Default/users/xnu.plist'
    with open(p, 'rb') as f:
        user = plistlib.load(f)
    user['home'] = ['/Volumes/XnuHome/xnu']
    with open(p, 'wb') as f:
        plistlib.dump(user, f, fmt=plistlib.FMT_BINARY)
else:
    write(data + '/private/etc/fstab', ('UUID=%s /System/Volumes/Data/Users apfs rw\n' % uuid).encode(), 0o644)
