#!/usr/bin/env python3
"""Stage 1: unpack a Nokia BB5 .fpsx firmware file into the flash contents it writes.

  tools/fpsx-extract.py firmware/c5-00/core.fpsx OUT_DIR

Layout, as read from the RM-645 (C5-00) 071.005 files:

  0x00        0xB2                                 file marker
  0x01..0x04  header length, big endian (counted from offset 4)
  ...         header TLVs (Elf2flash version, "BB5", target settings)
  then        one byte, then data blocks to the end of the file

A data block:

  [0] 0x54 or 0x5D   block marker
  [1] 0x01
  [2] content type   0x17 (plain), 0x27 / 0x28 (with a SHA-1 and a 12-byte name; 0x28 has 22 more bytes after the address)
  [3] N              length of the sub-header that follows
  [4 .. 4+N)         sub-header; its LAST 8 bytes are the data length and the flash address, both big endian, and the two
                     bytes before them a 16-bit checksum of the data. A 0x27 sub-header starts with the SHA-1 (20 bytes) and the
                     name ("ADA", "SOS+CORE", "SOS+ROFS3" ...).
  [4+N]       one header checksum byte
  then        length bytes of data, written to flash at the address

The tool writes every named area (and the unnamed ones as "area-XX") as one image per area, filled from its lowest address,
with 0xFF where no block writes (erased NOR/NAND), plus blocks.txt with every block. The images stay under OUT_DIR, which must
not be inside the repository's tracked files (firmware/ is ignored).
"""
import argparse
import collections
import hashlib
import sys
from pathlib import Path


def blocks(data):
    if data[0] != 0xB2:
        raise ValueError('not a BB5 fpsx file (no 0xB2 marker)')
    header = int.from_bytes(data[1:5], 'big')
    at = 4 + header + 1
    while at < len(data):
        marker, _, kind, sub = data[at:at + 4]
        if marker not in (0x54, 0x5D):
            raise ValueError(f'unknown block marker {marker:#x} at {at:#x}')
        head = data[at + 4:at + 4 + sub]
        named = kind in (0x27, 0x28) and sub >= 45
        # Plain blocks: the sub-header ends with length and address. Named blocks: SHA-1 (20), name (12), flags (3), checksum (2),
        # then length and address at 37 and 41; a 0x28 block (e.g. PAPUBKEYS) carries 22 more bytes after them.
        length = int.from_bytes(head[37:41] if named else head[-8:-4], 'big')
        address = int.from_bytes(head[41:45] if named else head[-4:], 'big')
        name = ''
        sha1 = None
        if named:
            sha1 = head[:20]
            name = head[20:32].split(b'\0')[0].decode('ascii', 'replace')
        start = at + 4 + sub + 1
        payload = data[start:start + length]
        if len(payload) != length:
            raise ValueError(f'block at {at:#x} runs past the end of the file')
        yield {'offset': at, 'kind': kind, 'name': name, 'address': address, 'length': length,
               'flags': (head[32:35] if named else head[-13:-10]).hex() if sub >= 13 else '', 'sha1_ok': None if sha1 is None else
               hashlib.sha1(payload).digest() == sha1, 'data': payload}
        at = start + length


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('fpsx')
    parser.add_argument('out')
    args = parser.parse_args()
    data = Path(args.fpsx).read_bytes()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    areas = collections.OrderedDict()
    current = 'area-00'
    log = []
    sha_bad = 0
    for block in blocks(data):
        if block['name']:
            current = block['name']
        areas.setdefault(current, []).append(block)
        if block['sha1_ok'] is False:
            sha_bad += 1
        log.append(f"{block['offset']:#010x} kind {block['kind']:#04x} {current:12s} addr {block['address']:#010x} "
                   f"len {block['length']:#08x} flags {block['flags']} sha1 {block['sha1_ok']}")
    (out / 'blocks.txt').write_text('\n'.join(log) + '\n')
    print(f'{len(log)} blocks, {sha_bad} SHA-1 mismatches')
    for name, items in areas.items():
        low = min(b['address'] for b in items)
        high = max(b['address'] + b['length'] for b in items)
        image = bytearray(b'\xff' * (high - low))
        for b in items:
            image[b['address'] - low:b['address'] - low + b['length']] = b['data']
        safe = name.replace('+', '_').replace('/', '_') or 'area'
        path = out / f'{safe}@{low:08x}.bin'
        path.write_bytes(image)
        print(f'{name:12s} {len(items):6d} blocks  {low:#010x}..{high:#010x}  {high - low:#x} bytes -> {path.name}')


if __name__ == '__main__':
    sys.exit(main())
