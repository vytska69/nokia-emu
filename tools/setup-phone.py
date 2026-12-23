#!/usr/bin/env python3
"""Set a new phone up over QMP with the same Swift code as the iOS app (ios/Setup), or read its screen.

  tools/setup-phone.py --socket QMP.sock --flash FLASH.img [--phone c5|e52] [--sound SOUND.wav] [--voice NAME.sis --reader NAME.sisx]
  tools/setup-phone.py --socket QMP.sock --flash FLASH.img --steps "k=ret read k=down read"

Start the phone first (scripts/run-c5.sh ... -qmp unix:QMP.sock,server=on,wait=off). The memory card must hold the user's own voice and
screen reader. SOUND.wav is the file of "-audiodev wav", from which the tool hears whether the phone speaks. It needs swiftc in PATH; the
program is built once into build/. Steps: k=KEY press, K=KEY long press, wN wait N seconds, read print the text on the screen,
still wait until the picture stands still, c=NAME move to this entry of a list or menu (~ for a space), menu open the main menu, card open the memory card, i=FILE install it from the card, j=FILE go on with an installation that has begun, installdate and today set the date, s=FILE.png save the screen.
"""
import argparse
import hashlib
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
SOURCES = sorted((HERE / 'ios/Setup').glob('*.swift')) + [HERE / 'tools/setup-phone.swift']


def program():
    tag = hashlib.sha1(b''.join(p.read_bytes() for p in SOURCES)).hexdigest()[:12]
    out = HERE / 'build' / 'setup-phone' / tag
    if not out.exists():
        out.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=out.parent) as t:
            main = Path(t) / 'main.swift'                       # top-level code is allowed in a file of this name only
            shutil.copy(SOURCES[-1], main)
            subprocess.run(['swiftc', '-O', '-swift-version', '5', '-o', f'{t}/program', main, *SOURCES[:-1]], check=True)
            os.replace(f'{t}/program', out)
    return out


class Qmp:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.connect(path)
        self.file = self.socket.makefile('rw')
        self.file.readline()
        self('qmp_capabilities')
        self.picture = tempfile.NamedTemporaryFile(suffix='.ppm')

    def __call__(self, command, **arguments):
        self.file.write(json.dumps({'execute': command, 'arguments': arguments}) + '\n')
        self.file.flush()
        while True:
            line = self.file.readline()
            if not line:
                sys.exit('the phone has ended')
            answer = json.loads(line)
            if 'error' in answer:
                raise RuntimeError(answer['error'])
            if 'return' in answer:
                return answer['return']

    def key(self, name, down):
        self('input-send-event', events=[{'type': 'key', 'data': {'down': down, 'key': {'type': 'qcode', 'data': name}}}])

    def frame(self):
        self('screendump', filename=self.picture.name)
        data = Path(self.picture.name).read_bytes()
        kind, size, _, pixels = data.split(b'\n', 3)
        width, height = map(int, size.split())
        return width, height, pixels


def png(path, width, height, pixels):
    def part(kind, body):
        return struct.pack('>I', len(body)) + kind + body + struct.pack('>I', zlib.crc32(kind + body))
    rows = b''.join(b'\0' + pixels[y * width * 3:(y + 1) * width * 3] for y in range(height))
    Path(path).write_bytes(b'\x89PNG\r\n\x1a\n' + part(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)) + part(b'IDAT', zlib.compress(rows)) + part(b'IEND', b''))


class Sound:
    """Seconds with sound since the last question."""
    def __init__(self, path):
        self.path, self.at = path, 44

    def heard(self):
        if not self.path or not os.path.exists(self.path):
            return 0
        with open(self.path, 'rb') as f:
            f.seek(self.at)
            data = f.read()
        data = data[:len(data) & ~3]
        self.at += len(data)
        block = 4800 * 4 // 10
        loud = sum(1 for i in range(0, len(data) - block, block) if max(map(abs, struct.unpack('<%dh' % (block // 2), data[i:i + block]))) > 600)
        return loud / 100


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--socket', required=True)
    parser.add_argument('--flash', required=True, help='flash image of the phone, for its fonts')
    parser.add_argument('--phone', choices=['c5', 'e52'], default='c5')
    parser.add_argument('--sound')
    parser.add_argument('--voice', help='name of the voice package on the card')
    parser.add_argument('--reader', help='name of the screen reader package on the card')
    parser.add_argument('--done', action='append', default=[], help='package that is installed already')
    parser.add_argument('--steps')
    parser.add_argument('--pace', type=float, default=1, help='3 for a phone that is three times slower')
    parser.add_argument('--log', help='folder for a picture of every step (outside the repository)')
    args = parser.parse_args()
    qmp, sound, start = Qmp(args.socket), Sound(args.sound), time.time()
    command = [str(program()), args.flash, args.phone, args.voice or '', args.reader or '', args.steps or '', str(args.pace), '|'.join(args.done)]
    child = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    count = 0
    for line in child.stdout:
        word, _, rest = line.decode().rstrip('\n').partition(' ')
        if word == 'frame':
            width, height, pixels = qmp.frame()
            child.stdin.write(struct.pack('<II', width, height) + pixels)
            child.stdin.flush()
        elif word == 'key':
            name, state = rest.split()
            qmp.key(name, state == 'down')
        elif word == 'sound':
            child.stdin.write(struct.pack('<d', sound.heard()))
            child.stdin.flush()
        elif word == 'restart':
            qmp('system_reset')
        elif word == 'save':
            png(rest, *qmp.frame())
        else:
            print('%6.1f %s' % (time.time() - start, line.decode().rstrip('\n')), flush=True)
            if args.log and word == 'step':
                count += 1
                png(f'{args.log}/{count:03d}.png', *qmp.frame())
    return child.wait()


if __name__ == '__main__':
    sys.exit(main())
