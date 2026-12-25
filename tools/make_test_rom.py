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


# Normal (32-bit) mode is master/slave: in real hardware only the clock owner
# writes the start bit; the slave just receives on the owner's clock. mGBA's
# lockstep implements it one-directionally (the child receives the owner's word;
# the owner reads back 0xFFFFFFFF). There is no readable role bit in Normal mode,
# so — unlike the symmetric Multiplayer ROM — we build two ROMs and the harness
# loads the owner one into player 0 and the child one into player 1.
_N32_MAGIC = 0xAB  # owner sends 0xABABABAB; the child lights green on receiving it.


def _build_n32_owner() -> bytes:
    """Normal-32 clock owner (player 0): send 0xABABABAB, start, confirm the
    transfer by reading back 0xFFFF (mGBA gives the owner no received data)."""
    GREEN, RED, N32, START = 0x03E0, 0x001F, 0x1000, 0x80
    code = [
        dp_imm(MOV, 0, 0, 0x04000000),      # 0
        dp_imm(ADD, 1, 0, 0x100),           # 1
        dp_imm(MOV, 2, 0, 0x400),           # 2
        dp_imm(ORR, 2, 2, 0x3),             # 3
        strh_imm(2, 0, 0x00),               # 4: DISPCNT
        dp_imm(MOV, 2, 0, 0x00),            # 5
        strh_imm(2, 1, 0x34),               # 6: RCNT = 0
        dp_imm(MOV, 14, 0, 0x00),           # 7: latch
        dp_imm(MOV, 6, 0, _N32_MAGIC),      # 8
        dp_reg(ORR, 6, 6, 6, LSL, 8),       # 9: r6 = 0xABAB
        dp_imm(MOV, 2, 0, N32),             # 10
        strh_imm(2, 1, 0x28),               # 11: SIOCNT = Normal-32
        # loop: (12)
        strh_imm(6, 1, 0x20),               # 12: SIODATA32 lo
        strh_imm(6, 1, 0x22),               # 13: SIODATA32 hi
        dp_imm(MOV, 5, 0, N32 | START),     # 14
        strh_imm(5, 1, 0x28),               # 15: start
        # wait: (16)
        ldrh_imm(2, 1, 0x28),               # 16
        dp_imm(TST, 0, 2, START, s=1),      # 17: busy?
        0,                                  # 18: bne wait
        ldrh_imm(4, 1, 0x20),               # 19: read lo (owner gets 0xFFFF)
        dp_imm(MOV, 2, 0, 0xFF),            # 20
        dp_reg(ORR, 2, 2, 2, LSL, 8),       # 21: r2 = 0xFFFF
        dp_reg(CMP, 0, 4, 2, s=1),          # 22
        dp_imm(MOV, 14, 0, 0x1, cond=EQ),   # 23: latch on confirmed transfer
        dp_imm(CMP, 0, 14, 0x0, s=1),       # 24
        dp_imm(MOV, 10, 0, GREEN, cond=NE), # 25
        dp_imm(MOV, 10, 0, RED, cond=EQ),   # 26
        dp_reg(ORR, 10, 10, 10, LSL, 16),   # 27
        dp_imm(MOV, 11, 0, 0x06000000),     # 28
        dp_imm(MOV, 12, 0, 0x12C00),        # 29
        # fill: (30)
        str_post(10, 11, 4),                # 30
        dp_imm(SUB, 12, 12, 0x4, s=1),      # 31
        0,                                  # 32: bne fill
        0,                                  # 33: b loop
    ]
    code[18] = branch(NE, CODE + 18 * 4, CODE + 16 * 4)
    code[32] = branch(NE, CODE + 32 * 4, CODE + 30 * 4)
    code[33] = branch(AL, CODE + 33 * 4, CODE + 12 * 4)
    return _pack_rom(code, b"N32 OWNER\0", b"ZN3O")


def _build_n32_child() -> bytes:
    """Normal-32 slave (player 1): external clock, never starts a transfer — just
    polls SIODATA32 and lights green once it holds the owner's 0xABABABAB."""
    GREEN, RED, N32 = 0x03E0, 0x001F, 0x1000
    code = [
        dp_imm(MOV, 0, 0, 0x04000000),      # 0
        dp_imm(ADD, 1, 0, 0x100),           # 1
        dp_imm(MOV, 2, 0, 0x400),           # 2
        dp_imm(ORR, 2, 2, 0x3),             # 3
        strh_imm(2, 0, 0x00),               # 4: DISPCNT
        dp_imm(MOV, 2, 0, 0x00),            # 5
        strh_imm(2, 1, 0x34),               # 6: RCNT = 0
        dp_imm(MOV, 14, 0, 0x00),           # 7: latch
        dp_imm(MOV, 6, 0, _N32_MAGIC),      # 8
        dp_reg(ORR, 6, 6, 6, LSL, 8),       # 9: r6 = 0xABAB (expected)
        dp_imm(MOV, 2, 0, N32),             # 10: r2 = Normal-32 (kept in r2)
        strh_imm(2, 1, 0x28),               # 11: SIOCNT = Normal-32 (slave, no start)
        # loop: (12) re-assert the mode each pass so the owner always sees us
        # "ready" (SIOCNT role/ready bits only update on a write) — exactly what
        # keeps the Multiplayer ROM's handshake from racing at startup.
        strh_imm(2, 1, 0x28),               # 12: SIOCNT = Normal-32 (re-assert)
        ldrh_imm(4, 1, 0x20),               # 13: read SIODATA32 lo
        dp_reg(CMP, 0, 4, 6, s=1),          # 14: == 0xABAB (owner's word)?
        dp_imm(MOV, 14, 0, 0x1, cond=EQ),   # 15: latch
        dp_imm(CMP, 0, 14, 0x0, s=1),       # 16
        dp_imm(MOV, 10, 0, GREEN, cond=NE), # 17
        dp_imm(MOV, 10, 0, RED, cond=EQ),   # 18
        dp_reg(ORR, 10, 10, 10, LSL, 16),   # 19
        dp_imm(MOV, 11, 0, 0x06000000),     # 20
        dp_imm(MOV, 12, 0, 0x12C00),        # 21
        # fill: (22)
        str_post(10, 11, 4),                # 22
        dp_imm(SUB, 12, 12, 0x4, s=1),      # 23
        0,                                  # 24: bne fill
        0,                                  # 25: b loop
    ]
    code[24] = branch(NE, CODE + 24 * 4, CODE + 22 * 4)
    code[25] = branch(AL, CODE + 25 * 4, CODE + 12 * 4)
    return _pack_rom(code, b"N32 CHILD\0", b"ZN3C")


def _build_strict() -> bytes:
    """STRICT Multiplayer link ROM: each side sends an incrementing counter every
    transfer and verifies every received word is *exactly* the partner's previous
    word + 1. A single slipped/stale/repeated transfer latches the screen RED;
    perfectly in-phase transfers keep it GREEN. This is the correctness oracle a
    real game (e.g. a Pokémon trade) imposes — unlike the forgiving `multi` ROM,
    which only checks it ever saw the partner once. Used to prove the net driver
    samples both ends' send registers at the *same* emulated cycle (§5/§5a): the
    free-running guest sampling slips ~1 word in thousands and turns this red.

    Counter is masked to 8 bits (0..0xFF) — a valid ARM immediate, and never the
    0xFFFF "slot empty / in flight" sentinel, which we skip so a pre-link or
    lost-link read can't false-fail. The same ROM runs on both sides; the clock
    owner (player 0, Slave bit clear) drives transfers, the child polls.

      r4 = our counter (the word we send)   r5 = expected next partner word
      r6 = seeded (have a baseline yet)      r9 = screen dirty (repaint pending)
      r10 = current screen colour
    The screen is only repainted when the state changes (seed -> green, slip ->
    red), gated on r9 — so the hot per-transfer path is tiny and the link runs at
    many transfers per frame (like a real game), instead of one full-screen fill
    throttling it to a few transfers per second.
    """
    MULTI, START, SLAVE = 0x2000, 0x80, 0x04
    GREEN, RED = 0x03E0, 0x001F
    code = [
        dp_imm(MOV, 0, 0, 0x04000000),      # 0:  r0 = I/O base
        dp_imm(ADD, 1, 0, 0x100),           # 1:  r1 = 0x04000100 (SIO window)
        dp_imm(MOV, 2, 0, 0x400),           # 2
        dp_imm(ORR, 2, 2, 0x3),             # 3
        strh_imm(2, 0, 0x00),               # 4:  DISPCNT = mode 3 + BG2
        dp_imm(MOV, 2, 0, 0x00),            # 5
        strh_imm(2, 1, 0x34),               # 6:  RCNT = 0 (serial)
        dp_imm(MOV, 4, 0, 0x00),            # 7:  counter = 0
        dp_imm(MOV, 5, 0, 0x00),            # 8:  expected = 0
        dp_imm(MOV, 6, 0, 0x00),            # 9:  seeded = 0
        dp_imm(MOV, 10, 0, RED),            # 10: colour = RED (until first word)
        dp_imm(MOV, 9, 0, 0x1),             # 11: dirty = 1 (paint red once at start)
        dp_imm(MOV, 2, 0, MULTI),           # 12
        strh_imm(2, 1, 0x28),               # 13: SIOCNT = multi
        strh_imm(4, 1, 0x2A),               # 14: SIOMLT_SEND = counter (publish 0)
        # loop: (15) re-assert mode so our id/slave/ready stay fresh (they only
        # update on a SIOCNT write), then branch on our role.
        dp_imm(MOV, 2, 0, MULTI),           # 15
        strh_imm(2, 1, 0x28),               # 16: SIOCNT = multi (refresh)
        ldrh_imm(2, 1, 0x28),               # 17: r2 = SIOCNT (fresh)
        dp_imm(TST, 0, 2, SLAVE, s=1),      # 18: slave (bit2)? set => child
        0,                                  # 19: bne guest (patched)
        # owner path (player 0): clock a transfer, then read the child's slot.
        strh_imm(4, 1, 0x2A),               # 20: SIOMLT_SEND = counter
        dp_imm(MOV, 3, 0, MULTI | START),   # 21
        strh_imm(3, 1, 0x28),               # 22: start (host blocks in netDrvStart)
        # spin: (23) wait until the transfer completes (BUSY clears).
        ldrh_imm(3, 1, 0x28),               # 23
        dp_imm(TST, 0, 3, START, s=1),      # 24: busy?
        0,                                  # 25: bne spin (patched)
        ldrh_imm(8, 1, 0x22),               # 26: r8 = SIOMULTI1 (child's word)
        0,                                  # 27: b verify (patched)
        # guest path / gspin: (28) wait until OUR last word has been transmitted
        # (SIOMULTI1 == counter) — a persistent, never-missed per-transfer signal —
        # then read the owner's slot. Re-check role via loop while we wait.
        ldrh_imm(8, 1, 0x22),               # 28: r8 = SIOMULTI1 (our echoed word)
        dp_reg(CMP, 0, 8, 4, s=1),          # 29: == counter?
        0,                                  # 30: bne loop (patched) -> keep waiting
        ldrh_imm(8, 1, 0x20),               # 31: r8 = SIOMULTI0 (owner's word)
        # verify: (32) r8 = the partner word to check.
        dp_imm(MOV, 2, 0, 0xFF),            # 32
        dp_imm(ORR, 2, 2, 0xFF00),          # 33: r2 = 0xFFFF (sentinel)
        dp_reg(CMP, 0, 8, 2, s=1),          # 34: slot empty / in flight?
        0,                                  # 35: beq advance (patched) -> skip
        dp_imm(AND, 8, 8, 0xFF),            # 36: mask to counter width
        dp_imm(CMP, 0, 6, 0x00, s=1),       # 37: seeded?
        0,                                  # 38: beq seed (patched)
        # do_verify: (39) every later word must be exactly expected.
        dp_reg(CMP, 0, 8, 5, s=1),          # 39: r8 == expected?
        0,                                  # 40: bne slip (patched)
        dp_imm(ADD, 5, 8, 0x1),             # 41
        dp_imm(AND, 5, 5, 0xFF),            # 42: expected = (r8 + 1) & 0xFF
        0,                                  # 43: b advance (patched)
        # seed: (44) first good word — adopt it as the baseline, go green.
        dp_imm(ADD, 5, 8, 0x1),             # 44
        dp_imm(AND, 5, 5, 0xFF),            # 45: expected = (r8 + 1) & 0xFF
        dp_imm(MOV, 6, 0, 0x1),             # 46: seeded = 1
        dp_imm(MOV, 10, 0, GREEN),          # 47: colour = GREEN
        dp_imm(MOV, 9, 0, 0x1),             # 48: dirty = 1
        0,                                  # 49: b advance (patched)
        # slip: (50) a word was lost/stale/repeated — latch RED (expected is left
        # un-advanced, so we never recover to green).
        dp_imm(MOV, 10, 0, RED),            # 50
        dp_imm(MOV, 9, 0, 0x1),             # 51: dirty = 1
        # advance: (52) step our counter, publish it promptly so the next transfer
        # samples the intended word. Repaint only when the state changed (r9).
        dp_imm(ADD, 4, 4, 0x1),             # 52
        dp_imm(AND, 4, 4, 0xFF),            # 53: counter = (counter + 1) & 0xFF
        strh_imm(4, 1, 0x2A),               # 54: SIOMLT_SEND = counter
        dp_imm(CMP, 0, 9, 0x00, s=1),       # 55: dirty?
        0,                                  # 56: beq loop (patched) -> no repaint
        dp_imm(MOV, 9, 0, 0x00),            # 57: clear dirty
        dp_imm(MOV, 11, 0, 0x06000000),     # 58: r11 = VRAM
        dp_imm(MOV, 12, 0, 0x12C00),        # 59: r12 = 240*160*2
        dp_reg(ORR, 3, 10, 10, LSL, 16),    # 60: r3 = colour | colour<<16
        # fill: (61)
        str_post(3, 11, 4),                 # 61
        dp_imm(SUB, 12, 12, 0x4, s=1),      # 62
        0,                                  # 63: bne fill (patched)
        0,                                  # 64: b loop (patched)
    ]
    code[19] = branch(NE, CODE + 19 * 4, CODE + 28 * 4)  # -> guest
    code[25] = branch(NE, CODE + 25 * 4, CODE + 23 * 4)  # -> spin
    code[27] = branch(AL, CODE + 27 * 4, CODE + 32 * 4)  # -> verify
    code[30] = branch(NE, CODE + 30 * 4, CODE + 15 * 4)  # -> loop (keep waiting)
    code[35] = branch(EQ, CODE + 35 * 4, CODE + 52 * 4)  # -> advance (skip)
    code[38] = branch(EQ, CODE + 38 * 4, CODE + 44 * 4)  # -> seed
    code[40] = branch(NE, CODE + 40 * 4, CODE + 50 * 4)  # -> slip
    code[43] = branch(AL, CODE + 43 * 4, CODE + 52 * 4)  # -> advance
    code[49] = branch(AL, CODE + 49 * 4, CODE + 52 * 4)  # -> advance
    code[56] = branch(EQ, CODE + 56 * 4, CODE + 15 * 4)  # -> loop (no repaint)
    code[63] = branch(NE, CODE + 63 * 4, CODE + 61 * 4)  # -> fill
    code[64] = branch(AL, CODE + 64 * 4, CODE + 15 * 4)  # -> loop
    return _pack_rom(code, b"LINK STRICT\0", b"ZLKS")


def _build_rbfix() -> bytes:
    """FIXED-CADENCE strict link ROM for the v2.1 rollback two-peer test (M2).

    Same counter-verify as `strict` (send an incrementing counter; every received
    word must be the partner's previous + 1; slip latches RED), BUT it clocks a
    FIXED K transfers per video frame, gated by VCOUNT — independent of the received
    words and of the repaint cost. The plain `strict` ROM's transfer *count per
    frame* depends on the received data (a slip triggers a full-screen repaint that
    eats cycles → fewer transfers that frame), so two independently-speculating
    peers would disagree on how many transfers a frame holds and their per-transfer
    indices would drift. A fixed cadence keeps both peers' transfer indices aligned
    through arbitrary mispredictions — the precondition for index-paired rollback.

    Both peers run this as the clock owner (the net rollback driver clears the slave
    bit for each). K = 4 transfers/frame: do K at the start of the active period,
    then idle through vblank into the next frame.
    """
    MULTI, START, SLAVE = 0x2000, 0x80, 0x04
    GREEN, RED = 0x03E0, 0x001F
    K = 4
    GE, LT = 0xA, 0xB
    code = [
        dp_imm(MOV, 0, 0, 0x04000000),      # 0:  r0 = I/O base
        dp_imm(ADD, 1, 0, 0x100),           # 1:  r1 = 0x04000100
        dp_imm(MOV, 2, 0, 0x400),           # 2
        dp_imm(ORR, 2, 2, 0x3),             # 3
        strh_imm(2, 0, 0x00),               # 4:  DISPCNT = mode 3 + BG2
        dp_imm(MOV, 2, 0, 0x00),            # 5
        strh_imm(2, 1, 0x34),               # 6:  RCNT = 0
        dp_imm(MOV, 4, 0, 0x00),            # 7:  counter = 0
        dp_imm(MOV, 5, 0, 0x00),            # 8:  expected = 0
        dp_imm(MOV, 6, 0, 0x00),            # 9:  seeded = 0
        dp_imm(MOV, 10, 0, RED),            # 10: colour = RED
        dp_imm(MOV, 9, 0, 0x1),             # 11: dirty = 1
        dp_imm(MOV, 7, 0, 0x00),            # 12: per-frame transfer count = 0
        dp_imm(MOV, 2, 0, MULTI),           # 13
        strh_imm(2, 1, 0x28),               # 14: SIOCNT = multi
        strh_imm(4, 1, 0x2A),               # 15: SIOMLT_SEND = 0
        # loop: (16)
        dp_imm(MOV, 2, 0, MULTI),           # 16
        strh_imm(2, 1, 0x28),               # 17: refresh SIOCNT
        ldrh_imm(2, 1, 0x28),               # 18: r2 = SIOCNT
        dp_imm(TST, 0, 2, SLAVE, s=1),      # 19: slave? (both are owner; guard)
        0,                                  # 20: bne framewait (patched)
        dp_imm(CMP, 0, 7, K, s=1),          # 21: done K transfers this frame?
        0,                                  # 22: bge framewait (patched)
        strh_imm(4, 1, 0x2A),               # 23: SIOMLT_SEND = counter
        dp_imm(MOV, 3, 0, MULTI | START),   # 24
        strh_imm(3, 1, 0x28),               # 25: start
        # spin: (26)
        ldrh_imm(3, 1, 0x28),               # 26
        dp_imm(TST, 0, 3, START, s=1),      # 27: busy?
        0,                                  # 28: bne spin (patched)
        ldrh_imm(8, 1, 0x22),               # 29: r8 = SIOMULTI1 (remote)
        # verify: (30)
        dp_imm(MOV, 2, 0, 0xFF),            # 30
        dp_imm(ORR, 2, 2, 0xFF00),          # 31: r2 = 0xFFFF
        dp_reg(CMP, 0, 8, 2, s=1),          # 32: sentinel?
        0,                                  # 33: beq advance (patched)
        dp_imm(AND, 8, 8, 0xFF),            # 34
        dp_imm(CMP, 0, 6, 0x00, s=1),       # 35: seeded?
        0,                                  # 36: beq seed (patched)
        # do_verify: (37)
        dp_reg(CMP, 0, 8, 5, s=1),          # 37: r8 == expected?
        0,                                  # 38: bne slip (patched)
        dp_imm(ADD, 5, 8, 0x1),             # 39
        dp_imm(AND, 5, 5, 0xFF),            # 40
        0,                                  # 41: b advance (patched)
        # seed: (42)
        dp_imm(ADD, 5, 8, 0x1),             # 42
        dp_imm(AND, 5, 5, 0xFF),            # 43
        dp_imm(MOV, 6, 0, 0x1),             # 44
        dp_imm(MOV, 10, 0, GREEN),          # 45
        dp_imm(MOV, 9, 0, 0x1),             # 46
        0,                                  # 47: b advance (patched)
        # slip: (48)
        dp_imm(MOV, 10, 0, RED),            # 48
        dp_imm(MOV, 9, 0, 0x1),             # 49
        # advance: (50)
        dp_imm(ADD, 4, 4, 0x1),             # 50
        dp_imm(AND, 4, 4, 0xFF),            # 51
        strh_imm(4, 1, 0x2A),               # 52: publish counter
        dp_imm(ADD, 7, 7, 0x1),             # 53: frame transfer count++
        dp_imm(CMP, 0, 9, 0x00, s=1),       # 54: dirty?
        0,                                  # 55: beq loop (patched)
        dp_imm(MOV, 9, 0, 0x00),            # 56
        dp_imm(MOV, 11, 0, 0x06000000),     # 57
        dp_imm(MOV, 12, 0, 0x12C00),        # 58
        dp_reg(ORR, 3, 10, 10, LSL, 16),    # 59
        # fill: (60)
        str_post(3, 11, 4),                 # 60
        dp_imm(SUB, 12, 12, 0x4, s=1),      # 61
        0,                                  # 62: bne fill (patched)
        0,                                  # 63: b loop (patched)
        # framewait: (64) K done — wait for vblank (VCOUNT >= 160) ...
        ldrh_imm(2, 0, 0x06),               # 64: r2 = VCOUNT
        dp_imm(AND, 2, 2, 0xFF),            # 65
        dp_imm(CMP, 0, 2, 160, s=1),        # 66
        0,                                  # 67: blt framewait (patched)
        # waitactive: (68) ... then for the next frame's active period (VCOUNT < 160)
        ldrh_imm(2, 0, 0x06),               # 68
        dp_imm(AND, 2, 2, 0xFF),            # 69
        dp_imm(CMP, 0, 2, 160, s=1),        # 70
        0,                                  # 71: bge waitactive (patched)
        dp_imm(MOV, 7, 0, 0x00),            # 72: reset per-frame transfer count
        0,                                  # 73: b loop (patched)
    ]
    code[20] = branch(NE, CODE + 20 * 4, CODE + 64 * 4)   # -> framewait
    code[22] = branch(GE, CODE + 22 * 4, CODE + 64 * 4)   # -> framewait
    code[28] = branch(NE, CODE + 28 * 4, CODE + 26 * 4)   # -> spin
    code[33] = branch(EQ, CODE + 33 * 4, CODE + 50 * 4)   # -> advance
    code[36] = branch(EQ, CODE + 36 * 4, CODE + 42 * 4)   # -> seed
    code[38] = branch(NE, CODE + 38 * 4, CODE + 48 * 4)   # -> slip
    code[41] = branch(AL, CODE + 41 * 4, CODE + 50 * 4)   # -> advance
    code[47] = branch(AL, CODE + 47 * 4, CODE + 50 * 4)   # -> advance
    code[55] = branch(EQ, CODE + 55 * 4, CODE + 16 * 4)   # -> loop
    code[62] = branch(NE, CODE + 62 * 4, CODE + 60 * 4)   # -> fill
    code[63] = branch(AL, CODE + 63 * 4, CODE + 16 * 4)   # -> loop
    code[67] = branch(LT, CODE + 67 * 4, CODE + 64 * 4)   # -> framewait
    code[71] = branch(GE, CODE + 71 * 4, CODE + 68 * 4)   # -> waitactive
    code[73] = branch(AL, CODE + 73 * 4, CODE + 16 * 4)   # -> loop
    return _pack_rom(code, b"LINK RBFIX\0", b"ZLRF")


def _build_rbvar() -> bytes:
    """VARIABLE-cadence strict link ROM for the v2.1 rollback two-peer test (M2+).

    Like `rbfix` (fixed-cadence counter-verify) but the number of transfers per
    frame is DATA-DEPENDENT and bursty: K = 1 + (expected & 3), so 1..4 transfers
    this frame depending on the counter value, then idle to vblank (a gap that grows
    as K shrinks). This deliberately breaks the fixed-cadence assumption to stress
    two-peer rollback: each peer's per-frame transfer count now varies and depends on
    the stream, yet both peers compute the SAME committed count (same deterministic
    data), so their transfer indices still align — the property the harness relies
    on. Speculation with wrong words produces a DIFFERENT count for the speculative
    frame; the engine's rollback (global transfer counter reset on resim) must
    reconcile it.
    """
    MULTI, START, SLAVE = 0x2000, 0x80, 0x04
    GREEN, RED = 0x03E0, 0x001F
    GE, LT = 0xA, 0xB
    code = [
        dp_imm(MOV, 0, 0, 0x04000000),      # 0
        dp_imm(ADD, 1, 0, 0x100),           # 1
        dp_imm(MOV, 2, 0, 0x400),           # 2
        dp_imm(ORR, 2, 2, 0x3),             # 3
        strh_imm(2, 0, 0x00),               # 4: DISPCNT
        dp_imm(MOV, 2, 0, 0x00),            # 5
        strh_imm(2, 1, 0x34),               # 6: RCNT
        dp_imm(MOV, 4, 0, 0x00),            # 7: counter
        dp_imm(MOV, 5, 0, 0x00),            # 8: expected
        dp_imm(MOV, 6, 0, 0x00),            # 9: seeded
        dp_imm(MOV, 10, 0, RED),            # 10: colour
        dp_imm(MOV, 9, 0, 0x1),             # 11: dirty
        dp_imm(MOV, 7, 0, 0x00),            # 12: per-frame transfer count
        dp_imm(MOV, 14, 0, 0x2),            # 13: K (variable budget), init 2
        dp_imm(MOV, 2, 0, MULTI),           # 14
        strh_imm(2, 1, 0x28),               # 15
        strh_imm(4, 1, 0x2A),               # 16: SIOMLT_SEND = 0
        # loop: (17)
        dp_imm(MOV, 2, 0, MULTI),           # 17
        strh_imm(2, 1, 0x28),               # 18
        ldrh_imm(2, 1, 0x28),               # 19
        dp_imm(TST, 0, 2, SLAVE, s=1),      # 20
        0,                                  # 21: bne framewait
        dp_reg(CMP, 0, 7, 14, s=1),         # 22: r7 >= K (variable)?
        0,                                  # 23: bge framewait
        strh_imm(4, 1, 0x2A),               # 24: send
        dp_imm(MOV, 3, 0, MULTI | START),   # 25
        strh_imm(3, 1, 0x28),               # 26: start
        # spin: (27)
        ldrh_imm(3, 1, 0x28),               # 27
        dp_imm(TST, 0, 3, START, s=1),      # 28
        0,                                  # 29: bne spin
        ldrh_imm(8, 1, 0x22),               # 30: recv
        # verify: (31)
        dp_imm(MOV, 2, 0, 0xFF),            # 31
        dp_imm(ORR, 2, 2, 0xFF00),          # 32
        dp_reg(CMP, 0, 8, 2, s=1),          # 33
        0,                                  # 34: beq advance
        dp_imm(AND, 8, 8, 0xFF),            # 35
        dp_imm(CMP, 0, 6, 0x00, s=1),       # 36
        0,                                  # 37: beq seed
        # do_verify: (38)
        dp_reg(CMP, 0, 8, 5, s=1),          # 38
        0,                                  # 39: bne slip
        dp_imm(ADD, 5, 8, 0x1),             # 40
        dp_imm(AND, 5, 5, 0xFF),            # 41
        0,                                  # 42: b advance
        # seed: (43)
        dp_imm(ADD, 5, 8, 0x1),             # 43
        dp_imm(AND, 5, 5, 0xFF),            # 44
        dp_imm(MOV, 6, 0, 0x1),             # 45
        dp_imm(MOV, 10, 0, GREEN),          # 46
        dp_imm(MOV, 9, 0, 0x1),             # 47
        0,                                  # 48: b advance
        # slip: (49)
        dp_imm(MOV, 10, 0, RED),            # 49
        dp_imm(MOV, 9, 0, 0x1),             # 50
        # advance: (51)
        dp_imm(ADD, 4, 4, 0x1),             # 51
        dp_imm(AND, 4, 4, 0xFF),            # 52
        strh_imm(4, 1, 0x2A),               # 53: publish
        dp_imm(ADD, 7, 7, 0x1),             # 54: frame count++
        dp_imm(CMP, 0, 9, 0x00, s=1),       # 55
        0,                                  # 56: beq loop
        dp_imm(MOV, 9, 0, 0x00),            # 57
        dp_imm(MOV, 11, 0, 0x06000000),     # 58
        dp_imm(MOV, 12, 0, 0x12C00),        # 59
        dp_reg(ORR, 3, 10, 10, LSL, 16),    # 60
        # fill: (61)
        str_post(3, 11, 4),                 # 61
        dp_imm(SUB, 12, 12, 0x4, s=1),      # 62
        0,                                  # 63: bne fill
        0,                                  # 64: b loop
        # framewait: (65)
        ldrh_imm(2, 0, 0x06),               # 65: VCOUNT
        dp_imm(AND, 2, 2, 0xFF),            # 66
        dp_imm(CMP, 0, 2, 160, s=1),        # 67
        0,                                  # 68: blt framewait
        # waitactive: (69)
        ldrh_imm(2, 0, 0x06),               # 69
        dp_imm(AND, 2, 2, 0xFF),            # 70
        dp_imm(CMP, 0, 2, 160, s=1),        # 71
        0,                                  # 72: bge waitactive
        # new frame: reset count, recompute variable K = 1 + (expected & 3)
        dp_imm(MOV, 7, 0, 0x00),            # 73: reset per-frame transfer count
        dp_imm(MOV, 2, 0, 0x02000000),      # 74: EWRAM free-running frame counter addr
        ldrh_imm(3, 2, 0x00),               # 75: r3 = frame counter
        dp_imm(ADD, 3, 3, 0x1),             # 76: ++ (advances by 1/frame — breaks the
        strh_imm(3, 2, 0x00),               # 77:    K feedback loop so cadence truly varies)
        dp_reg(ADD, 3, 3, 5),               # 78: r3 = frame + expected (data-dependent)
        dp_imm(AND, 3, 3, 0x3),             # 79
        dp_imm(ADD, 14, 3, 0x1),            # 80: K = 1 + ((frame+expected)&3) in 1..4
        0,                                  # 81: b loop
    ]
    code[21] = branch(NE, CODE + 21 * 4, CODE + 65 * 4)
    code[23] = branch(GE, CODE + 23 * 4, CODE + 65 * 4)
    code[29] = branch(NE, CODE + 29 * 4, CODE + 27 * 4)
    code[34] = branch(EQ, CODE + 34 * 4, CODE + 51 * 4)
    code[37] = branch(EQ, CODE + 37 * 4, CODE + 43 * 4)
    code[39] = branch(NE, CODE + 39 * 4, CODE + 49 * 4)
    code[42] = branch(AL, CODE + 42 * 4, CODE + 51 * 4)
    code[48] = branch(AL, CODE + 48 * 4, CODE + 51 * 4)
    code[56] = branch(EQ, CODE + 56 * 4, CODE + 17 * 4)
    code[63] = branch(NE, CODE + 63 * 4, CODE + 61 * 4)
    code[64] = branch(AL, CODE + 64 * 4, CODE + 17 * 4)
    code[68] = branch(LT, CODE + 68 * 4, CODE + 65 * 4)
    code[72] = branch(GE, CODE + 72 * 4, CODE + 69 * 4)
    code[81] = branch(AL, CODE + 81 * 4, CODE + 17 * 4)
    return _pack_rom(code, b"LINK RBVAR\0", b"ZLRV")


def _build_keylink() -> bytes:
    """Like the `multi` link ROM (same SIO handshake → GREEN once linked), but each loop
    iteration also folds KEYINPUT into a halfword accumulator at EWRAM 0x02000000:
    acc = acc*5 + KEYINPUT. So the controller input deterministically affects RAM — the
    input-rollback test needs this (with a key-blind link ROM, mispredicted inputs never
    diverge the sim and the test is vacuous). r13 holds the EWRAM acc pointer; r2/r3 are
    scratch at the loop top (reassigned by the SIO body below)."""
    MULTI = 0x2000
    START = 0x80
    SLAVE = 0x04
    GREEN, RED = 0x03E0, 0x001F
    code = [
        dp_imm(MOV, 0, 0, 0x04000000),      # 0: I/O base
        dp_imm(ADD, 1, 0, 0x100),           # 1: SIO window base (0x04000100)
        dp_imm(MOV, 2, 0, 0x400),           # 2
        dp_imm(ORR, 2, 2, 0x3),             # 3
        strh_imm(2, 0, 0x00),               # 4: DISPCNT = mode 3 + BG2
        dp_imm(MOV, 2, 0, 0x00),            # 5
        strh_imm(2, 1, 0x34),               # 6: RCNT = 0 (serial)
        dp_imm(MOV, 14, 0, 0x00),           # 7: latch = 0
        dp_imm(MOV, 13, 0, 0x02000000),     # 8: r13 = &acc (EWRAM)
        dp_imm(MOV, 2, 0, 0x00),            # 9: acc = 0
        strh_imm(2, 13, 0x00),              # 10: [acc] = 0
        dp_imm(MOV, 2, 0, MULTI),           # 11
        strh_imm(2, 1, 0x28),               # 12: SIOCNT = multi
        # loop: (index 13) — fold KEYINPUT into acc each iteration.
        ldrh_imm(2, 1, 0x30),               # 13: r2 = KEYINPUT (bits 0-9, active low)
        ldrh_imm(3, 13, 0x00),              # 14: r3 = acc
        dp_reg(ADD, 3, 3, 3, LSL, 2),       # 15: r3 = acc*5
        dp_reg(ADD, 3, 3, 2),               # 16: r3 = acc*5 + KEYINPUT
        strh_imm(3, 13, 0x00),              # 17: [acc] = r3
        # --- SIO body (as in the multi ROM) ---
        dp_imm(MOV, 3, 0, MULTI),           # 18
        strh_imm(3, 1, 0x28),               # 19: SIOCNT refresh (id/slave)
        ldrh_imm(2, 1, 0x28),               # 20: r2 = SIOCNT
        dp_reg(MOV, 3, 0, 2, LSR, 4),       # 21: r3 = r2 >> 4
        dp_imm(AND, 3, 3, 0x3),             # 22: r3 = id
        dp_imm(ADD, 4, 3, 0x1),             # 23: r4 = id + 1
        strh_imm(4, 1, 0x2A),               # 24: SIOMLT_SEND = r4
        dp_imm(TST, 0, 2, SLAVE, s=1),      # 25: child?
        0,                                  # 26: bne show (patched)
        dp_imm(MOV, 5, 0, MULTI | START),   # 27
        strh_imm(5, 1, 0x28),               # 28: SIOCNT = start (owner)
        # spin: (index 29)
        ldrh_imm(6, 1, 0x28),               # 29: r6 = SIOCNT
        dp_imm(TST, 0, 6, START, s=1),      # 30: busy?
        0,                                  # 31: bne spin (patched)
        # show: (index 32)
        dp_reg(MOV, 3, 0, 2, LSR, 4),       # 32: r3 = id
        dp_imm(AND, 3, 3, 0x3),             # 33
        dp_imm(EOR, 6, 3, 0x1),             # 34: partnerId
        dp_imm(ADD, 7, 1, 0x20),            # 35: &SIOMULTI0
        dp_reg(ADD, 7, 7, 6, LSL, 1),       # 36: += partnerId*2
        ldrh_imm(8, 7, 0x00),               # 37: partner slot
        dp_imm(ADD, 9, 6, 0x1),             # 38: expected = partnerId + 1
        dp_reg(CMP, 0, 8, 9, s=1),          # 39: slot == expected?
        dp_imm(MOV, 14, 0, 0x1, cond=EQ),   # 40: latch
        dp_imm(CMP, 0, 14, 0x0, s=1),       # 41
        dp_imm(MOV, 10, 0, GREEN, cond=NE), # 42
        dp_imm(MOV, 10, 0, RED, cond=EQ),   # 43
        dp_reg(ORR, 10, 10, 10, LSL, 16),   # 44
        dp_imm(MOV, 11, 0, 0x06000000),     # 45: VRAM
        dp_imm(MOV, 12, 0, 0x12C00),        # 46: 240*160*2
        # fill: (index 47)
        str_post(10, 11, 4),                # 47
        dp_imm(SUB, 12, 12, 0x4, s=1),      # 48
        0,                                  # 49: bne fill (patched)
        0,                                  # 50: b loop (patched)
    ]
    loop_i, spin_i, show_i, fill_i = 13, 29, 32, 47
    code[26] = branch(NE, CODE + 26 * 4, CODE + show_i * 4)
    code[31] = branch(NE, CODE + 31 * 4, CODE + spin_i * 4)
    code[49] = branch(NE, CODE + 49 * 4, CODE + fill_i * 4)
    code[50] = branch(AL, CODE + 50 * 4, CODE + loop_i * 4)
    return _pack_rom(code, b"KEYLINK\0\0", b"ZKEY")


def _build_keylinkdata() -> bytes:
    """Like keylink, but the CABLE PAYLOAD depends on input. Each loop:
        acc = acc*5 + KEYINPUT        (fold input into EWRAM acc, as keylink)
        SIOMLT_SEND = acc             (send the acc over the cable — not a constant)
        <transfer>
        acc = acc + partnerSlot       (fold the RECEIVED partner word back into state)
    So a mispredicted input changes what crosses the cable AND what the partner
    receives — exercising rollback-resim of a transfer whose payload depends on the
    (divergent) simulated state. Plain keylink sends a constant id+1, so its transfers
    are input-INDEPENDENT and never stress this path; a real Pokémon trade's bytes ARE
    game state, exactly like this. Screen is filled a constant color (irrelevant to the
    EWRAM/IWRAM desync oracle). r13 = &acc (EWRAM)."""
    MULTI = 0x2000
    START = 0x80
    SLAVE = 0x04
    RED = 0x001F
    code = [
        dp_imm(MOV, 0, 0, 0x04000000),      # 0: I/O base
        dp_imm(ADD, 1, 0, 0x100),           # 1: SIO window base (0x04000100)
        dp_imm(MOV, 2, 0, 0x400),           # 2
        dp_imm(ORR, 2, 2, 0x3),             # 3
        strh_imm(2, 0, 0x00),               # 4: DISPCNT = mode 3 + BG2
        dp_imm(MOV, 2, 0, 0x00),            # 5
        strh_imm(2, 1, 0x34),               # 6: RCNT = 0 (serial)
        dp_imm(MOV, 13, 0, 0x02000000),     # 7: r13 = &acc (EWRAM)
        dp_imm(MOV, 2, 0, 0x00),            # 8: acc = 0
        strh_imm(2, 13, 0x00),              # 9: [acc] = 0
        dp_imm(MOV, 2, 0, MULTI),           # 10
        strh_imm(2, 1, 0x28),               # 11: SIOCNT = multi
        # loop: (index 12) — fold KEYINPUT into acc.
        ldrh_imm(2, 1, 0x30),               # 12: r2 = KEYINPUT
        ldrh_imm(3, 13, 0x00),              # 13: r3 = acc
        dp_reg(ADD, 3, 3, 3, LSL, 2),       # 14: acc*5
        dp_reg(ADD, 3, 3, 2),               # 15: + KEYINPUT
        strh_imm(3, 13, 0x00),              # 16: acc = acc*5 + key
        # --- SIO body: SEND acc (input-dependent payload) ---
        dp_imm(MOV, 3, 0, MULTI),           # 17
        strh_imm(3, 1, 0x28),               # 18: SIOCNT refresh (id/slave)
        ldrh_imm(2, 1, 0x28),               # 19: r2 = SIOCNT
        ldrh_imm(4, 13, 0x00),              # 20: r4 = acc  (payload)
        strh_imm(4, 1, 0x2A),               # 21: SIOMLT_SEND = acc
        dp_imm(TST, 0, 2, SLAVE, s=1),      # 22: child?
        0,                                  # 23: bne recv (patched)
        dp_imm(MOV, 5, 0, MULTI | START),   # 24
        strh_imm(5, 1, 0x28),               # 25: SIOCNT = start (owner)
        # spin: (index 26)
        ldrh_imm(6, 1, 0x28),               # 26: r6 = SIOCNT
        dp_imm(TST, 0, 6, START, s=1),      # 27: busy?
        0,                                  # 28: bne spin (patched)
        # recv: (index 29) read partner slot and fold it into acc.
        dp_reg(MOV, 3, 0, 2, LSR, 4),       # 29: r3 = id
        dp_imm(AND, 3, 3, 0x3),             # 30
        dp_imm(EOR, 6, 3, 0x1),             # 31: partnerId
        dp_imm(ADD, 7, 1, 0x20),            # 32: &SIOMULTI0
        dp_reg(ADD, 7, 7, 6, LSL, 1),       # 33: += partnerId*2
        ldrh_imm(8, 7, 0x00),               # 34: r8 = partner slot (partner's acc)
        ldrh_imm(9, 13, 0x00),              # 35: r9 = acc
        dp_reg(ADD, 9, 9, 8),               # 36: acc + partner
        strh_imm(9, 13, 0x00),              # 37: acc += partner slot
        # fill: constant color (screen irrelevant to the hash oracle).
        dp_imm(MOV, 10, 0, RED),            # 38
        dp_reg(ORR, 10, 10, 10, LSL, 16),   # 39
        dp_imm(MOV, 11, 0, 0x06000000),     # 40: VRAM
        dp_imm(MOV, 12, 0, 0x12C00),        # 41: 240*160*2
        # fill: (index 42)
        str_post(10, 11, 4),                # 42
        dp_imm(SUB, 12, 12, 0x4, s=1),      # 43
        0,                                  # 44: bne fill (patched)
        0,                                  # 45: b loop (patched)
    ]
    loop_i, spin_i, recv_i, fill_i = 12, 26, 29, 42
    code[23] = branch(NE, CODE + 23 * 4, CODE + recv_i * 4)
    code[28] = branch(NE, CODE + 28 * 4, CODE + spin_i * 4)
    code[44] = branch(NE, CODE + 44 * 4, CODE + fill_i * 4)
    code[45] = branch(AL, CODE + 45 * 4, CODE + loop_i * 4)
    return _pack_rom(code, b"KEYLNKD\0", b"ZKYD")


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
    if mode == "n32owner":
        return _build_n32_owner()
    if mode == "n32child":
        return _build_n32_child()
    if mode == "strict":
        return _build_strict()
    if mode == "rbfix":
        return _build_rbfix()
    if mode == "rbvar":
        return _build_rbvar()
    if mode == "keylink":
        return _build_keylink()
    if mode == "keylinkdata":
        return _build_keylinkdata()
    if mode != "multi":
        raise ValueError(f"unsupported link mode {mode!r}")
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
    n32_owner = "--link-n32-owner" in args
    n32_child = "--link-n32-child" in args
    strict = "--link-strict" in args
    rbfix = "--link-rbfix" in args
    rbvar = "--link-rbvar" in args
    keylink = "--link-keylink" in args
    keylinkdata = "--link-keylinkdata" in args
    flags = ("--soundbias", "--link", "--link-n32-owner", "--link-n32-child",
             "--link-strict", "--link-rbfix", "--link-rbvar", "--link-keylink",
             "--link-keylinkdata")
    args = [a for a in args if a not in flags]
    if n32_owner:
        data, kind, default = build_link("n32owner"), " (link cable, normal-32 owner)", "link_n32_owner.gba"
    elif n32_child:
        data, kind, default = build_link("n32child"), " (link cable, normal-32 child)", "link_n32_child.gba"
    elif rbfix:
        data, kind, default = build_link("rbfix"), " (link cable, fixed-cadence rollback)", "link_rbfix.gba"
    elif rbvar:
        data, kind, default = build_link("rbvar"), " (link cable, variable-cadence rollback)", "link_rbvar.gba"
    elif keylinkdata:
        data, kind, default = build_link("keylinkdata"), " (link cable, sends KEYINPUT acc over the wire)", "link_keylinkdata.gba"
    elif keylink:
        data, kind, default = build_link("keylink"), " (link cable, folds KEYINPUT into RAM)", "link_keylink.gba"
    elif strict:
        data, kind, default = build_link("strict"), " (link cable, strict counter-verify)", "link_strict.gba"
    elif link:
        data, kind, default = build_link("multi"), " (link cable, multiplayer)", "link.gba"
    else:
        data = build(soundbias=soundbias)
        kind, default = (" (SOUNDBIAS 65536 Hz)" if soundbias else ""), "test.gba"
    out = args[0] if args else default
    with open(out, "wb") as f:
        f.write(data)
    print(f"wrote {out}{kind}")
