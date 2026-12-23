# The engine of the iOS app

QEMU 9.2.4 with the `nokia-c5` machine as frameworks for iPhones (arm64, iOS 15 and later). There is no Nokia software in it.

| Framework | What it is |
| --- | --- |
| `NokiaEngine` | the interface `ios/Engine/nokia_engine.h`; chooses and loads one of the other two |
| `NokiaJIT` | QEMU that makes ARM64 code while it runs; needs permission to run such code |
| `NokiaTCTI` | QEMU with the threaded interpreter of UTM; needs no permission |

`ios/scripts/build-ios.sh OUT` makes `OUT/Frameworks` on a Mac with Xcode. The workflow `ios-engine.yml` runs it, keeps the result in the
cache `ios-frameworks-1-<hash of ios/Engine, ios/scripts, qemu>` and as the artifact `ios-frameworks`. `ios.yml` takes the same cache, or
builds it itself. `ios/scripts/build-host.sh OUT` builds the same for the computer it runs on, with the test program `engine_test`.

## JIT

iOS lets an app run code it made only when a debugger is or was attached (`CS_DEBUGGED`); a free Apple ID changes nothing about that.
`nokia_jit_available()` looks for this, maps the memory twice (once to write, once to run), runs a short trial and says yes only when
the trial works. On iOS 26 with an A15 or newer processor the debugger must also prepare the memory; the engine asks for it the way
the script `universal.js` of StikDebug expects. When the answer is no, TCTI is used.

## Speed

Measured on 2026-12-23. `ios/Engine/test/guest.c` is a program without firmware: calculations, 40 address spaces with changing pages and
code, and reading of a device. Shortest of 8 runs, milliseconds:

| Computer | Engine | calculations | address spaces | device |
| --- | --- | --- | --- | --- |
| x86-64 server | JIT, QEMU without `0003-speed.patch` | 225 | 2847 | 270 |
| x86-64 server | JIT | 217 | 1025 | 117 |
| Apple M1 (virtual machine of GitHub) | JIT | 171 | 681 | 91 |
| Apple M1 (virtual machine of GitHub) | TCTI | 1162 | 852 | 103 |
| arm64 server (Neoverse N2) | JIT | 173 | 927 | 129 |
| arm64 server (Neoverse N2) | TCTI | 1654 | 1162 | 144 |

Start of the C5-00 until it rests, on the x86-64 server that also did other work (so give or take a quarter):

| Engine | time | processor time |
| --- | --- | --- |
| JIT, without the changes for speed | 146-153 s | 133-149 s |
| JIT | 57-65 s, once 108 s | 51-61 s, once 78 s |
| plain interpreter of QEMU (TCI) | about 390 s | about 385 s |

A resting phone needs 0-1 % of the processor with JIT and 1-5 % with the plain interpreter. TCTI was not timed with the firmware on a real
ARM computer: that would need the firmware there. **Nothing was measured on an iPhone.**

What `0003-speed.patch` does. Symbian changes the address space all the time, and QEMU threw its page table cache away each time; only
15-18 % of the time went into the phone's own code.

- 32 page table caches are kept, one for each pair of ASID and DACR; pages dropped meanwhile are noted and dropped at the next use.
- One table of jumps for all address spaces; the kernel's part (from 0x80000000) is shared.
- Pages of 4 KiB instead of 1 KiB, which this processor's page tables allow.
- A block of code goes on after an access to a device.
- When a page with code is overwritten from end to end, all its code is dropped at once.

The machine finds the pending interrupt in a bit mask and reads the flash in pieces of 16 pages.

## Tested

With the frameworks' sources built for Linux: start, keys, picture, sound, pause, quit, Mobile Speak speaking Lithuanian on the C5-00, and
the start of the E52 up to its home screen; ten minutes with 69 keys. TCTI with the real firmware ran only on an emulated ARM computer, up to
the question for the date. The speech of the E52 was not understood by the speech recogniser, before the changes for speed neither. A restart works. Not tested: any iPhone, and JIT permission under iOS.

## Sources

QEMU (GPL-2.0). TCTI, the library build and the iOS changes come from UTM's QEMU, `github.com/utmapp/qemu`, branch `utm-edition`, commit
b89bcbd547da094d201b33d652879ef25548dad3, by Kate Temkin, osy and others; `github.com/utmapp/libucontext` commit
9b1d8f01a6e99166f9808c79966abe10786de8b6 (ISC). GLib, libffi, PCRE2 and proxy-libintl under their own licences. The protocol for iOS 26 was read
in StikDebug, `github.com/StephenDev0/StikDebug`.
