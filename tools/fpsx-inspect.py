#!/usr/bin/env python3
"""Stage 0: what hardware a Nokia firmware image was built for.

  tools/fpsx-inspect.py firmware/c5-00/core.fpsx [rofs2.fpsx ...] [--json out.json]

Nokia never documented the SoC of its Symbian phones, but the firmware names it: the base support package (BSP) drivers carry
the platform in their file names (`_omap_lcd.pdd`, `xxx_rapu_*.dll`, ...), the bootstrap and kernel extensions contain the chip
and vendor names, and the ROM's own directory lists every driver. This tool reads the image as bytes (no assumption about the
FPSX container layout yet) and reports:

  - size and SHA-256 of each file
  - the Symbian executables it names (.pdd .ldd .dll .exe .ext), grouped by a platform prefix when they share one
  - hardware and vendor words that occur in it (SoC families, CPU cores, controller names)
  - where the kernel and the start-up programs (ekern.exe, estart.exe, efile.exe) are named

It is a heuristic survey for choosing what to emulate, not a parser: everything it prints is a lead to check in the image.
Nothing is written next to the firmware; the firmware is never copied into the repository.
"""
import argparse
import collections
import hashlib
import json
import re
import sys
from pathlib import Path

# Words that name a SoC family, a CPU core, a vendor or a typical controller. Case-insensitive, matched as whole tokens.
HARDWARE_WORDS = [
    # SoC families and vendors seen in Nokia phones of the period
    'omap', 'omap2', 'omap3', 'omap2420', 'omap2430', 'omap3430', 'omap3630', 'texas instruments', 'ti ',
    'rapu', 'rapuyama', 'rapido', 'broadcom', 'bcm2727', 'bcm2763', 'bcm', 'videocore',
    'nomadik', 'stn8815', 'st-ericsson', 'stericsson', 'freescale', 'mxc', 'imx31', 'samsung', 's3c', 'qualcomm', 'msm',
    # CPU cores
    'arm1136', 'arm1136jf-s', 'arm1176', 'arm11', 'arm926', 'cortex-a8', 'cortex',
    # controllers and buses
    'nand', 'onenand', 'mmc', 'sdio', 'i2c', 'spi', 'uart', 'gpio', 'dma', 'intc', 'gptimer', 'rtc', 'usb', 'musb',
    'lcd', 'display', 'dss', 'keypad', 'keyboard', 'audio', 'codec', 'dsp', 'isa', 'modem', 'baseband', 'camera',
]
EXECUTABLE = re.compile(rb'([A-Za-z0-9_\-]{2,48}\.(?:pdd|ldd|dll|exe|ext|fxt|cpm|csy|prt|tsy|agt))', re.I)
KERNEL_NAMES = [b'ekern.exe', b'estart.exe', b'efile.exe', b'elocd.ldd', b'medint.pdd', b'ekeyb.dll', b'ewsrv.exe']


def strings(data, minimum=5):
    """Printable ASCII runs and UTF-16LE runs (Symbian keeps many names as 16-bit descriptors)."""
    for match in re.finditer(rb'[\x20-\x7e]{%d,}' % minimum, data):
        yield match.start(), match.group().decode('ascii')
    for match in re.finditer(rb'(?:[\x20-\x7e]\x00){%d,}' % minimum, data):
        yield match.start(), match.group().decode('utf-16le')


def survey(path):
    data = Path(path).read_bytes()
    report = {'file': str(path), 'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()}

    executables = collections.Counter(m.group(1).decode('ascii').lower() for m in EXECUTABLE.finditer(data))
    report['executables'] = len(executables)
    # A platform prefix: the part before the first '_' or '.', shared by several drivers (bsp_xxx.pdd, omap_xxx.ldd ...).
    prefixes = collections.Counter()
    for name in executables:
        stem = name.split('.')[0].lstrip('_')
        if '_' in stem:
            prefixes[stem.split('_')[0]] += 1
    report['driver_prefixes'] = [(p, n) for p, n in prefixes.most_common(25) if n >= 2]
    report['drivers'] = sorted(n for n in executables if n.endswith(('.pdd', '.ldd', '.ext')))[:200]

    lowered = data.lower()
    found = {}
    for word in HARDWARE_WORDS:
        key = word.encode()
        hits = lowered.count(key) + lowered.count(b'\x00'.join(bytes([c]) for c in key))
        if hits:
            found[word.strip()] = hits
    report['hardware_words'] = dict(sorted(found.items(), key=lambda kv: -kv[1]))

    kernel = {}
    for name in KERNEL_NAMES:
        wide = name.decode().encode('utf-16le')
        offsets = [m.start() for m in re.finditer(re.escape(name), data, re.I)]
        offsets += [m.start() for m in re.finditer(re.escape(wide), data, re.I)]
        if offsets:
            kernel[name.decode()] = [hex(o) for o in sorted(offsets)[:8]]
    report['kernel_names'] = kernel

    # Lines that look like they name the platform or the build: a few of each, with their offsets, for reading by hand.
    interesting = re.compile(r'(omap|rapu|bcm|broadcom|nomadik|arm11|arm1136|variant|platform|bsp|hw ?id|rm-\d{3})', re.I)
    leads = []
    for offset, text in strings(data):
        if interesting.search(text) and len(leads) < 120:
            leads.append((hex(offset), text[:120]))
    report['leads'] = leads
    return report


def print_report(r):
    print(f"== {r['file']}")
    print(f"   {r['bytes']} bytes  sha256 {r['sha256']}")
    print(f"   {r['executables']} executable names")
    if r['driver_prefixes']:
        print('   driver prefixes:', ', '.join(f'{p}({n})' for p, n in r['driver_prefixes']))
    if r['hardware_words']:
        print('   hardware words:', ', '.join(f'{w}:{n}' for w, n in list(r['hardware_words'].items())[:30]))
    for name, offsets in r['kernel_names'].items():
        print(f'   {name} at', ' '.join(offsets))
    if r['drivers']:
        print('   drivers (.pdd .ldd .ext):')
        for i in range(0, len(r['drivers']), 6):
            print('     ' + '  '.join(r['drivers'][i:i + 6]))
    if r['leads']:
        print('   leads:')
        for offset, text in r['leads'][:60]:
            print(f'     {offset}  {text}')


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('files', nargs='+', help='core.fpsx, rofs2.fpsx, ... (the user\'s own firmware)')
    parser.add_argument('--json', help='also write the full report here')
    args = parser.parse_args()
    reports = []
    for path in args.files:
        if not Path(path).is_file():
            sys.exit(f'{path}: not a file')
        reports.append(survey(path))
        print_report(reports[-1])
    if args.json:
        Path(args.json).write_text(json.dumps(reports, indent=1))
        print('report:', args.json)


if __name__ == '__main__':
    main()
