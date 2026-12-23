#!/usr/bin/env python3
"""Make a small Symbian 9 installation package (.sis) that installs data files, signed with a certificate of its own.

  tools/make-sis.py OUT.sis NAME FILE=TARGET...     TARGET such as !:\\Data\\Others\\note.txt (! = the drive the user picks)

For testing the installer. --uid sets the package UID (default 0xE1234567: the unprotected test range), --start (YYYYMMDD)
and --days the certificate's life (2005 to 2034), --unsigned leaves the signature out. Needs the openssl command.
"""
import argparse
import calendar
import hashlib
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path


def pad(data):
    return data + bytes(-len(data) % 4)


def field(kind, value):
    return pad(struct.pack('<II', kind, len(value)) + value)


def array(kind, items):
    """items are whole fields; inside an array only the length stays in front of each"""
    return field(2, struct.pack('<I', kind) + b''.join(item[4:] for item in items))


def string(text):
    return field(1, text.encode('utf-16-le'))


def compressed(data):
    return field(3, struct.pack('<IQ', 1, len(data)) + zlib.compress(data, 9))


def crc(data):
    value = 0
    for byte in data:
        value ^= byte << 8
        for _ in range(8):
            value = (value << 1 ^ 0x1021 if value & 0x8000 else value << 1) & 0xffff
    return value


def openssl(*args):
    return subprocess.run(['openssl', *args], check=True, capture_output=True).stdout


def der(tag, *parts):
    value = b''.join(parts)
    size = len(value)
    length = bytes([size]) if size < 128 else bytes([0x81, size]) if size < 256 else bytes([0x82, size >> 8, size & 0xff])
    return bytes([tag]) + length + value


def signature(body, name, days, start):
    begin = calendar.timegm(time.strptime(start, '%Y%m%d'))
    stamp = lambda t: der(0x17, time.strftime('%y%m%d%H%M%SZ', time.gmtime(t)).encode())
    algorithm = der(0x30, bytes.fromhex('06092a864886f70d010105'), b'\x05\0')                   # SHA-1 with RSA
    subject = der(0x30, der(0x31, der(0x30, bytes.fromhex('0603550403'), der(0x0c, name.encode()))))
    with tempfile.TemporaryDirectory() as tmp:
        key = f'{tmp}/key'

        def sign(data):
            Path(f'{tmp}/data').write_bytes(data)
            return openssl('dgst', '-sha1', '-sign', key, f'{tmp}/data')
        openssl('genrsa', '-out', key, '1024')
        public = openssl('rsa', '-in', key, '-pubout', '-outform', 'DER')
        inner = der(0x30, der(0xa0, b'\x02\x01\x02'), b'\x02\x01\x01', algorithm, subject, der(0x30, stamp(begin), stamp(begin + days * 86400)),
                    subject, public)
        certificate = der(0x30, inner, algorithm, der(0x03, b'\0', sign(inner)))
        signed = field(36, field(38, string('1.2.840.113549.1.1.5')) + field(37, sign(body)))
    return field(39, array(36, [signed]) + field(22, field(37, certificate)))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('out')
    parser.add_argument('name')
    parser.add_argument('files', nargs='+')
    parser.add_argument('--uid', type=lambda text: int(text, 0), default=0xe1234567)
    parser.add_argument('--days', type=int, default=10950)
    parser.add_argument('--start', default='20050101')
    parser.add_argument('--unsigned', action='store_true')
    args = parser.parse_args()
    version = lambda *v: field(4, struct.pack('<3i', *v))
    now = time.gmtime()
    info = field(14, field(9, struct.pack('<I', args.uid)) + string('nokia-emu') + array(1, [string(args.name)]) + array(1, [string('nokia-emu')])
                 + version(1, 0, 0) + field(8, field(6, struct.pack('<HBB', now.tm_year, now.tm_mon - 1, now.tm_mday))
                                            + field(7, struct.pack('<3B', now.tm_hour, now.tm_min, now.tm_sec))) + bytes(2))
    descriptions, contents = [], []
    for i, item in enumerate(args.files):
        source, _, target = item.partition('=')
        data = Path(source).read_bytes()
        packed = compressed(data)
        contents.append(field(32, packed))
        size = struct.unpack_from('<I', packed, 4)[0] - 12
        digest = field(25, struct.pack('<I', 1) + field(37, hashlib.sha1(data).digest()))
        descriptions.append(field(24, string(target) + string('') + digest + struct.pack('<IIQQI', 1, 0, size, len(data), i)))
    s60 = field(18, field(9, struct.pack('<I', 0x101f7961)) + field(5, version(0, 0, 0)) + array(1, [string('Series60ProductID')]))
    body = (info + field(16, array(33, [])) + field(15, array(11, [field(11, struct.pack('<I', 1))]))
            + field(17, array(18, [s60]) + array(18, [])) + field(19, array(20, []))
            + field(28, array(24, descriptions) + array(13, []) + array(26, [])))
    signed = b'' if args.unsigned else signature(body, args.name, args.days, args.start)
    controller = compressed(field(13, body + signed + field(40, struct.pack('<I', 0))))
    data = field(30, array(31, [field(31, array(32, contents))]))
    parts = field(34, struct.pack('<H', crc(controller))) + field(35, struct.pack('<H', crc(data))) + controller + data
    uids = struct.pack('<3I', 0x10201a7a, 0, args.uid)
    Path(args.out).write_bytes(uids + struct.pack('<HH', crc(uids[0::2]), crc(uids[1::2])) + field(12, parts))


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(f'make-sis.py: openssl: {error.stderr.decode()}')
