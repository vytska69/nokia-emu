#!/usr/bin/env python3
"""Run guest.hex in the engine, check it and print the shortest times of N runs in milliseconds.

  guest-test.py N PROGRAM [NAME...]
PROGRAM is engine_test (then NAME is jit and/or tcti) or a qemu-system-arm with the nokia-c5 machine. Fails when a run fails."""
import os, re, struct, subprocess, sys, tempfile

runs, program, names = int(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:] or ['']
os.environ.setdefault('NOKIA_ENGINE_DIR', os.path.dirname(program))
here = os.path.dirname(os.path.abspath(__file__))
folder = tempfile.mkdtemp()
rom = os.path.join(folder, 'guest.rom')
with open(rom, 'wb') as f:
    f.write(b''.join(struct.pack('<I', int(word, 16)) for word in open(os.path.join(here, 'guest.hex'))))
# the machine slows its clock while the processor is busy, which would falsify the times
source = open(os.path.join(here, '../../../qemu/hw/arm/nokia_c5.c')).read()
machine = 'nokia-c5' + (',busy-clock=100' if '"busy-clock"' in source else '')
options = ['-M', machine, '-kernel', rom, '-display', 'none', '-serial', 'none', '-monitor', 'none', '-no-reboot', '-d', 'unimp']
failed = False
for name in names:
    command = [program] + (['-e', name, '-t', '100', '-o', os.path.join(folder, 'x'), '--'] if name else []) + options
    best = {}
    for _ in range(runs):
        try:
            p = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
            text, code = p.stdout.decode('latin1'), p.returncode
        except subprocess.TimeoutExpired as e:
            text, code = (e.stdout or b'').decode('latin1'), 'timeout'
        found = {int(a, 16): int(b, 16) for a, b in re.findall(r'write (0x200001\w\w) <- (0x\w+)', text)}
        if code != 0 or not {0x20000100, 0x20000104, 0x20000108} <= set(found) or 0x2000010c in found:
            print(f'{name or program}: FAILED, exit {code}, {({hex(k): hex(v) for k, v in found.items()})}\n{text[-1500:]}')
            failed = True
            break
        for key, value in found.items():
            best[key] = min(value, best.get(key, value))
    else:
        print(f'{name or os.path.basename(program)}: work {best[0x20000100]} ms, address spaces {best[0x20000104]} ms, '
              f'device reads {best[0x20000108]} ms (shortest of {runs})', flush=True)
sys.exit(failed)
