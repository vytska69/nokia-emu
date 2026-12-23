#!/usr/bin/env python3
"""Print the AltStore source (https://faq.altstore.io/developers/make-a-source) for an IPA: ios/altstore-source.py NokiaEmu.ipa URL_OF_THE_IPA > ios/altstore.json"""
import datetime, hashlib, json, plistlib, sys, zipfile

path, url = sys.argv[1:]
data = open(path, 'rb').read()
info = plistlib.loads(zipfile.ZipFile(path).read('Payload/NokiaEmu.app/Info.plist'))
raw = 'https://raw.githubusercontent.com/vytska69/nokia-emu/main/ios/'
icon = raw + 'App/Assets.xcassets/AppIcon.appiconset/icon.png'
print(json.dumps({
    'name': 'Nokia telefonai',
    'subtitle': 'Nokia C5-00 ir E52 jūsų iPhone telefone',
    'iconURL': icon,
    'website': 'https://github.com/vytska69/nokia-emu',
    'tintColor': '#123460',
    'apps': [{
        'name': 'Nokia telefonai',
        'bundleIdentifier': info['CFBundleIdentifier'],
        'developerName': 'nokia-emu',
        'subtitle': 'Nokia C5-00 ir E52 emuliatorius, pritaikytas „VoiceOver“',
        'localizedDescription': 'Programa paleidžia tikrą Nokia C5-00 arba E52 programinę įrangą, kurią įkeliate patys. Programoje Nokia programinės įrangos nėra.\n\n'
                                'Visu greičiu telefonas veikia tik įjungus JIT. Instrukcija: https://github.com/vytska69/nokia-emu/blob/main/docs/ios.md\n\n'
                                'Pirminis kodas (GPL-2.0): https://github.com/vytska69/nokia-emu',
        'iconURL': icon,
        'tintColor': '#123460',
        'category': 'utilities',
        'versions': [{
            'version': info['CFBundleShortVersionString'],
            'buildVersion': info['CFBundleVersion'],
            'date': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
            'downloadURL': url,
            'size': len(data),
            'sha256': hashlib.sha256(data).hexdigest(),
            'minOSVersion': info['MinimumOSVersion'],
        }],
        # what AltStore compares with the app: it asks for no entitlement and for no private data
        'appPermissions': {'entitlements': [], 'privacy': {}},
    }],
    'news': [],
}, ensure_ascii=False, indent=2))
