// Saber Recomper: CHIP-8 runtime.
// Copied next to the generated `game.odin` and built into one native exe. The generated code
// provides GAME_TITLE, ROM, BLOCKS (recompiled block ranges) and run_block(c) (static code for
// each block). Anything the recompiler couldn't reach statically (indirect BNNN targets,
// self-modified code) runs through the interpreter in this file, so behavior stays correct.
package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import rl "vendor:raylib"

W :: 64
H :: 32

CPU :: struct {
	v:        [16]u8,
	i:        u16,
	pc:       u16,
	sp:       u8,
	stack:    [16]u16,
	dt, st:   u8,
	mem:      [4096]u8,
	disp:     [W * H]u8,
	keys:     [16]bool,
	released: [16]bool, // released this frame (FX0A fires on release)
	rng:      u32,
	halted:   bool,
}

FONT := [80]u8 {
	0xF0, 0x90, 0x90, 0x90, 0xF0, 0x20, 0x60, 0x20, 0x20, 0x70, 0xF0, 0x10, 0xF0, 0x80, 0xF0,
	0xF0, 0x10, 0xF0, 0x10, 0xF0, 0x90, 0x90, 0xF0, 0x10, 0x10, 0xF0, 0x80, 0xF0, 0x10, 0xF0,
	0xF0, 0x80, 0xF0, 0x90, 0xF0, 0xF0, 0x10, 0x20, 0x40, 0x40, 0xF0, 0x90, 0xF0, 0x90, 0xF0,
	0xF0, 0x90, 0xF0, 0x10, 0xF0, 0xF0, 0x90, 0xF0, 0x90, 0x90, 0xE0, 0x90, 0xE0, 0x90, 0xE0,
	0xF0, 0x80, 0x80, 0x80, 0xF0, 0xE0, 0x90, 0x90, 0x90, 0xE0, 0xF0, 0x80, 0xF0, 0x80, 0xF0,
	0xF0, 0x80, 0xF0, 0x80, 0x80,
}
FONT_ADDR :: 0x50

// block start for every byte covered by a recompiled block (0xFFFF = none); dirty = written to
block_of: [4096]u16
dirty:    [4096]bool

// ======== ops shared by recompiled code and the interpreter ========

rnd :: proc(c: ^CPU) -> u8 {
	c.rng ~= c.rng << 13
	c.rng ~= c.rng >> 17
	c.rng ~= c.rng << 5
	return u8(c.rng >> 8)
}

cls :: proc(c: ^CPU) {c.disp = {}}

mem_write :: proc(c: ^CPU, addr: u16, val: u8) {
	a := addr & 0xFFF
	c.mem[a] = val
	if b := block_of[a]; b != 0xFFFF do dirty[b] = true // self-modifying code: fall back to the interpreter
}

draw :: proc(c: ^CPU, x, y, n: u8) {
	x0, y0 := int(x) % W, int(y) % H
	c.v[15] = 0
	for row in 0 ..< int(n) {
		py := y0 + row
		if py >= H do break
		bits := c.mem[(int(c.i) + row) & 0xFFF]
		for col in 0 ..< 8 {
			px := x0 + col
			if px >= W do break
			if bits & (0x80 >> uint(col)) == 0 do continue
			p := &c.disp[py * W + px]
			if p^ != 0 do c.v[15] = 1
			p^ ~= 1
		}
	}
}

bcd :: proc(c: ^CPU, x: u8) {
	mem_write(c, c.i, x / 100)
	mem_write(c, c.i + 1, x / 10 % 10)
	mem_write(c, c.i + 2, x % 10)
}

store :: proc(c: ^CPU, x: int) {for r in 0 ..= x do mem_write(c, c.i + u16(r), c.v[r])}
load :: proc(c: ^CPU, x: int) {for r in 0 ..= x do c.v[r] = c.mem[(c.i + u16(r)) & 0xFFF]}

// FX0A: true once a key was pressed and released (stored in VX)
wait_key :: proc(c: ^CPU, x: int) -> bool {
	for k in 0 ..< 16 do if c.released[k] {
		c.v[x] = u8(k)
		c.released = {}
		return true
	}
	return false
}

key :: proc(c: ^CPU, x: u8) -> bool {return c.keys[x & 15]}

call :: proc(c: ^CPU, ret, target: u16) {
	c.stack[c.sp & 15] = ret
	c.sp = (c.sp + 1) & 15
	c.pc = target
}

ret :: proc(c: ^CPU) {
	c.sp = (c.sp - 1) & 15
	c.pc = c.stack[c.sp]
}

// ======== interpreter (fallback) ========

// One instruction. false = halted (unknown opcode) or waiting for a key.
interp_step :: proc(c: ^CPU) -> bool {
	a := c.pc & 0xFFF
	op := u16(c.mem[a]) << 8 | u16(c.mem[(a + 1) & 0xFFF])
	x, y := int(op >> 8 & 15), int(op >> 4 & 15)
	nn, nnn := u8(op), op & 0xFFF
	c.pc = a + 2
	switch op >> 12 {
	case 0x0:
		switch op {
		case 0x00E0: cls(c)
		case 0x00EE: ret(c)
		}
	case 0x1: c.pc = nnn
	case 0x2: call(c, a + 2, nnn)
	case 0x3: if c.v[x] == nn do c.pc += 2
	case 0x4: if c.v[x] != nn do c.pc += 2
	case 0x5: if c.v[x] == c.v[y] do c.pc += 2
	case 0x6: c.v[x] = nn
	case 0x7: c.v[x] += nn
	case 0x8:
		switch op & 15 {
		case 0x0: c.v[x] = c.v[y]
		case 0x1: c.v[x] |= c.v[y]
		case 0x2: c.v[x] &= c.v[y]
		case 0x3: c.v[x] ~= c.v[y]
		case 0x4: s := u16(c.v[x]) + u16(c.v[y]); c.v[x] = u8(s); c.v[15] = u8(s >> 8)
		case 0x5: f := u8(c.v[x] >= c.v[y]); c.v[x] -= c.v[y]; c.v[15] = f
		case 0x6: f := c.v[x] & 1; c.v[x] >>= 1; c.v[15] = f
		case 0x7: f := u8(c.v[y] >= c.v[x]); c.v[x] = c.v[y] - c.v[x]; c.v[15] = f
		case 0xE: f := c.v[x] >> 7; c.v[x] <<= 1; c.v[15] = f
		}
	case 0x9: if c.v[x] != c.v[y] do c.pc += 2
	case 0xA: c.i = nnn
	case 0xB: c.pc = (u16(c.v[0]) + nnn) & 0xFFF
	case 0xC: c.v[x] = rnd(c) & nn
	case 0xD: draw(c, c.v[x], c.v[y], u8(op & 15))
	case 0xE:
		switch nn {
		case 0x9E: if key(c, c.v[x]) do c.pc += 2
		case 0xA1: if !key(c, c.v[x]) do c.pc += 2
		}
	case 0xF:
		switch nn {
		case 0x07: c.v[x] = c.dt
		case 0x0A: if !wait_key(c, x) {c.pc = a; return false}
		case 0x15: c.dt = c.v[x]
		case 0x18: c.st = c.v[x]
		case 0x1E: c.i = (c.i + u16(c.v[x])) & 0xFFF
		case 0x29: c.i = FONT_ADDR + u16(c.v[x] & 15) * 5
		case 0x33: bcd(c, c.v[x])
		case 0x55: store(c, x)
		case 0x65: load(c, x)
		}
	}
	return true
}

// ======== host ========

Config :: struct {
	speed:     int, // instructions per 60 Hz frame
	fg, bg:    rl.Color,
	pad:       [Pad_Btn]int, // CHIP-8 key per pad button (-1 = none)
	recomp:    bool, // false = interpreter only (for comparing)
}

Pad_Btn :: enum {Up, Down, Left, Right, A, B, X, Y, Start}

// keyboard layout: 1234 / QWER / ASDF / ZXCV -> 123C / 456D / 789E / A0BF
KEYMAP := [16]rl.KeyboardKey {
	.X, .ONE, .TWO, .THREE, .Q, .W, .E, .A, .S, .D, .Z, .C, .FOUR, .R, .F, .V,
}

load_config :: proc(path: string) -> Config {
	cfg := Config {
		speed = 15,
		fg = {230, 240, 255, 255},
		bg = {18, 22, 38, 255},
		pad = {.Up = 2, .Down = 8, .Left = 4, .Right = 6, .A = 5, .B = 0, .X = 7, .Y = 9, .Start = 15},
		recomp = true,
	}
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil do return cfg
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if l == "" || l[0] == ';' || l[0] == '#' do continue
		eq := strings.index_byte(l, '=')
		if eq < 0 do continue
		k, v := strings.trim_space(l[:eq]), strings.trim_space(l[eq + 1:])
		switch k {
		case "speed": cfg.speed = clamp(strconv.parse_int(v) or_else 15, 1, 1000)
		case "recomp": cfg.recomp = v != "0"
		case "fg": cfg.fg = parse_color(v, cfg.fg)
		case "bg": cfg.bg = parse_color(v, cfg.bg)
		case:
			if strings.has_prefix(k, "pad_") {
				for b in Pad_Btn {
					name, _ := fmt.enum_value_to_string(b)
					if strings.equal_fold(k[4:], name) {
						n, ok := strconv.parse_int(v, 16)
						cfg.pad[b] = ok ? n & 15 : -1
					}
				}
			}
		}
	}
	return cfg
}

parse_color :: proc(s: string, def: rl.Color) -> rl.Color {
	h := strings.trim_prefix(s, "#")
	if len(h) != 6 do return def
	n, ok := strconv.parse_u64(h, 16)
	if !ok do return def
	return {u8(n >> 16), u8(n >> 8), u8(n), 255}
}

PAD_BUTTONS := [Pad_Btn]rl.GamepadButton {
	.Up = .LEFT_FACE_UP, .Down = .LEFT_FACE_DOWN, .Left = .LEFT_FACE_LEFT, .Right = .LEFT_FACE_RIGHT,
	.A = .RIGHT_FACE_DOWN, .B = .RIGHT_FACE_RIGHT, .X = .RIGHT_FACE_LEFT, .Y = .RIGHT_FACE_UP,
	.Start = .MIDDLE_RIGHT,
}
ARROWS := [4]rl.KeyboardKey{.UP, .DOWN, .LEFT, .RIGHT}

poll_keys :: proc(c: ^CPU, cfg: ^Config) {
	prev := c.keys
	c.keys = {}
	for k, i in KEYMAP do if rl.IsKeyDown(k) do c.keys[i] = true
	for b in Pad_Btn {
		n := cfg.pad[b]
		if n < 0 do continue
		if rl.IsGamepadAvailable(0) && rl.IsGamepadButtonDown(0, PAD_BUTTONS[b]) do c.keys[n] = true
		if int(b) < 4 && rl.IsKeyDown(ARROWS[int(b)]) do c.keys[n] = true
		if b == .A && (rl.IsKeyDown(.SPACE) || rl.IsKeyDown(.ENTER)) do c.keys[n] = true
	}
	for k in 0 ..< 16 do if prev[k] && !c.keys[k] do c.released[k] = true
}

make_beep :: proc() -> rl.Sound {
	RATE :: 44100
	N :: RATE / 10
	samples := make([]i16, N)
	for &s, i in samples {
		s = (i / (RATE / 440 / 2)) % 2 == 0 ? 3000 : -3000
	}
	wave := rl.Wave{frameCount = N, sampleRate = RATE, sampleSize = 16, channels = 1, data = raw_data(samples)}
	return rl.LoadSoundFromWave(wave)
}

cpu_init :: proc(c: ^CPU, seed: u32) {
	c.pc = 0x200
	c.rng = seed | 1
	copy(c.mem[FONT_ADDR:], FONT[:])
	copy(c.mem[0x200:], ROM[:])
}

// --selftest N: runs N frames headless with scripted input, recompiled code and the interpreter
// in lockstep, comparing the whole machine after every block. Writes selftest.txt, exit 0 = match.
selftest :: proc(frames: int, out_path: string) -> bool {
	a, b := new(CPU), new(CPU)
	cpu_init(a, 12345)
	cpu_init(b, 12345)
	static_instrs, interp_instrs := 0, 0
	result := ""
	ok := true
	script: u32 = 7
	held := -1
	frames_loop: for f in 0 ..< frames {
		// scripted input: tap key 5 every 40 frames (passes FX0A waits), otherwise hold a random key
		prev := a.keys
		a.keys = {}
		if f % 40 < 3 do a.keys[5] = true
		if f % 25 == 0 {
			script ~= script << 13; script ~= script >> 17; script ~= script << 5
			held = int(script % 18) // 16, 17 = nothing held
		}
		if held < 16 do a.keys[held] = true
		for k in 0 ..< 16 do if prev[k] && !a.keys[k] do a.released[k] = true
		b.keys, b.released = a.keys, a.released

		budget := 15
		for budget > 0 {
			pc := a.pc & 0xFFF
			if block_of[pc] == pc && !dirty[pc] {
				n, _ := run_block(a)
				if n == 0 {
					if interp_step(b) {ok = false; result = fmt.tprintf("frame %d: recompiled code waits for a key at %03X, the interpreter doesn't", f, pc); break frames_loop}
					break
				}
				for _ in 0 ..< n do interp_step(b)
				static_instrs += n
				budget -= n
			} else {
				ra, rb := interp_step(a), interp_step(b)
				if ra != rb {ok = false; result = fmt.tprintf("frame %d: wait mismatch at %03X", f, pc); break frames_loop}
				if !ra do break
				interp_instrs += 1
				budget -= 1
			}
			if a^ != b^ {
				ok = false
				result = fmt.tprintf("frame %d: state differs after the block at %03X (pc %03X vs %03X, I %03X vs %03X, V %v vs %v)", f, pc, a.pc, b.pc, a.i, b.i, a.v, b.v)
				break frames_loop
			}
		}
		for c in ([]^CPU{a, b}) {
			c.released = {}
			if c.dt > 0 do c.dt -= 1
			if c.st > 0 do c.st -= 1
		}
	}
	if ok {
		total := max(static_instrs + interp_instrs, 1)
		result = fmt.tprintf("OK: %d frames, %d instructions, %.1f%% ran as recompiled code, %d through the interpreter fallback", frames, total, 100 * f64(static_instrs) / f64(total), interp_instrs)
	} else {
		result = strings.concatenate({"FAIL: ", result})
	}
	_ = os.write_entire_file(out_path, result)
	return ok
}

init_blocks :: proc() {
	for &b in block_of do b = 0xFFFF
	for blk in BLOCKS do for a in blk[0] ..< blk[1] do block_of[a & 0xFFF] = blk[0]
}

main :: proc() {
	exe_dir, _ := os.get_executable_directory(context.allocator)
	init_blocks()
	fullscreen := false
	for a, i in os.args[1:] {
		if a == "--fullscreen" do fullscreen = true
		if a == "--selftest" {
			frames := 3600
			if i + 2 < len(os.args) do frames = strconv.parse_int(os.args[i + 2]) or_else frames
			out := len(os.args) > i + 3 ? os.args[i + 3] : strings.concatenate({exe_dir, "/selftest.txt"})
			os.exit(selftest(frames, out) ? 0 : 1)
		}
	}
	cfg := load_config(strings.concatenate({exe_dir, "/controls.ini"}))

	c := new(CPU)
	cpu_init(c, 0x9E3779B9 ~ u32(rl.GetRandomValue(1, 1 << 30)))

	rl.SetConfigFlags({.WINDOW_RESIZABLE, .VSYNC_HINT})
	rl.SetTraceLogLevel(.WARNING)
	rl.InitWindow(1280, 640, strings.clone_to_cstring(GAME_TITLE))
	defer rl.CloseWindow()
	rl.SetExitKey(.ESCAPE)
	rl.SetTargetFPS(60)
	if fullscreen do rl.ToggleBorderlessWindowed()
	rl.InitAudioDevice()
	beep := make_beep()

	for !rl.WindowShouldClose() {
		if rl.IsKeyPressed(.F11) || (rl.IsKeyPressed(.ENTER) && rl.IsKeyDown(.LEFT_ALT)) do rl.ToggleBorderlessWindowed()
		// pad: Back + Start quits (Saber's launcher convention)
		if rl.IsGamepadAvailable(0) && rl.IsGamepadButtonDown(0, .MIDDLE_LEFT) && rl.IsGamepadButtonDown(0, .MIDDLE_RIGHT) do break

		poll_keys(c, &cfg)
		budget := cfg.speed
		for budget > 0 && !c.halted {
			pc := c.pc & 0xFFF
			if cfg.recomp && block_of[pc] == pc && !dirty[pc] {
				n, ok := run_block(c)
				if ok {
					if n == 0 do break // FX0A waiting for a key
					budget -= n
					continue
				}
			}
			if !interp_step(c) do break // waiting for a key
			budget -= 1
		}
		c.released = {}
		if c.dt > 0 do c.dt -= 1
		if c.st > 0 {
			c.st -= 1
			if !rl.IsSoundPlaying(beep) do rl.PlaySound(beep)
		} else if rl.IsSoundPlaying(beep) do rl.StopSound(beep)

		rl.BeginDrawing()
		rl.ClearBackground(rl.BLACK)
		sw, sh := f32(rl.GetScreenWidth()), f32(rl.GetScreenHeight())
		scale := math.floor(min(sw / W, sh / H))
		if scale < 1 do scale = min(sw / W, sh / H)
		ox, oy := (sw - W * scale) / 2, (sh - H * scale) / 2
		rl.DrawRectangleV({ox, oy}, {W * scale, H * scale}, cfg.bg)
		for py in 0 ..< H do for px in 0 ..< W do if c.disp[py * W + px] != 0 {
			rl.DrawRectangleV({ox + f32(px) * scale, oy + f32(py) * scale}, {scale, scale}, cfg.fg)
		}
		rl.EndDrawing()
	}
}
