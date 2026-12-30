#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""The user's partition at the end of a macOS disk image, and its way onto the image of another system.

    homepart.py add DISK GB        a new partition of GB GiB behind all the others (its container is macOS's to make)
    homepart.py carry DISK OLD     DISK, a copy of a new system's image without such a partition, gets the one of OLD
    homepart.py show DISK          "NUMBER OFFSET SIZE" (bytes) of it

A partition table (GPT) has its second copy at the disk's end: the file grows, and that copy moves. The partitions there
are stay where they are. What is carried shares its blocks with OLD where the filesystem can (Linux: btrfs, XFS), and is
copied without its holes elsewhere. DISK is a file nothing has attached or open. Python 3.9, as Apple's tools have it.
"""
import errno, os, struct, sys, uuid, zlib

APFS = uuid.UUID('7C3457EF-0000-11AA-AA11-00306543ECAC').bytes_le
NAME = 'XnuHome'
MB = 1 << 20
CHUNK = 4 * MB


def die(why):
    sys.exit('homepart.py: ' + why)


class Disk:
    def __init__(self, path, write=False):
        self.path, self.f = path, open(path, 'r+b' if write else 'rb')
        for self.bs in (512, 4096):
            self.head = bytearray(self.at(self.bs, 92))
            if self.head[:8] == b'EFI PART':
                break
        else:
            die('%s has no GPT' % path)
        crc, = struct.unpack_from('<I', self.head, 16)
        blank = bytes(self.head[:16]) + bytes(4) + bytes(self.head[20:])
        if struct.unpack_from('<I', self.head, 12)[0] != 92 or zlib.crc32(blank) != crc:
            die('%s: its GPT header is damaged' % path)
        lba, self.count, self.esize, crc = struct.unpack_from('<QIII', self.head, 72)
        self.table = bytearray(self.at(lba * self.bs, self.count * self.esize))
        if lba != 2 or zlib.crc32(bytes(self.table)) != crc:
            die('%s: its partition table is damaged' % path)

    def at(self, offset, size):
        self.f.seek(offset)
        return self.f.read(size)

    def parts(self):
        for i in range(self.count):
            e = self.table[i * self.esize:(i + 1) * self.esize]
            if any(e[:16]):
                first, last = struct.unpack_from('<QQ', e, 32)
                yield i, bytes(e), first * self.bs, (last + 1) * self.bs

    def home(self):
        for i, e, start, end in self.parts():
            if e[:16] == APFS and e[56:128].decode('utf-16-le').rstrip('\0') == NAME:
                return i, e, start, end
        return None

    def append(self, size, entry=None):
        """A partition of size bytes behind the last one: its number and offset."""
        if self.home():
            die('%s has a partition %s already' % (self.path, NAME))
        used = {i for i, *_ in self.parts()}
        i = max(used) + 1
        if i >= self.count:
            die('%s: no room in its partition table' % self.path)
        array = -(-len(self.table) // self.bs)
        start = -(-max(end for *_, end in self.parts()) // MB) * MB
        # (the first copy's place for the old second one, which would be found in the new partition, is written over below)
        end = start + size
        total = -(-(end + (array + 1) * self.bs) // MB) * MB
        if total < os.path.getsize(self.path):
            die('%s has %d MiB behind its last partition' % (self.path, (os.path.getsize(self.path) - start) // MB))
        old = struct.unpack_from('<Q', self.head, 32)[0]
        entry = bytearray(entry or APFS + uuid.uuid4().bytes_le + bytes(self.esize - 32))
        struct.pack_into('<QQQ', entry, 32, start // self.bs, end // self.bs - 1, 0)
        entry[56:128] = NAME.encode('utf-16-le').ljust(72, b'\0')
        self.table[i * self.esize:(i + 1) * self.esize] = entry
        last = total // self.bs - 1
        self.f.truncate(total)
        self.f.seek((old - array) * self.bs)
        self.f.write(bytes((array + 1) * self.bs))
        # the second copy first: a stop in between leaves the old table whole
        for me, other, table in ((last, 1, last - array), (1, last, 2)):
            h = self.head
            struct.pack_into('<QQ', h, 24, me, other)
            struct.pack_into('<Q', h, 48, last - array - 1)
            struct.pack_into('<Q', h, 72, table)
            struct.pack_into('<I', h, 88, zlib.crc32(bytes(self.table)))
            struct.pack_into('<I', h, 16, 0)
            struct.pack_into('<I', h, 16, zlib.crc32(bytes(h)))
            self.f.seek(table * self.bs)
            self.f.write(self.table)
            self.f.seek(me * self.bs)
            self.f.write(bytes(h).ljust(self.bs, b'\0'))
        # the protective MBR: one partition over the whole disk
        self.f.seek(446 + 12)
        self.f.write(struct.pack('<I', min(last, 0xffffffff)))
        self.f.flush()
        return i + 1, start


def copy(src, a, dst, b, size):
    """size bytes from a in src to b in dst, which is a hole there: shared, or copied without zeros."""
    if sys.platform == 'linux':
        import fcntl
        try:
            fcntl.ioctl(dst, 0x4020940D, struct.pack('qQQQ', src.fileno(), a, size, b))  # FICLONERANGE
            return 'shared'
        except OSError:
            pass
    os.fsync(src.fileno())  # (APFS tells holes from data by what is on the disk already)
    zero, n = bytes(CHUNK), 0
    while n < size:
        if hasattr(os, 'SEEK_DATA'):  # over the holes, unread
            try:
                n = max(n, os.lseek(src.fileno(), a + n, os.SEEK_DATA) - a)
            except OSError as e:
                if e.errno == errno.ENXIO:  # none but holes to the end
                    break
            if n >= size:
                break
        src.seek(a + n)
        d = src.read(min(CHUNK, size - n))
        if not d:
            die('%s ends in its partition' % src.name)
        if d != zero[:len(d)]:
            dst.seek(b + n)
            dst.write(d)
        n += len(d)
    dst.flush()
    return 'copied'


def main(a):
    if len(a) == 3 and a[0] == 'add' and a[2].isdigit() and int(a[2]):
        d = Disk(a[1], True)
        n, start = d.append(int(a[2]) << 30)
        print(n, start, int(a[2]) << 30)
    elif len(a) == 3 and a[0] == 'carry':
        old, new = Disk(a[2]), Disk(a[1], True)
        if os.path.samefile(a[1], a[2]):
            die('the two are one file')
        h = old.home() or die('%s has no partition %s' % (a[2], NAME))
        if old.bs != new.bs:
            die('blocks of %d and %d bytes' % (old.bs, new.bs))
        _, entry, start, end = h
        n, at = new.append(end - start, entry)
        how = copy(old.f, start, new.f, at, end - start)
        os.fsync(new.f.fileno())
        print(n, at, end - start, how)
    elif len(a) == 2 and a[0] == 'show':
        h = Disk(a[1]).home() or die('%s has no partition %s' % (a[1], NAME))
        print(h[0] + 1, h[2], h[3] - h[2])
    else:
        sys.exit(__doc__.strip())


main(sys.argv[1:])
