package saber

import "base:runtime"
import "core:c"
import rl "vendor:raylib"
import "platforms"

// Virtual cursor: the game pad drives the system mouse pointer, for windows a controller can't work
// (an emulator's settings dialog, a launcher's login screen...). Turned on and off from Lua:
//
//   VirtualCursor_SetEnabled(true | false)
//   VirtualCursor_IsEnabled() -> bool
//
// While it's on, the pad is the mouse and nothing else: Saber's own menus ignore it (input_poll), and
// so do games Saber runs itself (retro_update_input). The keyboard still works, the Guide / Home
// button still opens the overlay, and holding Back + Start for a second turns the cursor off, so a
// script that forgets to can never leave the pad stuck. Turned on during a game / app session, it goes
// off with the session.
//
// The Home overlay of a running game / app (pause_menu) has a "Virtual Cursor: On / Off" row, and Y
// there toggles it too. While the overlay is up the cursor rests (vcursor_suspend): the overlay is
// driven with the pad as usual, and the cursor comes back when it closes (unless it was toggled off).
//
//   left stick      move (faster the further it's pushed); d-pad: slow nudge
//   RT held         faster (up to VCURSOR_FAST times, by how far it's pulled)
//   LT held         slower, precise (down to VCURSOR_SLOW times)
//   A               left button (held = drag)
//   B               right button
//   X               middle button
//   Y               Windows' on-screen keyboard on / off (osk.exe: click its keys, they type into
//                   the program); goes away with the cursor
//   right stick     scroll (up / down, left / right)
//
// The pad is read from XInput (works while another program has the focus) merged with raylib's
// pads (non-XInput controllers; fresh whenever Saber polls its events).

VCURSOR_SPEED :: 1000 // px / s, stick all the way
VCURSOR_FAST :: 2.5 // RT all the way: this many times faster
VCURSOR_SLOW :: 0.25 // LT all the way: this many times the speed
VCURSOR_NUDGE :: 220 // px / s, d-pad
VCURSOR_SCROLL :: 12 // wheel notches / s, stick all the way
VCURSOR_DEAD :: 0.18
VCURSOR_TRIGGER_DEAD :: 0.08
VCURSOR_ESCAPE_SEC :: 1.0

vcursor: struct {
	on:        bool,
	last:      f64,                          // last update (0 = first one)
	fx, fy:    f32,                          // sub-pixel movement carried over
	sx, sy:    f32,                          // part notches of scroll carried over
	held:      [platforms.Mouse_Button]bool, // buttons it holds down
	escape_at: f64,                          // Back + Start held since (0 = not held)
	ignore:    u16,                          // pad buttons down when it went on: no click until let go
	prev:      u16,                          // pad buttons at the last step (presses = edges)
	osk:       bool,                         // it opened the on-screen keyboard
}

VCURSOR_BUTTONS := [platforms.Mouse_Button]u16 {
	.Left   = platforms.PAD_A,
	.Right  = platforms.PAD_B,
	.Middle = platforms.PAD_X,
}

vcursor_set :: proc(on: bool) {
	if on == vcursor.on do return
	if !on {
		if vcursor.osk do platforms.screen_keyboard_close()
		vcursor.osk = false
	}
	vcursor_switch(on)
	if on {
		set_status("Virtual cursor on: A click, B right click, RT faster, LT slower, Y keyboard (hold Back + Start to stop)")
	} else {
		set_status("Virtual cursor off")
		eat_input()
	}
	plugin_logf("virtual cursor %s", on ? "on" : "off")
}

// On / off without a word, keeping the on-screen keyboard: the Home overlay rests the cursor while
// it's up (on = false) and wakes it after (on = true).
vcursor_suspend :: proc(suspend: bool) {
	vcursor_switch(!suspend)
}

vcursor_switch :: proc(on: bool) {
	if on == vcursor.on do return
	if !on do vcursor_release()
	vcursor.on = on
	vcursor.last = 0
	vcursor.fx, vcursor.fy, vcursor.sx, vcursor.sy = 0, 0, 0, 0
	vcursor.escape_at = 0
	// the A that picked "Virtual Cursor" / Resume in the overlay is still down: it mustn't click
	vcursor.ignore = on ? vcursor_pad().buttons : 0
	vcursor.prev = vcursor.ignore
}

// Lets go of every mouse button the cursor holds.
vcursor_release :: proc() {
	for b in platforms.Mouse_Button {
		if !vcursor.held[b] do continue
		vcursor.held[b] = false
		platforms.mouse_button(b, false)
	}
}

// XInput pads merged with raylib's.
vcursor_pad :: proc() -> platforms.Pad_State {
	pad, _ := platforms.xinput_pad()
	far :: proc(cur: ^f32, v: f32) {if abs(v) > abs(cur^) do cur^ = v}
	BUTTONS :: [?]struct {
		rl:  rl.GamepadButton,
		bit: u16,
	} {
		{.RIGHT_FACE_DOWN, platforms.PAD_A},
		{.RIGHT_FACE_RIGHT, platforms.PAD_B},
		{.RIGHT_FACE_LEFT, platforms.PAD_X},
		{.RIGHT_FACE_UP, platforms.PAD_Y},
		{.LEFT_TRIGGER_1, platforms.PAD_LB},
		{.RIGHT_TRIGGER_1, platforms.PAD_RB},
		{.MIDDLE_LEFT, platforms.PAD_BACK},
		{.MIDDLE_RIGHT, platforms.PAD_START},
		{.LEFT_FACE_UP, platforms.PAD_UP},
		{.LEFT_FACE_DOWN, platforms.PAD_DOWN},
		{.LEFT_FACE_LEFT, platforms.PAD_LEFT},
		{.LEFT_FACE_RIGHT, platforms.PAD_RIGHT},
	}
	for p in 0 ..< i32(MAX_PADS) {
		if !rl.IsGamepadAvailable(p) do continue
		for b in BUTTONS do if rl.IsGamepadButtonDown(p, b.rl) do pad.buttons |= b.bit
		// raylib's trigger "buttons" (its axes rest at -1 on some pads and 0 on others: not trusted)
		if rl.IsGamepadButtonDown(p, .LEFT_TRIGGER_2) do pad.lt = max(pad.lt, 1)
		if rl.IsGamepadButtonDown(p, .RIGHT_TRIGGER_2) do pad.rt = max(pad.rt, 1)
		far(&pad.lx, rl.GetGamepadAxisMovement(p, .LEFT_X))
		far(&pad.ly, rl.GetGamepadAxisMovement(p, .LEFT_Y))
		far(&pad.rx, rl.GetGamepadAxisMovement(p, .RIGHT_X))
		far(&pad.ry, rl.GetGamepadAxisMovement(p, .RIGHT_Y))
	}
	return pad
}

// Past the dead zone, squared: fine control near the centre, full speed at the edge.
vcursor_curve :: proc(v: f32) -> f32 {
	a := abs(v)
	if a <= VCURSOR_DEAD do return 0
	t := min((a - VCURSOR_DEAD) / (1 - VCURSOR_DEAD), 1)
	return v < 0 ? -t * t : t * t
}

// How far a trigger is pulled, 0..1 past its dead zone.
vcursor_trigger :: proc(v: f32) -> f32 {
	return clamp((v - VCURSOR_TRIGGER_DEAD) / (1 - VCURSOR_TRIGGER_DEAD), 0, 1)
}

// One step of the cursor; called every frame (input_poll) and from the session loop while a program
// runs. Movement is scaled by the time since the last step, so the call rate doesn't matter.
vcursor_update :: proc() {
	if !vcursor.on do return
	now := rl.GetTime()
	dt := vcursor.last == 0 ? 0 : f32(min(now - vcursor.last, 0.1))
	vcursor.last = now
	pad := vcursor_pad()
	vcursor.ignore &= pad.buttons // let go: counts again
	pressed := pad.buttons & ~vcursor.prev & ~vcursor.ignore
	vcursor.prev = pad.buttons
	has :: proc(pad: platforms.Pad_State, bits: u16) -> bool {return pad.buttons & bits == bits}

	// Back + Start held: the way out
	if has(pad, platforms.PAD_BACK | platforms.PAD_START) {
		if vcursor.escape_at == 0 {
			vcursor.escape_at = now
		} else if now - vcursor.escape_at >= VCURSOR_ESCAPE_SEC {
			vcursor_set(false)
			return
		}
	} else {
		vcursor.escape_at = 0
	}

	// move: RT speeds up, LT slows down, each by how far it's pulled
	speed := (1 + (VCURSOR_FAST - 1) * vcursor_trigger(pad.rt)) * (1 - (1 - VCURSOR_SLOW) * vcursor_trigger(pad.lt))
	vx := vcursor_curve(pad.lx) * VCURSOR_SPEED
	vy := vcursor_curve(pad.ly) * VCURSOR_SPEED
	if has(pad, platforms.PAD_LEFT) do vx -= VCURSOR_NUDGE
	if has(pad, platforms.PAD_RIGHT) do vx += VCURSOR_NUDGE
	if has(pad, platforms.PAD_UP) do vy -= VCURSOR_NUDGE
	if has(pad, platforms.PAD_DOWN) do vy += VCURSOR_NUDGE
	vcursor.fx += vx * speed * dt
	vcursor.fy += vy * speed * dt
	ix, iy := int(vcursor.fx), int(vcursor.fy)
	if ix != 0 || iy != 0 {
		vcursor.fx -= f32(ix)
		vcursor.fy -= f32(iy)
		platforms.mouse_move(ix, iy)
	}

	// buttons follow the pad's: held = held, so drags work
	for b in platforms.Mouse_Button {
		down := pad.buttons & ~vcursor.ignore & VCURSOR_BUTTONS[b] != 0
		if down == vcursor.held[b] do continue
		vcursor.held[b] = down
		platforms.mouse_button(b, down)
	}

	// scroll: stick up = wheel up
	vcursor.sy += -vcursor_curve(pad.ry) * VCURSOR_SCROLL * dt
	vcursor.sx += vcursor_curve(pad.rx) * VCURSOR_SCROLL * dt
	if n := int(vcursor.sy); n != 0 {
		vcursor.sy -= f32(n)
		platforms.mouse_wheel(n)
	}
	if n := int(vcursor.sx); n != 0 {
		vcursor.sx -= f32(n)
		platforms.mouse_wheel(n, horizontal = true)
	}

	// Y: the on-screen keyboard (closed by hand, it's simply opened again on the next Y)
	if pressed & platforms.PAD_Y != 0 {
		if platforms.screen_keyboard_visible() {
			platforms.screen_keyboard_close()
			vcursor.osk = false
		} else if platforms.screen_keyboard_open() {
			vcursor.osk = true
		} else {
			set_status("Couldn't open the on-screen keyboard (osk.exe)")
		}
	}
}

// A small pill at the top of Saber's screen while the cursor is on, with the way out.
draw_vcursor_hint :: proc(w: f32) {
	if !vcursor.on do return
	text := "Virtual cursor  ·  A click  ·  B right click  ·  RT faster  ·  LT slower  ·  Y keyboard  ·  hold Back + Start to stop"
	tw := measure_t(text, 15)
	r := rl.Rectangle{(w - tw) * 0.5 - 18, 14, tw + 36, 32}
	rl.DrawRectangleRounded(r, 1, 12, with_alpha(COL_PANEL_SOLID, 230))
	draw_t(text, r.x + 18, r.y + 8, 15, COL_TEXT)
}

// VirtualCursor_SetEnabled(on)
lua_vcursor_set_enabled :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	vcursor_set(lua_toboolean(L, 1) != 0)
	return 0
}

// VirtualCursor_IsEnabled() -> bool
lua_vcursor_is_enabled :: proc "c" (L: ^lua_State) -> c.int {
	context = runtime.default_context()
	lua_pushboolean(L, vcursor.on ? 1 : 0)
	return 1
}
