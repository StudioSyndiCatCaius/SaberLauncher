"""Builds games/chip8/testroms/saber_paddle.ch8: an original CHIP-8 test game for Saber Recomper.

Tiny two-pass assembler, just enough for the test ROM. Controls: 2 / 8 (pad up / down) move
the paddle, any key starts. Exercises calls, skips, key input, FX0A, timers, sound, BCD,
font sprites and random numbers.

Registers: v0-v2 BCD scratch, v3 lives, v4 paddle y, v5 ball x, v6 ball y, v7 dx, v8 dy,
v9 score, vA/vB/vE temp.
"""
import os, sys

def assemble(prog):
    labels, out = {}, []
    # pass 1: addresses
    addr = 0x200
    for item in prog:
        if isinstance(item, str) and item.endswith(":"):
            labels[item[:-1]] = addr
        elif isinstance(item, tuple) and item[0] == "db":
            addr += len(item) - 1
        else:
            addr += 2
    # pass 2
    def v(x):
        return labels[x] if isinstance(x, str) else x
    for item in prog:
        if isinstance(item, str):
            continue
        op, *a = item
        a = [v(x) for x in a]
        if op == "db":
            out += a
            continue
        enc = {
            "cls": lambda: 0x00E0, "ret": lambda: 0x00EE,
            "jp": lambda: 0x1000 | a[0], "call": lambda: 0x2000 | a[0],
            "se": lambda: 0x3000 | a[0] << 8 | a[1], "sne": lambda: 0x4000 | a[0] << 8 | a[1],
            "ld": lambda: 0x6000 | a[0] << 8 | a[1], "add": lambda: 0x7000 | a[0] << 8 | a[1],
            "mov": lambda: 0x8000 | a[0] << 8 | a[1] << 4, "sub": lambda: 0x8005 | a[0] << 8 | a[1] << 4,
            "ldi": lambda: 0xA000 | a[0], "rnd": lambda: 0xC000 | a[0] << 8 | a[1],
            "drw": lambda: 0xD000 | a[0] << 8 | a[1] << 4 | a[2],
            "skp": lambda: 0xE09E | a[0] << 8, "sknp": lambda: 0xE0A1 | a[0] << 8,
            "lddt": lambda: 0xF007 | a[0] << 8, "ldk": lambda: 0xF00A | a[0] << 8,
            "setdt": lambda: 0xF015 | a[0] << 8, "setst": lambda: 0xF018 | a[0] << 8,
            "font": lambda: 0xF029 | a[0] << 8, "bcd": lambda: 0xF033 | a[0] << 8,
            "rdregs": lambda: 0xF065 | a[0] << 8,
        }[op]()
        out += [enc >> 8, enc & 0xFF]
    return bytes(out)

F = 0xF
prog = [
    "start:",
    ("cls",),
    ("ldi", "title"), ("ld", 0xA, 18), ("ld", 0xB, 12), ("drw", 0xA, 0xB, 8),   # "press a key" art
    ("ldk", 0xE),                                   # FX0A: wait for any key
    ("cls",),
    ("ld", 3, 3), ("ld", 9, 0), ("ld", 4, 12),
    ("call", "serve"),
    ("call", "draw_paddle"), ("call", "draw_ball"), ("call", "draw_score"), ("call", "draw_lives"),
    "loop:",
    ("lddt", 0xE), ("se", 0xE, 0), ("jp", "loop"),  # frame pacing
    ("ld", 0xE, 2), ("setdt", 0xE),
    ("ld", 0xE, 2), ("sknp", 0xE), ("call", "paddle_up"),
    ("ld", 0xE, 8), ("sknp", 0xE), ("call", "paddle_down"),
    ("call", "draw_ball"),                          # erase
    ("call", "move_ball"),
    ("se", 5, 2), ("jp", "no_hit"),                 # at the paddle column?
    ("mov", 0xA, 6), ("sub", 0xA, 4),               # vA = y - paddle, vF = y >= paddle
    ("se", F, 1), ("jp", "no_hit"),
    ("ld", 0xB, 5), ("sub", 0xB, 0xA),              # vF = 5 >= vA
    ("se", F, 1), ("jp", "no_hit"),
    ("ld", 7, 1),                                   # bounce right
    ("call", "add_score"),
    ("ld", 0xE, 3), ("setst", 0xE),
    "no_hit:",
    ("se", 5, 0), ("jp", "draw"),
    ("call", "lose_life"),
    ("se", 3, 0), ("jp", "draw"),
    # game over: wait for a key, restart
    ("ldi", "title"), ("ld", 0xA, 28), ("ld", 0xB, 12), ("drw", 0xA, 0xB, 8),
    ("ldk", 0xE),
    ("jp", "start"),
    "draw:",
    ("call", "draw_ball"),
    ("jp", "loop"),

    "move_ball:",
    ("call", "addx"),
    ("se", 6, 0), ("jp", "mb1"), ("ld", 8, 1),
    "mb1:",
    ("se", 6, 31), ("jp", "mb2"), ("ld", 8, 0xFF),
    "mb2:",
    ("se", 5, 63), ("jp", "mb3"), ("ld", 7, 0xFF), ("ld", 0xE, 1), ("setst", 0xE),
    "mb3:",
    ("ret",),
    "addx:",                                         # v5 += dx, v6 += dy (8XY4 via helper regs)
    ("ld", 0xB, 0),
    ("mov", 0xB, 7), ("db", 0x85, 0xB4),             # ADD v5, vB
    ("mov", 0xB, 8), ("db", 0x86, 0xB4),             # ADD v6, vB
    ("ret",),

    "serve:",
    ("ld", 5, 32), ("rnd", 6, 15), ("add", 6, 8),
    ("ld", 7, 1), ("rnd", 8, 1), ("se", 8, 0), ("jp", "sv1"), ("ld", 8, 0xFF),
    "sv1:",
    ("ret",),

    "paddle_up:",
    ("se", 4, 0), ("jp", "pu1"), ("ret",),
    "pu1:",
    ("call", "draw_paddle"), ("add", 4, 0xFF), ("call", "draw_paddle"), ("ret",),
    "paddle_down:",
    ("se", 4, 26), ("jp", "pd1"), ("ret",),
    "pd1:",
    ("call", "draw_paddle"), ("add", 4, 1), ("call", "draw_paddle"), ("ret",),

    "draw_paddle:",
    ("ldi", "paddle"), ("ld", 0xA, 2), ("drw", 0xA, 4, 6), ("ret",),
    "draw_ball:",
    ("ldi", "ball"), ("drw", 5, 6, 1), ("ret",),

    "add_score:",
    ("call", "draw_score"), ("add", 9, 1), ("call", "draw_score"), ("ret",),
    "draw_score:",
    ("ldi", "buf"), ("bcd", 9), ("rdregs", 2),
    ("font", 1), ("ld", 0xA, 50), ("ld", 0xB, 1), ("drw", 0xA, 0xB, 5),
    ("font", 2), ("ld", 0xA, 56), ("drw", 0xA, 0xB, 5),
    ("ret",),
    "lose_life:",
    ("call", "draw_lives"), ("add", 3, 0xFF), ("call", "draw_lives"),
    ("ld", 0xE, 20), ("setst", 0xE),
    ("call", "serve"),
    ("ret",),
    "draw_lives:",
    ("font", 3), ("ld", 0xA, 8), ("ld", 0xB, 1), ("drw", 0xA, 0xB, 5), ("ret",),

    "paddle:", ("db", 0x80, 0x80, 0x80, 0x80, 0x80, 0x80),
    "ball:", ("db", 0x80),
    "title:", ("db", 0x3C, 0x42, 0x99, 0xA5, 0xA5, 0x99, 0x42, 0x3C),   # a little round "saber" emblem
    "buf:", ("db", 0, 0, 0),
]

rom = assemble(prog)
out = os.path.join(sys.argv[1], "saber_paddle.ch8")
with open(out, "wb") as f:
    f.write(rom)
print(f"{out}: {len(rom)} bytes")
