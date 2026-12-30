#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""tools/asahi/layers/layers.py on made-up files in plain directories, as any user: what a new disk gets from its layers,
and what an update takes, replaces and leaves alone."""
import gzip
import io
import json
import os
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, '../../tools/asahi/layers/layers.py')
FIRMLINKS = '/Applications\tApplications\n/Library\tLibrary\n/System/Library/Caches\tSystem/Library/Caches\n/Users\tUsers\n/private\tprivate\n'
STATE = 'private/var/db/xnulinux/layers.json.gz'
DIR, OPAQUE = object(), object()


class Link(str):
    pass


class Hard(str):
    pass


SYSTEM = {
    'usr/share/firmlinks': FIRMLINKS, 'bin/sh': 'sh 1', 'bin/bash': Hard('bin/sh'), 'etc': Link('private/etc'),
    'System/Library/Core/a': 'a 1', 'System/Library/Core/b': 'b 1', 'System/Library/Old/x/y': 'y 1',
    'System/Applications/Chess.app/Contents/Info': 'chess', 'home': Link('/System/Volumes/Data/home'),
}
DATA = {
    'Applications/Safari.app': Link('../System/Cryptexes/App/Safari.app'), 'Library/Fonts/one': 'font 1', 'Library/Fonts/two': 'font 1',
    'Library/Fonts/three': 'font 1', 'Library/Fonts/four': 'font 1', 'Library/Keychains/System.keychain': 'keys 1',
    'private/etc/hosts': 'hosts 1', 'private/etc/motd': '', 'private/etc/gone': 'gone 1',
    'private/var/db/SystemKey': 'key 1', 'Users/xnu/.zshrc': 'zsh 1',
}


class Layers(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.t, self.root = t.name, os.path.join(t.name, 'root')
        os.mkdir(self.root)
        self.n = 0

    def layer(self, files, time=1000):
        self.n += 1
        path = f'{self.t}/{self.n}.tar'
        seen = set()
        with tarfile.open(path, 'w', format=tarfile.PAX_FORMAT) as tar:
            def put(name, kind, data=b'', link='', mode=0o755):
                m = tarfile.TarInfo(name)
                m.type, m.mode, m.size, m.linkname, m.mtime, m.uid, m.gid = kind, mode, len(data), link, time, os.getuid(), os.getgid()
                tar.addfile(m, io.BytesIO(data))
            for name, what in files.items():
                parts = name.split('/')
                for i in range(1, len(parts)):
                    d = '/'.join(parts[:i])
                    if d not in seen and not parts[-1].startswith('.wh.'):
                        seen.add(d)
                        put('./' + d, tarfile.DIRTYPE)
                if what is DIR:
                    seen.add(name)
                    put(name, tarfile.DIRTYPE)
                elif isinstance(what, Link):
                    put(name, tarfile.SYMTYPE, link=str(what))
                elif isinstance(what, Hard):
                    put(name, tarfile.LNKTYPE, link=str(what))
                else:
                    put(name, tarfile.REGTYPE, what.encode(), mode=0o644)
        return path

    def tool(self, *args, ok=True):
        r = subprocess.run([sys.executable, TOOL, *args], capture_output=True, text=True)
        self.assertEqual(r.returncode == 0, ok, r.stdout + r.stderr)
        return r.stdout + r.stderr

    def apply(self, *layers, ok=True):
        return self.tool('apply', '--not-mounted', self.root, *layers, ok=ok)

    def read(self, path):
        with open(f'{self.root}/{path}') as f:
            return f.read()

    def put(self, path, text, time=5000):
        os.makedirs(os.path.dirname(f'{self.root}/{path}'), exist_ok=True)
        with open(f'{self.root}/{path}', 'w') as f:
            f.write(text)
        os.utime(f'{self.root}/{path}', (time, time))

    def there(self, path):
        return os.path.lexists(f'{self.root}/{path}')

    def new(self):
        self.layers = [self.layer(SYSTEM), self.layer(DATA)]
        return self.apply(*self.layers)

    def test_new(self):
        self.new()
        self.assertEqual(self.read('bin/sh'), 'sh 1')
        self.assertEqual(self.read('bin/bash'), 'sh 1')
        self.assertEqual(os.stat(f'{self.root}/bin/bash').st_nlink, 1)
        self.assertEqual(os.readlink(f'{self.root}/home'), '/System/Volumes/Data/home')
        self.assertEqual(self.read('etc/hosts'), 'hosts 1')
        self.assertEqual(os.stat(f'{self.root}/bin/sh').st_mtime, 1000)
        self.assertEqual(os.stat(f'{self.root}/bin').st_mtime, 1000)
        self.assertEqual(os.stat(f'{self.root}/bin/sh').st_mode & 0o7777, 0o644)

    def test_whiteouts(self):
        top = self.layer({'System/Applications/.wh.Chess.app': '', 'System/Library/Core/.wh..wh..opq': '', 'System/Library/Core/c': 'c 2',
                          'System/Library/Old': 'a file now'})
        self.apply(self.layer(SYSTEM), self.layer(DATA), top)
        self.assertFalse(self.there('System/Applications/Chess.app'))
        self.assertEqual(os.listdir(f'{self.root}/System/Library/Core'), ['c'])
        self.assertEqual(self.read('System/Library/Old'), 'a file now')

    def test_same_again_changes_nothing(self):
        self.new()
        self.assertIn('updated: 0 written, 0 removed, 0 kept', self.apply(*self.layers))
        # the same files made on another day are not written again, now or the next time
        later = [self.layer(SYSTEM, 2000), self.layer(DATA, 2000)]
        self.assertIn('updated: 0 written, 0 removed, 0 kept', self.apply(*later))
        self.assertIn('updated: 0 written, 0 removed, 0 kept', self.apply(*later))

    def test_update_of_the_system(self):
        self.new()
        self.put('System/Library/Core/b', 'broken here')
        self.put('System/Library/Core/mine', 'mine')
        system = dict(SYSTEM, **{'System/Library/Core/a': 'a 2', 'System/Library/Core/new': 'new 2'})
        del system['System/Library/Old/x/y'], system['System/Applications/Chess.app/Contents/Info']
        self.apply(self.layer(system, 2000), self.layers[1])
        self.assertEqual([self.read(f'System/Library/Core/{n}') for n in ('a', 'b', 'new', 'mine')], ['a 2', 'b 1', 'new 2', 'mine'])
        self.assertFalse(self.there('System/Library/Old'))
        self.assertFalse(self.there('System/Applications'))

    def test_update_keeps_what_the_user_has(self):
        self.new()
        self.put('Users/xnu/Documents/thesis', 'years of work')
        self.put('Users/xnu/.zshrc', 'mine')
        self.put('Applications/Editor.app/Contents/Info', 'installed')
        self.put('private/etc/hosts', 'my hosts')
        self.put('Library/Fonts/one', 'my font')
        self.put('private/var/db/new', 'made by macOS')
        self.put('Library/Keychains/System.keychain', 'keys and mine')
        os.unlink(f'{self.root}/Library/Fonts/three')
        os.unlink(f'{self.root}/private/var/db/SystemKey')
        data = {k: v.replace(' 1', ' 2') if type(v) is str else v for k, v in DATA.items()}
        del data['private/etc/gone'], data['Library/Fonts/four']
        data['private/var/db/added'] = 'added 2'
        self.put('Library/Fonts/four', 'my fourth')
        out = self.apply(self.layers[0], self.layer(data, 2000))
        for path, text in {'Users/xnu/Documents/thesis': 'years of work', 'Users/xnu/.zshrc': 'mine',
                           'Applications/Editor.app/Contents/Info': 'installed', 'private/etc/hosts': 'my hosts', 'Library/Fonts/one': 'my font',
                           'private/var/db/new': 'made by macOS', 'Library/Keychains/System.keychain': 'keys and mine',
                           'Library/Fonts/two': 'font 2', 'private/var/db/added': 'added 2', 'Library/Fonts/four': 'my fourth'}.items():
            self.assertEqual(self.read(path), text, path)
        for path in ('private/etc/gone', 'Library/Fonts/three', 'private/var/db/SystemKey'):
            self.assertFalse(self.there(path), path)
        for path in ('private/etc/hosts', 'Library/Fonts/one', 'Library/Fonts/three', 'Library/Fonts/four'):
            self.assertIn(f'kept as it is here: {path} (', out)
        self.assertIn(', 4 kept,', out)

    def test_a_keychain_and_its_key_stay_together(self):
        self.new()
        self.put('Library/Keychains/System.keychain', 'keys and mine')
        data = dict(DATA, **{'private/var/db/SystemKey': 'key 2', 'Library/Keychains/System.keychain': 'keys 2'})
        self.apply(self.layers[0], self.layer(data, 2000))
        self.assertEqual(self.read('private/var/db/SystemKey'), 'key 1')
        self.assertEqual(self.read('Library/Keychains/System.keychain'), 'keys and mine')

    def test_back_and_forth(self):
        self.new()
        change = self.layer({'System/Applications/.wh.Chess.app': '', 'private/etc/motd': 'layer 2'}, 2000)
        self.apply(*self.layers, change)
        self.assertEqual((self.read('private/etc/motd'), self.there('System/Applications/Chess.app')), ('layer 2', False))
        self.apply(*self.layers)
        self.assertEqual((self.read('private/etc/motd'), self.read('System/Applications/Chess.app/Contents/Info')), ('', 'chess'))

    def test_nothing_is_written_through_a_link(self):
        self.new()
        outside = f'{self.t}/outside'
        os.makedirs(f'{outside}/Core')
        os.rename(f'{self.root}/Library/Fonts', f'{outside}/Fonts')
        os.symlink(f'{outside}/Fonts', f'{self.root}/Library/Fonts')
        out = self.apply(self.layers[0], self.layer(dict(DATA, **{'Library/Fonts/one': 'font 2', 'Library/Fonts/new': 'font 2'}), 2000))
        self.assertIn('kept as it is here: Library/Fonts/one (', out)
        self.assertEqual(sorted(os.listdir(f'{outside}/Fonts')), ['four', 'one', 'three', 'two'])
        with open(f'{outside}/Fonts/one') as f:
            self.assertEqual(f.read(), 'font 1')

    def test_a_list_changed_from_inside_leads_nowhere(self):
        self.new()
        victim = f'{self.t}/victim'
        with open(victim, 'w') as f:
            f.write('host file')
        with gzip.open(f'{self.root}/{STATE}', 'rt') as f:
            state = json.load(f)
        state['../victim'] = state['bin/sh']
        with gzip.open(f'{self.root}/{STATE}', 'wt') as f:
            json.dump(state, f)
        self.assertIn('a path out of the root', self.apply(*self.layers, ok=False))
        os.unlink(f'{self.root}/{STATE}')
        os.symlink(victim, f'{self.root}/{STATE}')
        self.apply(*self.layers, ok=False)
        with open(victim) as f:
            self.assertEqual(f.read(), 'host file')

    def test_refusals(self):
        self.assertIn('out of the root', self.apply(self.layer({'../x': 'x'}), ok=False))
        self.assertIn('firmlinks', self.apply(self.layer({'bin/sh': 'x'}), ok=False))
        self.assertIn('not the root of a mounted volume', self.tool('apply', self.root, self.layer(SYSTEM), ok=False))
        self.put('something', 'x')
        self.assertIn('not empty', self.apply(self.layer(SYSTEM), ok=False))

    def test_pack(self):
        self.new()
        os.mkfifo(f'{self.root}/private/var/pipe')
        os.makedirs(f'{self.root}/.Spotlight-V100/x')
        out = f'{self.t}/packed.tar'
        self.tool('pack', out, '--tree', f'{self.root}=', '--skip', '/Library', '--tree', f'{self.root}/private/etc/hosts=/etc-hosts',
                  '--whiteout', '/bin/old')
        with tarfile.open(out) as tar:
            names = tar.getnames()
            self.assertEqual(tar.extractfile('bin/sh').read(), b'sh 1')
            self.assertEqual(tar.getmember('home').linkname, '/System/Volumes/Data/home')
        self.assertIn('Library', names)
        self.assertIn('etc-hosts', names)
        self.assertIn('bin/.wh.old', names)
        self.assertFalse([n for n in names if n.startswith(('Library/', '.Spot')) or n.endswith('pipe')])

    def image(self, attributes=0x2100, flags=0, first=5, last=5):
        img, start, guid = f'{self.t}/img', 64 * 512, uuid.UUID('11223344-5566-7788-99AA-BBCCDDEEFF00')
        b = bytearray(1 << 20)
        b[512:520] = b'EFI PART'
        b[512 + 72:512 + 88] = struct.pack('<QII', 2, 4, 128)
        hfs = uuid.UUID('48465300-0000-11AA-AA11-00306543ECAC')
        b[1024 + 128:1024 + 128 + 48] = hfs.bytes_le + guid.bytes_le + struct.pack('<QQ', 64, 1000)
        b[start + 1024:start + 1024 + 16] = struct.pack('>2sHI', b'H+', 4, attributes) + bytes(4) + struct.pack('>I', 2)
        b[start + 1024 + 40:start + 1024 + 44] = struct.pack('>I', 4096)
        b[start + 8192:start + 8196] = struct.pack('>I', flags)
        b[start + 8192 + 36:start + 8192 + 44] = struct.pack('>Q', 16384)
        b[start + 16384:start + 16384 + 24] = b'xLNJ' + struct.pack('<IQQ', 0x12345678, first, last)
        with open(img, 'wb') as f:
            f.write(b)
        return img

    def test_volume(self):
        self.assertEqual(self.tool('volume', self.image()).strip(), '11223344-5566-7788-99AA-BBCCDDEEFF00')
        self.assertIn('journal is not empty', self.tool('volume', self.image(last=6), ok=False))
        self.assertIn('not unmounted cleanly', self.tool('volume', self.image(attributes=0x2000), ok=False))
        self.tool('volume', self.image(flags=4, last=6))


if __name__ == '__main__':
    unittest.main()
