# nokia-emu

An emulator for Nokia phones that runs the phone's own firmware, so the whole phone works as it did: the menus, ringtones,
the browser, installed `.sis` applications and screen readers such as Mobile Speak. The first target is the **Nokia C5-00**
(S60 3rd Edition Feature Pack 2, Symbian OS 9.3). Other models, including the Series 30/40 phones with Snake, come later.

## Why not an existing emulator

- **EKA2L1** re-implements the Symbian kernel and servers (high-level emulation). It runs many games well, but a program that
  reaches into the whole system, as Mobile Speak does (key events of every application, screen contents, the TTS engine, the
  audio path), needs services such an emulator only imitates.
- **Nokia's SDK emulators** (WINSCW) are Symbian built for Windows x86, not a phone's firmware.
- **Symbian QEMU (Syborg)** from the Symbian Foundation boots a Symbian built for a virtual board, not a Nokia phone's ROM.

This project emulates the phone's hardware, so the unmodified firmware boots from its own image and every program, Mobile
Speak included, runs on the real Symbian of that phone.

## Firmware

**No firmware is in this repository, and none may be committed.** Nokia's firmware is Nokia's copyright. Each user supplies the
image of a phone they own, kept outside Git under `firmware/` (ignored), for example:

```
firmware/c5-00/core.fpsx
firmware/c5-00/rofs2.fpsx
firmware/c5-00/rofs3.fpsx
```

## Plan

| Stage | Result | How |
| --- | --- | --- |
| 0 | The C5-00's hardware is known | `tools/fpsx-inspect.py` reads the firmware: CPU core, SoC and its peripherals, memory map, BSP names |
| 1 | The ROM is unpacked | The core image and ROFS layers as files, the ROM header and its base address |
| 2 | The CPU runs the bootstrap | A QEMU machine for the C5-00 SoC: memory map, ARM1136JF-S, timer, interrupt controller, UART |
| 3 | The kernel boots | Enough peripherals for EKA2 to start: MMU, power, clocks, NAND/flash |
| 4 | The phone's UI shows | Display controller, keypad |
| 5 | Sound | Audio codec and DSP path: ringtones, Mobile Speak |
| 6 | The rest | Storage (memory card for `.sis` installs), network, sensors |

Each stage is decided from what the firmware's own drivers do, since Nokia never documented this hardware.

Progress and findings: [docs/c5-00.md](docs/c5-00.md).

The iPhone app, made for VoiceOver: [docs/ios.md](docs/ios.md) (in Lithuanian), its engine: [docs/ios-engine.md](docs/ios-engine.md).
