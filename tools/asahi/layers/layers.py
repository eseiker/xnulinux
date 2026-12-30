#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""macOS's files as OCI layers: made on a Mac, put onto a mounted volume on Linux or a Mac (export.sh, disk.sh).

    layers.py pack OUT.tar [--tree DIR=PATH]... [--skip PATH]... [--whiteout PATH]... [--root-owned]
        One layer: each DIR's files as PATH and below (PATH empty: the root). --skip leaves out what is in the directory
        PATH (the directory itself stays). --whiteout says that PATH of the layers below is gone (OCI's .wh. files).
    layers.py apply ROOT LAYER.tar...
        ROOT, the root of a mounted volume, becomes what the layers say, the first at the bottom. ROOT keeps the list
        of what was put there (STATE); with one there already, this is an update from those layers to these.
    layers.py volume IMG
        The GUID of the disk image's one HFS+ partition. Fails unless the volume was unmounted cleanly and its journal is
        empty: Linux neither replays a journal nor stops for one, and XNU would replay it over what Linux wrote.

An update has no firmlinks and no second volume to keep the user's files on, so it decides by path, as bootc does for
/usr, /etc and /var. Apple's own list of what is the user's side of the system (usr/share/firmlinks) divides them:
  the system     what is not in that list: becomes what the new layers say. Files that no layer brought stay.
  merged         what is in it: a file changed, removed or made since the last layers stays so; the others follow the layers.
  seeded         SEEDED: from the first layers only, then the running system's own. An update adds what never was there.
Extended attributes, ACLs and BSD flags are not kept, and every hard link becomes a file of its own (Linux's hfsplus
writes hard links in a way XNU's hfs then finds corrupt: scripts/mk-puredarwin-disk.sh).
"""
import argparse
import gzip
import hashlib
import io
import json
import os
import stat
import struct
import sys
import tarfile
import uuid

FIRMLINKS = 'usr/share/firmlinks'
STATE = 'private/var/db/xnulinux/layers.json.gz'
# The keychains and preferences of the machine go with /private/var: the system keychain opens only with the key there.
SEEDED = ('private/var', 'Users', 'Library/Keychains', 'Library/Preferences')
# What macOS keeps at a volume's root about that volume, not about the system on it
VOLUME_OWN = {'.Spotlight-V100', '.fseventsd', '.DocumentRevisions-V100', '.TemporaryItems', '.Trashes'}
HFS_PLUS = uuid.UUID('48465300-0000-11AA-AA11-00306543ECAC')
CHUNK = 1 << 20


# ---- a layer from directories
def pack(args):
    skipped, unreadable = 0, []
    skip = {p.strip('/') for p in args.skip}
    with tarfile.open(args.out, 'x', format=tarfile.PAX_FORMAT) as tar:
        def member(name, st, kind):
            m = tarfile.TarInfo(name)
            m.type, m.mode, m.mtime = kind, stat.S_IMODE(st.st_mode), int(st.st_mtime)
            m.uid, m.gid = (0, 0) if args.root_owned else (st.st_uid, st.st_gid)
            return m

        def add(path, name):
            nonlocal skipped
            st = os.lstat(path)
            if stat.S_ISDIR(st.st_mode):
                if name:
                    tar.addfile(member(name, st, tarfile.DIRTYPE))
                if name in skip:
                    return
                try:
                    entries = sorted(os.listdir(path))
                except PermissionError:		# a data vault: macOS keeps these from root too
                    unreadable.append(name + '/')
                    return
                for e in entries:
                    if name or e not in VOLUME_OWN:
                        add(os.path.join(path, e), f'{name}/{e}' if name else e)
            elif stat.S_ISLNK(st.st_mode):
                m = member(name, st, tarfile.SYMTYPE)
                m.linkname = os.readlink(path)
                tar.addfile(m)
            elif stat.S_ISREG(st.st_mode):
                try:
                    f = open(path, 'rb')
                except PermissionError:
                    unreadable.append(name)
                    return
                with f:
                    m = member(name, st, tarfile.REGTYPE)
                    m.size = st.st_size
                    tar.addfile(m, f)
            else:
                skipped += 1		# a socket, a fifo, a device: made anew by who uses it
            tar.members = []

        for t in args.tree:
            source, _, name = t.partition('=')
            add(source, name.strip('/'))
        for w in args.whiteout:
            head, _, tail = w.strip('/').rpartition('/')
            m = tarfile.TarInfo(f'{head}/.wh.{tail}' if head else f'.wh.{tail}')
            tar.addfile(m, io.BytesIO())
    for n in unreadable:
        print(f'not readable, left out: {n}', file=sys.stderr)
    print(f'{args.out}: {os.path.getsize(args.out) >> 20} MB, {len(unreadable)} not readable, {skipped} sockets and devices left out')


# ---- layers to one list of files
class Entry:
    """What a layer says of one path. kind: d, f or l; what: a file's SHA-256 or a link's target."""
    __slots__ = ('kind', 'mode', 'uid', 'gid', 'mtime', 'size', 'what', 'layer', 'offset')

    def __init__(self, kind, mode, uid, gid, mtime, size=0, what='', layer=None, offset=0):
        self.kind, self.mode, self.uid, self.gid, self.mtime = kind, mode, uid, gid, mtime
        self.size, self.what, self.layer, self.offset = size, what, layer, offset

    def saved(self):
        return [self.kind, self.mode, self.uid, self.gid, self.mtime, self.size, self.what]

    def says_same(self, other):
        return self.kind == other.kind and self.what == other.what and self.size == other.size and \
            (self.kind == 'l' or (self.mode, self.uid, self.gid) == (other.mode, other.uid, other.gid))


def ancestors(path):
    i = path.find('/')
    while i >= 0:
        yield path[:i]
        i = path.find('/', i + 1)


def under(path, places):
    return path in places or any(a in places for a in ancestors(path))


def member_path(name, layer):
    parts = [p for p in name.split('/') if p not in ('', '.')]
    if '..' in parts:
        sys.exit(f'{layer}: {name}: a path out of the root')
    return '/'.join(parts)


def read_layer(path, number):
    """The layer's own entries, the paths it takes away from the layers below and the directories it empties."""
    entries, gone, opaque = {}, set(), set()
    with tarfile.open(path, 'r:') as tar:
        for m in tar:
            tar.members = []
            name = member_path(m.name, path)
            head, _, tail = name.rpartition('/')
            if tail == '.wh..wh..opq':
                opaque.add(head)
                continue
            if tail.startswith('.wh.'):
                gone.add(f'{head}/{tail[4:]}' if head else tail[4:])
                continue
            if not name:
                continue
            about = (stat.S_IMODE(m.mode), m.uid, m.gid, int(m.mtime))
            if m.isdir():
                entries[name] = Entry('d', *about)
            elif m.issym():
                entries[name] = Entry('l', *about, what=m.linkname)
            elif m.islnk():
                target = entries.get(member_path(m.linkname, path))
                if target is None or target.kind != 'f':
                    sys.exit(f'{path}: {name}: a hard link to {m.linkname}, which is not a file before it in the layer')
                entries[name] = target
            elif m.isreg() and not m.issparse():
                digest, f, left = hashlib.sha256(), tar.fileobj, m.size
                f.seek(m.offset_data)
                while left:
                    b = f.read(min(CHUNK, left))
                    if not b:
                        sys.exit(f'{path}: ends in the middle of {name}')
                    digest.update(b)
                    left -= len(b)
                entries[name] = Entry('f', *about, m.size, digest.hexdigest(), number, m.offset_data)
            else:
                sys.exit(f'{path}: {name}: neither a file, a directory nor a link')
    return entries, gone, opaque


def merge(layers):
    want = {}
    for number, path in enumerate(layers):
        entries, gone, opaque = read_layer(path, number)
        if number:
            gone |= {p for p, e in entries.items() if e.kind != 'd' and p in want and want[p].kind == 'd'}
            want = {p: e for p, e in want.items()
                    if not under(p, gone) and not any(a in opaque for a in ancestors(p)) and '' not in opaque}
        want.update(entries)
        print(f'{os.path.basename(path)}: {len(entries)} entries, {len(gone)} taken away', flush=True)
    for p in list(want):
        for a in ancestors(p):
            if a not in want:
                want[a] = Entry('d', 0o755, 0, 0, 0)
            elif want[a].kind != 'd':
                sys.exit(f'{p}: the layers have {a} as something other than a directory')
    return want


# ---- the list onto a volume
class Volume:
    def __init__(self, root, layers):
        self.root, self.layers = root, layers
        self.kept, self.written, self.removed, self.dirs = [], 0, 0, []
        self.real = {''}		# directories seen to be directories, not links out of the volume

    def at(self, path):
        return os.path.join(self.root, path)

    def parent(self, path):
        """Whether path's directory is there and is reached without following a link (which could lead out of ROOT)."""
        for a in ancestors(path):
            if a in self.real:
                continue
            try:
                if not stat.S_ISDIR(os.lstat(self.at(a)).st_mode):
                    return False
            except FileNotFoundError:
                return False
            self.real.add(a)
        return True

    def stat(self, path):
        try:
            return os.lstat(self.at(path)) if self.parent(path) else None
        except FileNotFoundError:
            return None

    def is_still(self, path, entry, st, thorough=True):
        """Whether the volume has path as entry put it there. A file with another time is read, if thorough."""
        if st is None or stat.S_IFMT(st.st_mode) != {'d': stat.S_IFDIR, 'f': stat.S_IFREG, 'l': stat.S_IFLNK}[entry.kind]:
            return False
        if entry.kind == 'l':
            return os.readlink(self.at(path)) == entry.what
        if (stat.S_IMODE(st.st_mode), st.st_uid, st.st_gid) != (entry.mode, entry.uid, entry.gid):
            return False
        if entry.kind == 'd':
            return True
        if st.st_size != entry.size:
            return False
        if int(st.st_mtime) == entry.mtime:
            return True
        if not thorough:
            return False
        digest = hashlib.sha256()
        with open(self.at(path), 'rb') as f:
            for b in iter(lambda: f.read(CHUNK), b''):
                digest.update(b)
        return digest.hexdigest() == entry.what

    def remove(self, path, st):
        """False: a directory with something in it that the layers did not bring."""
        if stat.S_ISDIR(st.st_mode):
            try:
                os.rmdir(self.at(path))
            except OSError:
                if os.listdir(self.at(path)):
                    return False
                raise
            self.real.discard(path)
        else:
            os.unlink(self.at(path))
        self.removed += 1
        return True

    def write(self, path, e, st):
        """False: a directory with other files is where a file or a link should go."""
        p = self.at(path)
        if st is not None and stat.S_ISDIR(st.st_mode) != (e.kind == 'd') and not self.remove(path, st):
            return False
        if e.kind == 'd':
            if st is None or not stat.S_ISDIR(st.st_mode):
                os.mkdir(p)
            self.dirs.append((path, e))
        else:
            new = f'{os.path.dirname(p)}/.xnulinux-new'
            if e.kind == 'l':
                os.symlink(e.what, new)
            else:
                f, left = self.layers[e.layer], e.size
                f.seek(e.offset)
                with open(new, 'xb') as out:
                    while left:
                        b = f.read(min(CHUNK, left))
                        out.write(b)
                        left -= len(b)
            p, final = new, p
        os.chown(p, e.uid, e.gid, follow_symlinks=False)
        if e.kind != 'l':
            os.chmod(p, e.mode)		# after chown, which clears setuid
        if e.kind != 'd':
            os.utime(p, (e.mtime, e.mtime), follow_symlinks=False)
            os.rename(p, final)
        self.written += 1
        return True


def update(volume, have, want, merged):
    """The volume from have (what the last layers put there, empty for a new one) to want. Returns the next have."""
    seeded = set(SEEDED)
    now = {}
    for path in sorted(have, reverse=True):		# what is in a directory before the directory
        old = have[path]
        if under(path, seeded):
            now[path] = old
            continue
        if path in want:
            continue
        st = volume.stat(path)
        if st is None:
            continue
        ours = not under(path, merged)
        if (old.kind != 'd' and not ours and not volume.is_still(path, old, st)) or not volume.remove(path, st):
            volume.kept.append((path, 'not in the new layers any more'))
    # directories first, then the files in the order they have in the layers
    for path in sorted(want, key=lambda p: (0, 0, 0, p) if want[p].kind == 'd' else (1, want[p].layer or 0, want[p].offset, p)):
        new, old = want[path], have.get(path)
        st = volume.stat(path)
        if under(path, seeded):
            if not have or (old is None and st is None and volume.parent(path)):
                now[path] = new
                if not volume.write(path, new, st):
                    sys.exit(f'{path}: a directory with files in it is in the way')
            continue
        ours = not under(path, merged)
        now[path] = new
        if old is not None and old.says_same(new):
            now[path] = old			# with the time the volume has it with
            if not ours or volume.is_still(path, old, st, thorough=False):
                continue
        elif not ours and have:
            if not volume.parent(path):
                volume.kept.append((path, 'its directory was removed or replaced'))
                continue
            if old is None and st is not None and new.kind == 'd' and stat.S_ISDIR(st.st_mode):
                continue
            if volume.is_still(path, new, st):
                continue
            if not (volume.is_still(path, old, st) if old else st is None):
                volume.kept.append((path, 'changed here and in the new layers'))
                continue
        if not volume.parent(path):
            sys.exit(f'{path}: its directory is a link or not there')
        now[path] = new
        if not volume.write(path, new, st):
            sys.exit(f'{path}: a directory with files in it is in the way')
    for path, e in reversed(volume.dirs):
        os.utime(volume.at(path), (e.mtime, e.mtime))
    return now


def apply(args):
    root = os.path.realpath(args.root)
    if root == '/' or not os.path.ismount(root) and not args.not_mounted:
        sys.exit(f'{args.root}: not the root of a mounted volume')
    want = merge(args.layers)
    if STATE in want or FIRMLINKS not in want or want[FIRMLINKS].kind != 'f':
        sys.exit(f'the layers must have {FIRMLINKS}, a file, and not {STATE}')
    files = [open(p, 'rb') for p in args.layers]
    files[want[FIRMLINKS].layer].seek(want[FIRMLINKS].offset)
    lines = files[want[FIRMLINKS].layer].read(want[FIRMLINKS].size).decode().splitlines()
    merged = {line.split('\t')[0].strip('/') for line in lines if line.strip()}
    volume = Volume(root, files)
    have = {}
    st = volume.stat(STATE)
    if st is not None:
        # the hosted system could have written this list: it must not lead this run, which is root, out of ROOT
        if not stat.S_ISREG(st.st_mode):
            sys.exit(f'{STATE}: not a file')
        with gzip.open(volume.at(STATE), 'rt') as f:
            have = {member_path(p, STATE): Entry(*e) for p, e in json.load(f).items()}
    elif [n for n in os.listdir(root) if n not in VOLUME_OWN | {'.journal', '.journal_info_block'} and 'HFS+ Private' not in n]:
        sys.exit(f'{args.root}: not empty, and no list of what layers put there ({STATE})')
    now = update(volume, have, want, merged)
    for d in ancestors(STATE):
        if volume.stat(d) is None and volume.parent(d):
            os.mkdir(volume.at(d), 0o755)
    if not volume.parent(STATE):
        sys.exit(f'{STATE}: its directory is a link')
    if volume.stat(STATE) is not None:
        os.unlink(volume.at(STATE))
    with open(volume.at(STATE), 'xb') as f, gzip.open(f, 'wt') as g:
        json.dump({p: e.saved() for p, e in now.items()}, g)
    for path, why in volume.kept:
        print(f'kept as it is here: {path} ({why})')
    print(f'{"updated" if have else "new"}: {volume.written} written, {volume.removed} removed, {len(volume.kept)} kept, '
          f'{len(now)} entries from {len(args.layers)} layers')


# ---- the disk image, from outside
def volume_state(args):
    with open(args.img, 'rb') as f:
        f.seek(512)
        head = f.read(92)
        if head[:8] != b'EFI PART':
            sys.exit(f'{args.img}: no GUID partition table')
        lba, count, size = struct.unpack('<QII', head[72:88])
        f.seek(lba * 512)
        hfs = [e for e in (f.read(size) for _ in range(count)) if uuid.UUID(bytes_le=e[:16]) == HFS_PLUS]
        if len(hfs) != 1:
            sys.exit(f'{args.img}: {len(hfs)} HFS+ partitions, expected 1')
        start = struct.unpack('<Q', hfs[0][32:40])[0] * 512
        f.seek(start + 1024)
        head = f.read(512)
        attributes, info, block = (struct.unpack('>I', head[i:i + 4])[0] for i in (4, 12, 40))
        if head[:2] != b'H+' or not attributes & 0x2000:
            sys.exit(f'{args.img}: not an HFS+ volume with a journal')
        if not attributes & 0x100 or attributes & 0x800:
            sys.exit(f'{args.img}: not unmounted cleanly: start macOS from it once more and shut it down from the Apple menu')
        f.seek(start + info * block)
        flags, = struct.unpack('>I', f.read(4))
        f.seek(start + info * block + 36)
        offset, = struct.unpack('>Q', f.read(8))
        f.seek(start + offset)
        journal = f.read(24)
        if not flags & 4:			# 4: to be initialised by the first mount
            order = {b'xLNJ': '<', b'JNLx': '>'}.get(journal[:4])
            if order is None:
                sys.exit(f'{args.img}: the journal has no header')
            first, last = struct.unpack(order + 'QQ', journal[8:24])
            if first != last:
                sys.exit(f'{args.img}: the journal is not empty: start macOS from it once more and shut it down from the Apple menu')
    print(str(uuid.UUID(bytes_le=hfs[0][16:32])).upper())


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    p = commands.add_parser('pack')
    p.add_argument('out')
    for o in ('--tree', '--skip', '--whiteout'):
        p.add_argument(o, action='append', default=[])
    p.add_argument('--root-owned', action='store_true')
    p.set_defaults(run=pack)
    p = commands.add_parser('apply')
    p.add_argument('root')
    p.add_argument('layers', nargs='+')
    p.add_argument('--not-mounted', action='store_true', help='ROOT is a plain directory (the tests)')
    p.set_defaults(run=apply)
    p = commands.add_parser('volume')
    p.add_argument('img')
    p.set_defaults(run=volume_state)
    args = parser.parse_args()
    args.run(args)


if __name__ == '__main__':
    main()
