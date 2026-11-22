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

# --- a tiny ARM encoder (only the subset the link ROM below needs) -----------
# Avoids hand-writing magic hex for the longer link program; the opcodes are the
# standard ARMv4 data-processing / load-store encodings.
AND, EOR, SUB, ADD, TST, CMP, ORR, MOV = 0x0, 0x1, 0x2, 0x4, 0x8, 0xA, 0xC, 0xD
LSL, LSR = 0, 1


def _enc_imm(v: int):
    """Return (rotate, imm8) for an ARM immediate, or raise if not encodable."""
    v &= 0xFFFFFFFF
    for rot in range(16):
        n = (rot * 2) % 32
        rol = v if n == 0 else ((v << n) | (v >> (32 - n))) & 0xFFFFFFFF
        if rol <= 0xFF:
            return rot, rol
    raise ValueError(f"cannot encode immediate {v:#x}")


def dp_imm(op, rd, rn, imm, cond=AL, s=0):
    rot, imm8 = _enc_imm(imm)
    return (cond << 28) | (1 << 25) | (op << 21) | (s << 20) | (rn << 16) | (rd << 12) | (rot << 8) | imm8


def dp_reg(op, rd, rn, rm, sh=LSL, amt=0, cond=AL, s=0):
    oper2 = ((amt & 0x1F) << 7) | ((sh & 3) << 5) | (rm & 0xF)
    return (cond << 28) | (op << 21) | (s << 20) | (rn << 16) | (rd << 12) | oper2


def strh_imm(rt, rn, imm, cond=AL):  # strh rt, [rn, #imm]  (imm 0..255)
    return (cond << 28) | (1 << 24) | (1 << 23) | (1 << 22) | (rn << 16) | (rt << 12) \
        | (((imm >> 4) & 0xF) << 8) | (0xB << 4) | (imm & 0xF)


def ldrh_imm(rt, rn, imm, cond=AL):  # ldrh rt, [rn, #imm]  (imm 0..255)
    return strh_imm(rt, rn, imm, cond) | (1 << 20)  # set L


def str_post(rt, rn, off, cond=AL):  # str rt, [rn], #off
    return (cond << 28) | (0b01 << 26) | (1 << 23) | (rn << 16) | (rt << 12) | (off & 0xFFF)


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


def _pack_rom(code: list, title: bytes, game_code: bytes) -> bytes:
    """Wrap a list of ARM words in a minimal valid cartridge header + padding."""
    rom = bytearray(CODE)
    struct.pack_into("<I", rom, 0x00, branch(AL, 0, CODE))  # entry point
    rom[0xA0:0xA0 + len(title)] = title
    rom[0xAC:0xB0] = game_code
    rom[0xB0:0xB2] = b"00"
    rom[0xB2] = 0x96
    rom[0xBD] = (-(sum(rom[0xA0:0xBD]) + 0x19)) & 0xFF  # header checksum
    for word in code:
        rom += struct.pack("<I", word)
    rom += bytes(-len(rom) % 0x400)
    return bytes(rom)


def build_link(mode: str = "multi") -> bytes:
    """A link-cable test ROM.

    Enters SIO Multiplayer mode and, continuously: sends (playerId + 1), and
    reads the partner's slot. The screen is GREEN once it has received the
    partner's expected value (playerId+1 of the *other* unit), RED until then.
    The same ROM runs on both sides; only player 0 (Slave bit clear once two
    units are connected) drives transfers — a child that writes the start bit
    would hang on BUSY, so we gate "start" on the Slave bit.

    I/O: base r0 = 0x04000000; r1 = 0x04000100 so the SIO registers (0x120..)
    fit the 8-bit halfword offset limit.
    """
    if mode != "multi":
        raise ValueError(f"unsupported link mode {mode!r}")  # Normal-32: TODO
    MULTI = 0x2000            # SIOCNT multiplayer mode
    START = 0x80             # SIOCNT start/busy bit
    SLAVE = 0x04             # SIOCNT bit2: 0 = clock owner once connected
    GREEN, RED = 0x03E0, 0x001F

    # r14 latches "got the partner's id at least once" so the screen stays green.
    # The clock owner (player 0) starts a transfer and then SPINS until BUSY
    # clears — reading SIOMULTI only once the transfer has completed (a transfer
    # clears SIOMULTI to 0xFFFF while in flight). A child never starts; it just
    # reads its persisted SIOMULTI slot.
    code = [
        dp_imm(MOV, 0, 0, 0x04000000),      # 0: r0 = I/O base
        dp_imm(ADD, 1, 0, 0x100),           # 1: r1 = 0x04000100 (SIO window base)
        dp_imm(MOV, 2, 0, 0x400),           # 2: r2 = 0x400  (BG2 on)
        dp_imm(ORR, 2, 2, 0x3),             # 3: r2 |= 3     (mode 3)
        strh_imm(2, 0, 0x00),               # 4: DISPCNT = r2
        dp_imm(MOV, 2, 0, 0x00),            # 5: r2 = 0
        strh_imm(2, 1, 0x34),               # 6: RCNT = 0    (clear bit15 -> serial)
        dp_imm(MOV, 14, 0, 0x00),           # 7: r14 = 0  (latch)
        dp_imm(MOV, 2, 0, MULTI),           # 8: r2 = multiplayer mode
        strh_imm(2, 1, 0x28),               # 9: SIOCNT = multi
        # loop: (index 10) refresh our id/slave (only set on a SIOCNT write, and
        # our id isn't assigned until after the link is established).
        dp_imm(MOV, 3, 0, MULTI),           # 10: r3 = multi
        strh_imm(3, 1, 0x28),               # 11: SIOCNT = multi (refresh id/slave)
        ldrh_imm(2, 1, 0x28),               # 12: r2 = SIOCNT (fresh)
        dp_reg(MOV, 3, 0, 2, LSR, 4),       # 13: r3 = r2 >> 4
        dp_imm(AND, 3, 3, 0x3),             # 14: r3 = id
        dp_imm(ADD, 4, 3, 0x1),             # 15: r4 = id + 1 (value we send)
        strh_imm(4, 1, 0x2A),               # 16: SIOMLT_SEND = r4
        dp_imm(TST, 0, 2, SLAVE, s=1),      # 17: slave (bit2)? set => child
        0,                                  # 18: bne show (patched) -> child
        dp_imm(MOV, 5, 0, MULTI | START),   # 19: r5 = multi | start
        strh_imm(5, 1, 0x28),               # 20: SIOCNT = start (clock owner)
        # spin: (index 21) wait until the transfer completes (BUSY clears) so the
        # SIOMULTI slots hold real data, not the 0xFFFF in-flight value.
        ldrh_imm(6, 1, 0x28),               # 21: r6 = SIOCNT
        dp_imm(TST, 0, 6, START, s=1),      # 22: busy?
        0,                                  # 23: bne spin (patched)
        # show: (index 24) read the partner's slot and latch green if it matches.
        dp_reg(MOV, 3, 0, 2, LSR, 4),       # 24: r3 = r2 >> 4
        dp_imm(AND, 3, 3, 0x3),             # 25: r3 = id
        dp_imm(EOR, 6, 3, 0x1),             # 26: r6 = partnerId = id ^ 1
        dp_imm(ADD, 7, 1, 0x20),            # 27: r7 = &SIOMULTI0 (0x120)
        dp_reg(ADD, 7, 7, 6, LSL, 1),       # 28: r7 += partnerId*2
        ldrh_imm(8, 7, 0x00),               # 29: r8 = partner slot
        dp_imm(ADD, 9, 6, 0x1),             # 30: r9 = partnerId + 1 (expected)
        dp_reg(CMP, 0, 8, 9, s=1),          # 31: slot == expected ?
        dp_imm(MOV, 14, 0, 0x1, cond=EQ),   # 32: latch r14 = 1
        dp_imm(CMP, 0, 14, 0x0, s=1),       # 33: latched?
        dp_imm(MOV, 10, 0, GREEN, cond=NE), # 34: yes -> green
        dp_imm(MOV, 10, 0, RED, cond=EQ),   # 35: no  -> red
        dp_reg(ORR, 10, 10, 10, LSL, 16),   # 36: two pixels per word
        dp_imm(MOV, 11, 0, 0x06000000),     # 37: r11 = VRAM
        dp_imm(MOV, 12, 0, 0x12C00),        # 38: r12 = 240*160*2
        # fill: (index 39)
        str_post(10, 11, 4),                # 39: str r10, [r11], #4
        dp_imm(SUB, 12, 12, 0x4, s=1),      # 40: r12 -= 4
        0,                                  # 41: bne fill (patched)
        0,                                  # 42: b loop (patched)
    ]
    loop_i, spin_i, show_i, fill_i = 10, 21, 24, 39
    code[18] = branch(NE, CODE + 18 * 4, CODE + show_i * 4)
    code[23] = branch(NE, CODE + 23 * 4, CODE + spin_i * 4)
    code[41] = branch(NE, CODE + 41 * 4, CODE + fill_i * 4)
    code[42] = branch(AL, CODE + 42 * 4, CODE + loop_i * 4)
    return _pack_rom(code, b"LINK TEST\0", b"ZLNK")


if __name__ == "__main__":
    args = sys.argv[1:]
    soundbias = "--soundbias" in args
    link = "--link" in args
    args = [a for a in args if a not in ("--soundbias", "--link")]
    out = args[0] if args else ("link.gba" if link else "test.gba")
    with open(out, "wb") as f:
        f.write(build_link() if link else build(soundbias=soundbias))
    kind = " (link cable, multiplayer)" if link else (" (SOUNDBIAS 65536 Hz)" if soundbias else "")
    print(f"wrote {out}{kind}")
