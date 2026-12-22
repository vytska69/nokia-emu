#!/usr/bin/env python3
"""Build the OneNAND contents (for -drive if=none,id=flash) from a Nokia firmware directory.

  tools/make-flash.py FIRMWARE_DIR OUT.img

The .fpsx blocks go to their flash addresses (erased flash elsewhere). Then the tables of Samsung's block manager (XSR 1.7.1, in
mednand.pdd) are written as on a freshly formatted chip without bad blocks. The file holds 2112 bytes per page: 2048 data, then
16 spare bytes for each of the 4 sectors. The chip has 2048 blocks of 64 pages.
"""
import argparse
import glob
import importlib.util
import struct
import sys
from pathlib import Path

BLOCK, SECTORS, BLOCKS = 0x20000, 256, 2048
RESERVED = 46                      # 40 spare blocks and 6 for the block manager itself; the firmware's areas end just below


def firmware_blocks(path):
    spec = importlib.util.spec_from_file_location('fpsx', Path(__file__).with_name('fpsx-extract.py'))
    fpsx = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    spec.loader.exec_module(fpsx)
    return fpsx.blocks(Path(path).read_bytes())


def partitions(core):
    """The partition table for the block manager is record 0xee of the core file's header: {id, attributes, start, size}, big endian.
    Attributes 2 is read-only, 1 writable (through the sector translation layer)."""
    data = Path(core).read_bytes()
    end, at = 4 + int.from_bytes(data[1:5], 'big'), 9
    while at < end:
        kind = data[at]
        start, length = (at + 3, int.from_bytes(data[at + 1:at + 3], 'big')) if kind in (0xed, 0xee) else (at + 2, data[at + 1])
        if kind == 0xee:
            count = int.from_bytes(data[start + 14:start + 18], 'big')
            table = data[start + 18:start + 18 + 16 * count]
            return [(a, b, c // BLOCK, d // BLOCK) for a, b, c, d in struct.iter_unpack('>4I', table)]
        at = start + length
    raise ValueError(f'{core}: no partition table')


def format_translation(main, spare, partition):
    """An empty partition of the sector translation layer, as STL_Format (mednand.pdd 0x800b6fec) leaves it. The driver formats the
    user drive itself, but refuses to start when the phone's PMM partition (id 10) is not formatted."""
    ident, _, first, count = partition
    # Fill percentage, spare units, blocks in a unit. The driver's table (0xc80058d8) has 11 spare units for this partition, but
    # that leaves 0x7e0 sectors and the cellular software writes up to sector 0xfff of its PMM; 6 leaves 0x11b8.
    config = struct.pack('<3I', 100, 6, 2)
    zeros = 96 - sum(bin(b).count('1') for b in config)
    head = bytearray(b'\xff' * 1024)
    head[0:12] = config
    head[0x0c] = 0xff if zeros & 1 else 0x01
    head[0x10:0x14] = b'XSR3'
    head[0x30:0x40] = struct.pack('<4I', ident, ident ^ 0xffffffff, 0, 0xffffffff)
    head[0x388] = 1
    for block in range(first, first + count, 2):
        at = block * BLOCK
        main[at:at + 1024] = head
        at = block * SECTORS * 16
        spare[at + 2:at + 5] = bytes(3)                     # erase count
        spare[at + 16 + 6] = spare[at + 16 + 14] = 0
        for sector in (0, 2, 3):
            spare[at + 16 * sector + 14] = 0xf0


def block_manager(main, spare, parts):
    def pair(sector, data, last):
        """Metadata is written to two sectors; 0xfe in spare byte 5 confirms each."""
        data = data.ljust(512, b'\xff')
        for i in (0, 1):
            at = sector + i
            main[at * 512:at * 512 + 512] = data
            spare[at * 16 + 5] = 0xfe if i or last else 0xff

    table = b'XSRPARTI' + struct.pack('<II', 0x00010000, len(parts)) + b''.join(struct.pack('<4I', *p) for p in parts)
    low = BLOCKS - RESERVED
    for signature, block, other, info in ((b'LOCKPCHD', BLOCKS - 1, BLOCKS - 2, table), (b'ULOCKPCH', low + 2, low + 3, b'')):
        sector = block * SECTORS
        pair(sector, signature + struct.pack('<HHII', 1, other, 0, 0), True)
        pair(sector + 2, info, True)
        empty_map = struct.pack('<HH', 0xfcfe, 1)          # bad block map, age 1, no entries
        pair(sector + 4, empty_map, False)
        pair(sector + 6, empty_map, True)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('firmware')
    parser.add_argument('out')
    args = parser.parse_args()
    main_area = bytearray(b'\xff') * (BLOCK * BLOCKS)
    spare = bytearray(b'\xff') * (16 * SECTORS * BLOCKS)
    # The user data file (uda) is a plain FAT volume that has to go through the translation layer: left out, the phone formats its own.
    core = None
    for kind in ('core', 'rofs2', 'rofs3', 'ENO'):
        for path in sorted(p for p in glob.glob(f'{glob.escape(args.firmware)}/*.fpsx') if kind in Path(p).name):
            core = path if kind == 'core' else core
            low, high = len(main_area), 0
            for block in firmware_blocks(path):
                at, data = block['address'], block['data']
                if at + len(data) > len(main_area):
                    raise ValueError(f'{path}: address {at:#x} is outside the flash')
                main_area[at:at + len(data)] = data
                low, high = min(low, at), max(high, at + len(data))
            print(f'{kind:6s} {low:#010x}..{high:#010x}')
    parts = partitions(core)
    for ident, attributes, first, count in parts:
        print(f'partition {ident}: attributes {attributes}, blocks {first}..{first + count - 1}')
    if max(first + count for _, _, first, count in parts) > BLOCKS - RESERVED:
        raise ValueError('the partitions run into the reserved blocks')
    for part in parts:
        if part[0] == 10:
            format_translation(main_area, spare, part)
    block_manager(main_area, spare, parts)
    with open(args.out, 'wb') as out:
        for page in range(BLOCKS * SECTORS // 4):
            out.write(main_area[page * 2048:page * 2048 + 2048])
            out.write(spare[page * 64:page * 64 + 64])


if __name__ == '__main__':
    sys.exit(main())
