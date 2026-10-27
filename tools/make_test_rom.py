#!/usr/bin/env python3
"""Build a tiny homebrew GBA test ROM (no copyrighted code or data).

The ROM switches to video mode 3 and fills the screen with:
  - red   while A is released
  - green while A is held

It exercises the CPU, the display and the keypad, which is enough to check
that the native bridge, rendering and touch input are wired correctly.

With --soundbias it also writes SOUNDBIAS at boot to raise the GBA audio
sample rate to 65536 Hz (resolution 1), the way Pokémon FireRed and other
commercial games do. That variant is used by the timing test to guard against
the resampler's source rate going stale on a runtime rate change (which
otherwise throttles audio-driven 1.0x emulation to half speed).

Usage: python3 tools/make_test_rom.py [--soundbias] test.gba
"""

import struct
import sys


def branch(cond: int, src: int, dst: int) -> int:
    """ARM B instruction from byte offset src to dst (pc reads src + 8)."""
    offset = ((dst - (src + 8)) >> 2) & 0xFFFFFF
    return (cond << 28) | 0x0A000000 | offset


AL, EQ, NE = 0xE, 0x0, 0x1
CODE = 0xC0  # code starts right after the 192-byte cartridge header


def build(soundbias: bool = False) -> bytes:
    init = [
        0xE3A00301,  # mov   r0, #0x04000000      ; I/O base
        0xE3A01B01,  # mov   r1, #0x400           ; BG2 on
        0xE3811003,  # orr   r1, r1, #3           ; mode 3 (240x160 bitmap)
        0xE1C010B0,  # strh  r1, [r0]             ; DISPCNT
    ]
    if soundbias:
        init += [
            0xE3A07C42,  # mov   r7, #0x4200       ; SOUNDBIAS: resolution 1 + bias 0x200
            0xE1C078B8,  # strh  r7, [r0, #0x88]   ; -> 65536 Hz audio (like FireRed)
        ]
    loop = [
        # loop:
        0xE2803F4C,  # add   r3, r0, #0x130       ; KEYINPUT
        0xE1D320B0,  # ldrh  r2, [r3]
        0xE3120001,  # tst   r2, #1               ; bit 0 = A (0 = pressed)
        0x13A0401F,  # movne r4, #0x001F          ; released -> red  (BGR555)
        0x03A04E3E,  # moveq r4, #0x03E0          ; pressed  -> green
        0xE1844804,  # orr   r4, r4, r4, lsl #16  ; two pixels per word
        0xE3A05406,  # mov   r5, #0x06000000      ; VRAM
        0xE3A06B4B,  # mov   r6, #0x12C00         ; 240*160*2 bytes
        # fill:
        0xE4854004,  # str   r4, [r5], #4
        0xE2566004,  # subs  r6, r6, #4
        None,        # bne   fill
        None,        # b     loop
    ]
    code = init + loop
    loop_i = len(init)             # loop label: first instruction after init
    fill_i = loop_i + 8            # fill label: 8 instructions into the loop
    bne_i = loop_i + 10            # bne fill
    b_i = loop_i + 11              # b   loop
    code[bne_i] = branch(NE, CODE + bne_i * 4, CODE + fill_i * 4)
    code[b_i] = branch(AL, CODE + b_i * 4, CODE + loop_i * 4)

    rom = bytearray(CODE)
    struct.pack_into("<I", rom, 0x00, branch(AL, 0, CODE))  # entry point
    rom[0xA0:0xAC] = b"BRIDGE TEST\0"   # game title (12 bytes)
    rom[0xAC:0xB0] = b"ZTST"            # game code
    rom[0xB0:0xB2] = b"00"              # maker code
    rom[0xB2] = 0x96                    # fixed value the hardware checks
    rom[0xBD] = (-(sum(rom[0xA0:0xBD]) + 0x19)) & 0xFF  # header checksum
    for word in code:
        rom += struct.pack("<I", word)
    rom += bytes(-len(rom) % 0x400)     # pad to 1 KiB
    return bytes(rom)


if __name__ == "__main__":
    args = sys.argv[1:]
    soundbias = "--soundbias" in args
    args = [a for a in args if a != "--soundbias"]
    out = args[0] if args else "test.gba"
    with open(out, "wb") as f:
        f.write(build(soundbias=soundbias))
    print(f"wrote {out}{' (SOUNDBIAS 65536 Hz)' if soundbias else ''}")
