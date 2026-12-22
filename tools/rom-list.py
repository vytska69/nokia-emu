#!/usr/bin/env python3
"""List the files of a Symbian core ROM image (as unpacked by fpsx-extract.py: the SOS+CORE area).

  tools/rom-list.py firmware/c5-00/x/core/SOS_CORE@00e40000.bin [--find NAME]

The area starts with Nokia's own image header; the Symbian ROM loader header ("EPOCARM4ROM", 256 bytes) follows, then the ROM
itself (TRomHeader, e32rom.h), linked to run at iRomBase. The root directory list (iRomRootDirectoryList) points to one
directory per hardware variant; a directory is TRomDir: a size, then TRomEntry records (size, linear address, attributes, name
length, UTF-16 name, padded to 4 bytes). Entries with KEntryAttDir (0x10) are directories.

Only the unpaged part of a demand-paged ROM is stored uncompressed; addresses that fall outside the image are reported, not read.
"""
import argparse
import struct
import sys
from pathlib import Path

KEntryAttDir = 0x10


class Rom:
    def __init__(self, data):
        loader = data.find(b'EPOCARM4ROM')
        if loader < 0:
            raise ValueError('no EPOCARM4ROM loader header')
        self.data = data
        self.start = loader + 0x100                      # TRomHeader (and the exception vectors) after the loader header
        words = struct.unpack_from('<64I', data, self.start + 0x80)
        # Field order, as checked on RM-645 071.005: iTime (8 bytes, from 0x80), one more word, then iRomBase (0x8c), iRomSize,
        # the root directory list, iKernDataAddress, iKernelLimit, iPrimaryFile, iSecondaryFile, iCheckSum.
        self.base, self.size, self.root, self.kern_data, self.kern_limit, self.primary, self.secondary = words[3:10]
        self.time = words[0] | words[1] << 32

    def at(self, address, length):
        offset = self.start + address - self.base
        if address < self.base or offset + length > len(self.data):
            return None
        return self.data[offset:offset + length]

    def u32(self, address):
        raw = self.at(address, 4)
        return None if raw is None else struct.unpack('<I', raw)[0]

    def directory(self, address, path, out, depth=0):
        size = self.u32(address)
        if size is None or size > 0x100000 or depth > 12:
            out.append((path, None, address, 'unreadable directory'))
            return
        at, end = address + 4, address + 4 + size
        while at < end:
            head = self.at(at, 10)
            if head is None:
                out.append((path, None, at, 'entry outside the image'))
                return
            entry_size, entry_addr, attr, name_len = struct.unpack('<IIBB', head)
            raw = self.at(at + 10, 2 * name_len)
            if raw is None or name_len == 0:
                return
            name = raw.decode('utf-16le', 'replace')
            full = f'{path}\\{name}'
            if attr & KEntryAttDir:
                out.append((full, None, entry_addr, 'dir'))
                self.directory(entry_addr, full, out, depth + 1)
            else:
                out.append((full, entry_size, entry_addr, ''))
            at += (10 + 2 * name_len + 3) & ~3

    def files(self):
        count = self.u32(self.root)
        out = []
        for i in range(count or 0):
            variant, address = struct.unpack('<II', self.at(self.root + 4 + 8 * i, 8))
            out.append((f'<variant {variant:#010x}>', None, address, 'root'))
            self.directory(address, '', out)
        return out


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('core')
    parser.add_argument('--find', help='only names containing this (case-insensitive)')
    args = parser.parse_args()
    rom = Rom(Path(args.core).read_bytes())
    print(f'ROM base {rom.base:#x} size {rom.size:#x} root {rom.root:#x} kernel data {rom.kern_data:#x}..{rom.kern_limit:#x} '
          f'primary {rom.primary:#x} secondary {rom.secondary:#x}')
    shown = 0
    for path, size, address, note in rom.files():
        if args.find and args.find.lower() not in path.lower():
            continue
        print(f'{address:#010x} {"" if size is None else size:>9} {path} {note}')
        shown += 1
    print(f'{shown} entries')


if __name__ == '__main__':
    sys.exit(main())
