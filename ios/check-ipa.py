#!/usr/bin/env python3
"""Look into NokiaEmu.ipa: only files that are meant to be there, right processor, only libraries of iOS, nothing of a phone.

  ios/check-ipa.py NokiaEmu.ipa            Prints what it finds; fails when something is wrong. Runs on any computer."""
import plistlib, re, struct, sys, zipfile

ALLOWED = [r'NokiaEmu', r'Info\.plist', r'PkgInfo', r'Assets\.car', r'AppIcon[\w@~.]*\.png', r'(lt|en)\.lproj/Localizable\.strings', r'Licenses/[\w.-]+\.txt',
           r'Frameworks/Nokia(Engine|JIT|TCTI)\.framework/(Nokia(Engine|JIT|TCTI)|Info\.plist)']
NEEDED = ['NokiaEmu', 'Info.plist', 'Assets.car', 'lt.lproj/Localizable.strings', 'en.lproj/Localizable.strings', 'Licenses/README.txt', 'Licenses/GPL-2.0.txt',
          'Licenses/LGPL-2.1.txt'] + [f'Frameworks/{n}.framework/{f}' for n in ('NokiaEngine', 'NokiaJIT', 'NokiaTCTI') for f in (n, 'Info.plist')]
wrong = []


def bad(text):
    wrong.append(text)
    print('WRONG:', text)


def macho(name, data):
    magic, cpu, _, kind, count, _, _, _ = struct.unpack_from('<8I', data)
    if magic != 0xfeedfacf or cpu != 0x0100000c:
        return bad(f'{name}: not a program for arm64 only')
    at, libraries, weak, paths, minimum, signature, encrypted = 32, [], [], [], None, None, 0
    for _ in range(count):
        command, size = struct.unpack_from('<2I', data, at)
        if command in (0xc, 0x80000018, 0x8000001f):        # LC_LOAD_DYLIB, weak, re-export
            offset = struct.unpack_from('<I', data, at + 8)[0]
            (weak if command == 0x80000018 else libraries).append(data[at + offset:at + size].split(b'\0')[0].decode())
        elif command == 0x8000001c:                         # LC_RPATH
            paths.append(data[at + 12:at + size].split(b'\0')[0].decode())
        elif command == 0x32:                               # LC_BUILD_VERSION
            platform, version, sdk = struct.unpack_from('<3I', data, at + 8)
            minimum = f'{version >> 16}.{version >> 8 & 255}'
            if platform != 2:
                bad(f'{name}: not for iPhones (platform {platform})')
            print(f'  iOS {minimum} or later, made with SDK {sdk >> 16}.{sdk >> 8 & 255}')
        elif command == 0x2c:                               # LC_ENCRYPTION_INFO_64
            encrypted = struct.unpack_from('<I', data, at + 16)[0]
        elif command == 0x1d:                               # LC_CODE_SIGNATURE
            signature = struct.unpack_from('<2I', data, at + 8)
        at += size
    print('  libraries:', ' '.join(libraries))
    print('  libraries it can do without:', ' '.join(weak) or '-')
    print('  search paths:', ' '.join(paths) or '-', '| signature:', 'yes' if signature else 'none', '| encrypted:', bool(encrypted))
    if minimum != '15.0':
        bad(f'{name}: needs iOS {minimum}')
    for library in libraries + weak:
        if not re.match(r'/usr/lib/|/System/Library/|@rpath/NokiaEngine\.framework/NokiaEngine$|@rpath/libswift', library):
            bad(f'{name} needs {library}')
        if library.startswith('@rpath/libswift'):
            bad(f'{name} needs {library}, which iOS 15 does not have at this place')
    if signature and b'<key>' in data[signature[0]:signature[0] + signature[1]]:
        bad(f'{name}: there are entitlements in it; AltStore gives it its own')


def main(path):
    with zipfile.ZipFile(path) as z:
        if z.testzip():
            bad('the ZIP file is damaged')
        names = [n for n in z.namelist() if not n.endswith('/')]
        root = 'Payload/NokiaEmu.app/'
        print(f'{path}: {len(names)} files, {sum(i.compress_size for i in z.infolist()) / 1e6:.1f} MB packed, {sum(i.file_size for i in z.infolist()) / 1e6:.1f} MB unpacked')
        for name in names:
            if not name.startswith(root) or not any(re.fullmatch(p, name[len(root):]) for p in ALLOWED):
                bad(f'not expected in the app: {name}')
                continue
            data, short = z.read(name), name[len(root):]
            print(f'{len(data):>10}  {short}')
            if short == 'NokiaEmu' or re.fullmatch(r'Frameworks/.*/Nokia\w+', short):
                if not z.getinfo(name).external_attr >> 16 & 0o111:
                    bad(f'{name} is not executable')
                macho(short, data)
            elif data[:4] in (b'\x7a\x1a\x20\x10', b'\xc3\x50\x4b\x01') or b'EPOCARM4ROM' in data or len(data) > 5_000_000:
                bad(f'{name} looks like software of a phone')
        for name in NEEDED:
            if root + name not in names:
                bad(f'missing: {name}')
        info = plistlib.loads(z.read(root + 'Info.plist'))
        for key in ('CFBundleIdentifier', 'CFBundleShortVersionString', 'CFBundleVersion', 'MinimumOSVersion', 'UIDeviceFamily', 'CFBundleLocalizations'):
            print(f'{key}: {info.get(key)}')
        if info['CFBundleIdentifier'] != 'lt.nokiaemu.app':
            bad('another bundle identifier')
        if not info.get('CFBundleIcons'):
            bad('no icon')
        for n in ('NokiaEngine', 'NokiaJIT', 'NokiaTCTI'):
            f = plistlib.loads(z.read(f'{root}Frameworks/{n}.framework/Info.plist'))
            if (f['CFBundleExecutable'], f['CFBundlePackageType']) != (n, 'FMWK') or f['CFBundleIdentifier'] == info['CFBundleIdentifier']:
                bad(f'{n}: Info.plist')
    print('failed' if wrong else 'everything is as it should be')
    return bool(wrong)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1]))
