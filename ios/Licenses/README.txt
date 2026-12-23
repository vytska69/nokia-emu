NokiaEmu

This program comes with ABSOLUTELY NO WARRANTY. It is free software: you may pass it on and change it under the terms of the GNU General Public License, version 2 (GPL-2.0.txt), which covers the program as a whole because QEMU is part of it.

THE SOURCE CODE
Everything that this program is built from is at
https://github.com/vytska69/nokia-emu
The commit that this build was made from is named on the page of the release and at the end of this text. ios/scripts/build-ios.sh and ios/build-ipa.sh are the scripts that build it. They fetch these parts by exact version:

QEMU 9.2.4, GPL-2.0 (some files under other compatible licences)
https://download.qemu.org/qemu-9.2.4.tar.xz
Changed: qemu/ and ios/Engine/patches/ in the repository hold all the changes.

Changes for iOS and the threaded interpreter TCTI, by Kate Temkin, osy and others of the UTM project (GPL-2.0, LGPL-2.1 and MIT; TCTI.txt)
https://github.com/utmapp/qemu, commit b89bcbd547da094d201b33d652879ef25548dad3

libucontext, ISC (libucontext.txt)
https://github.com/utmapp/libucontext, commit 9b1d8f01a6e99166f9808c79966abe10786de8b6

GLib 2.83.0, LGPL-2.1 or later (LGPL-2.1.txt)
https://download.gnome.org/sources/glib/2.83/glib-2.83.0.tar.xz

PCRE2 10.44, BSD (PCRE2.txt); libffi, MIT (libffi.txt); proxy-libintl, LGPL (libintl.txt): GLib's build fetches them.
libfdt, GPL-2.0 or BSD-2-Clause (libfdt.txt): in the QEMU source.

WHAT IS NOT IN IT
No software of Nokia, Symbian or Code Factory is in this program. You supply the firmware of your own phone and your own applications; they stay on your device. This program was not made, checked or approved by Nokia, and the names of phones only say which phones it is for.
