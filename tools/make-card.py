#!/usr/bin/env python3
"""Put files from the computer on a memory card image for the phone (-drive if=none,id=card,format=raw,file=CARD.img).

  tools/make-card.py CARD.img [FILE...]     make the card if it does not exist, then copy the files into its root folder
  tools/make-card.py CARD.img --list        list the root folder

The card is 512 MB: one FAT16 partition, as on the cards that came with the phones. A file of the same name is replaced; everything
else on the card stays. Do not use it while the phone is running.
"""
import argparse
import struct
import sys
import time
from pathlib import Path

SECTORS, FIRST, CLUSTER, RESERVED, ROOT = 1 << 20, 8192, 16, 8, 512     # sectors, partition start, sectors a cluster, root entries


def create(path):
    size = SECTORS - FIRST
    fat = ((size - RESERVED - ROOT // 16) // CLUSTER + 2) * 2 // 512 + 1
    boot = struct.pack('<3s8sHBHBHHBHHHIIBBBI11s8s', b'\xeb\x3c\x90', b'MSDOS5.0', 512, CLUSTER, RESERVED, 2, ROOT, 0, 0xf8, fat, 63, 255,
                       FIRST, size, 0x80, 0, 0x29, int(time.time()) & 0xffffffff, b'NO NAME    ', b'FAT16   ')
    entry = struct.pack('<B3sB3sII', 0, b'\xfe\xff\xff', 6, b'\xfe\xff\xff', FIRST, size)
    with open(path, 'wb') as out:
        out.truncate(SECTORS * 512)
        out.seek(446)
        out.write(entry + bytes(48) + b'\x55\xaa')
        out.seek(FIRST * 512)
        out.write(boot.ljust(510, b'\0') + b'\x55\xaa')
        for i in range(2):
            out.seek((FIRST + RESERVED + i * fat) * 512)
            out.write(b'\xf8\xff\xff\xff')


class Card:
    def __init__(self, path):
        self.file = open(path, 'r+b')
        mbr = self.read(0, 512)
        start = struct.unpack_from('<I', mbr, 454)[0] if mbr[450] in (4, 6, 14) else 0
        boot = self.read(start * 512, 512)
        sector, self.cluster, reserved, self.fats, self.entries, small, _, self.fat_size = struct.unpack_from('<HBHBHHBH', boot, 11)
        if boot[510:] != b'\x55\xaa' or sector != 512 or not self.fat_size or not self.cluster or not self.entries:
            raise ValueError('this card is not FAT16')
        self.fat_at = (start + reserved) * 512
        self.root_at = self.fat_at + self.fats * self.fat_size * 512
        self.data_at = self.root_at + self.entries * 32
        total = small or struct.unpack_from('<I', boot, 32)[0]
        count = (total - reserved - self.fats * self.fat_size - self.entries // 16) // self.cluster
        if count < 4085:
            raise ValueError('this card is not FAT16')
        self.fat = list(struct.unpack(f'<{count + 2}H', self.read(self.fat_at, 2 * (count + 2))))
        self.root = bytearray(self.read(self.root_at, self.entries * 32))

    def read(self, at, length):
        self.file.seek(at)
        return self.file.read(length)

    def items(self):
        """(name, 8.3 name, index of the first entry, index of the short entry) for each file and folder"""
        long, first = {}, None
        for i in range(self.entries):
            e = self.root[32 * i:32 * i + 32]
            if e[0] == 0:
                return
            if e[0] == 0xe5:
                long, first = {}, None
            elif e[11] == 0x0f:
                first = i if first is None else first
                long[e[0] & 0x3f] = e[1:11] + e[14:26] + e[28:32]
            else:
                name = b''.join(long[k] for k in sorted(long)).decode('utf-16-le', 'replace').split('\0')[0]
                short = bytes(e[:11])
                plain = short[:8].decode('latin1').rstrip() + ('.' + short[8:].decode('latin1').rstrip()).rstrip('.')
                if not e[11] & 8:
                    yield name or plain, short, i if first is None else first, i
                long, first = {}, None

    def remove(self, name):
        for item, _, first, last in list(self.items()):
            if item.lower() == name.lower():
                if self.root[32 * last + 11] & 0x10:
                    raise ValueError(f'{name} is a folder on the card')
                cluster = struct.unpack_from('<H', self.root, 32 * last + 26)[0]
                while 2 <= cluster < 0xfff0:
                    self.fat[cluster], cluster = 0, self.fat[cluster]
                for i in range(first, last + 1):
                    self.root[32 * i] = 0xe5

    def add(self, path):
        name, data = Path(path).name, Path(path).read_bytes()
        self.remove(name)
        size = self.cluster * 512
        free = [i for i in range(2, len(self.fat)) if not self.fat[i]][:(len(data) + size - 1) // size]
        if len(free) * size < len(data):
            raise ValueError(f'no room on the card for {name}')
        used = {short for _, short, _, _ in self.items()}
        stem, _, ext = name.rpartition('.') if '.' in name else (name, '', '')
        clean = lambda text: ''.join(c for c in text.upper() if c.isascii() and (c.isalnum() or c in '_-')).encode()
        for n in range(1, 100000):
            tail = f'~{n}'.encode()
            short = (clean(stem)[:8 - len(tail)] + tail).ljust(8) + clean(ext)[:3].ljust(3)
            if short not in used:
                break
        check = 0
        for c in short:
            check = ((check >> 1) + ((check & 1) << 7) + c) & 0xff
        text = name.encode('utf-16-le')
        parts = [text[i:i + 26] for i in range(0, len(text), 26)]
        entries = []
        for i, part in enumerate(parts):
            part = (part + b'\0\0' if len(part) < 26 else part).ljust(26, b'\xff')
            entries.insert(0, bytes([(i + 1) | (0x40 if i == len(parts) - 1 else 0)]) + part[:10] + b'\x0f\0' + bytes([check]) + part[10:22]
                           + b'\0\0' + part[22:])
        t = time.localtime()
        stamp = (t.tm_hour << 11 | t.tm_min << 5 | t.tm_sec // 2, (t.tm_year - 1980) << 9 | t.tm_mon << 5 | t.tm_mday)
        entries.append(short + struct.pack('<BBBHHHHHHHI', 0x20, 0, 0, *stamp, stamp[1], 0, *stamp, free[0] if free else 0, len(data)))
        run = 0
        for i in range(self.entries):
            run = run + 1 if self.root[32 * i] in (0, 0xe5) else 0
            if run == len(entries):
                break
        else:
            raise ValueError('the root folder of the card is full')
        first = i - run + 1
        self.root[32 * first:32 * (i + 1)] = b''.join(entries)
        for i, cluster in enumerate(free):
            self.fat[cluster] = free[i + 1] if i + 1 < len(free) else 0xffff
            self.file.seek(self.data_at + (cluster - 2) * size)
            self.file.write(data[i * size:(i + 1) * size].ljust(size, b'\0'))

    def save(self):
        fat = struct.pack(f'<{len(self.fat)}H', *self.fat)
        for i in range(self.fats):
            self.file.seek(self.fat_at + i * self.fat_size * 512)
            self.file.write(fat)
        self.file.seek(self.root_at)
        self.file.write(self.root)
        self.file.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('card')
    parser.add_argument('files', nargs='*')
    parser.add_argument('--list', action='store_true')
    args = parser.parse_args()
    if not Path(args.card).exists() and not args.list:
        create(args.card)
    try:
        card = Card(args.card)
        for path in args.files:
            card.add(path)
        if args.files:
            card.save()
            card = Card(args.card)
        for name, _, _, i in card.items():
            print(f"{struct.unpack_from('<I', card.root, 32 * i + 28)[0]:10d}  {name}")
    except (OSError, ValueError) as error:
        sys.exit(f'make-card.py: {error}')


if __name__ == '__main__':
    main()
