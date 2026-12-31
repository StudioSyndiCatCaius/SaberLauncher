-- Saber Gui: immediate-mode widgets for channels.
--
-- Embedded in Saber.exe (channels.odin #loads it) and run in every channel's Lua state before
-- channel.lua, so every channel can call Gui_* inside frame(). Saber calls __gui_begin before the
-- channel's frame() and __gui_end after it. Reference: src/GUI.md.
--
-- Built only on the channel API (Draw_*, Input, Mouse, Text_*, Set_Hints, Theme_Color, ...):
--   * layout is plain rectangles {x, y, w, h} with helpers (Gui_Cut, Gui_Split, Gui_Column...)
--   * focus moves spatially: a direction goes to the nearest widget that way, groups can trap /
--     remember focus, nav = {left = "id"} overrides a move
--   * every widget returns its state (focused, hovered, t = focus animation 0..1) so a channel can
--     draw its own look (opts.draw = false, or opts.draw = function(r, st) ... end), or style the
--     default look (Gui_Style)

local G = {
	frame = 0, dt = 0, w = 0, h = 0,
	focus = nil, focus_rect = nil,
	nodes = {}, by_id = {},
	state = {},
	popups = {}, popup_prev = {}, popup_seen = {}, popup_opened = {}, popup_rect = {}, layer_stack = {}, layer = 0,
	groups = {}, group_stack = {},
	scrolls = {}, clips = {},
	inp = {}, mx = 0, my = 0, click = false, down = false, free = false, wheel = 0, pad = false,
	dir_used = false, a_used = false, b_used = false, click_used = false,
	editing = nil, osk = false, osk_sel = 0, osk_bar = nil, edit_new = false,
	user_style = {}, S = nil,
	hover_id = nil, hints = nil,
}

-- ---------------------------------------------------------------------------
-- small helpers

local function clamp(v, a, b) if v < a then return a elseif v > b then return b end return v end

local function approach(cur, target, speed)
	local k = 1 - math.exp(-speed * G.dt)
	return cur + (target - cur) * k
end

local function R(r)
	if not r then return { x = 0, y = 0, w = 0, h = 0 } end
	return { x = r.x or r[1] or 0, y = r.y or r[2] or 0, w = r.w or r[3] or 0, h = r.h or r[4] or 0 }
end

local function inside(r, x, y) return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h end

local function col(c)
	if type(c) == "table" then return { c[1] or c.r or 0, c[2] or c.g or 0, c[3] or c.b or 0, c[4] or c.a or 255 } end
	return Theme_Color(c)
end

local function mix(a, b, t)
	a, b = col(a), col(b)
	return { a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t, a[4] + (b[4] - a[4]) * t }
end

local function alpha(c, a)
	c = col(c)
	return { c[1], c[2], c[3], a }
end

local function rect(r, c, rad) Draw_Rect(r.x, r.y, r.w, r.h, c, rad or 0) end
local function outline(r, c, th, rad) Draw_Outline(r.x, r.y, r.w, r.h, c, th or 2, rad or 0) end

-- text in a box: align = left | center | right, vertically centred, cut with "..." when too wide
local function text_in(s, r, size, c, align)
	s = tostring(s or "")
	if s == "" then return end
	local y = r.y + (r.h - size) * 0.5
	local tw = Text_Width(s, size)
	if tw > r.w or align == nil or align == "left" then
		Draw_Text_Fit(s, r.x, y, r.w, size, c)
	elseif align == "center" then
		Draw_Text(s, r.x + r.w * 0.5, y, size, c, "center")
	else
		Draw_Text(s, r.x + r.w, y, size, c, "right")
	end
end

Gui_Mix, Gui_Alpha, Gui_Color = mix, alpha, col

-- ---------------------------------------------------------------------------
-- style

local function default_style()
	local accent = Theme_Color("accent")
	local panel = alpha(Theme_Color("panel"), 225)
	return {
		accent = accent,                  -- focus / selection
		text = Theme_Color("text"),
		muted = Theme_Color("muted"),
		warn = Theme_Color("warn"),
		panel = panel,                    -- widget fill
		panel_hi = mix(panel, accent, 0.28), -- focused / hovered fill
		popup = alpha(Theme_Color("panel"), 245),
		dim = { 0, 0, 0, 150 },           -- behind popups
		on_accent = { 16, 18, 24, 255 },  -- text on accent fills (badges, selected tabs)
		radius = 14,
		size = 20,                        -- text
		small = 15,
		pad = 16,
		outline = 2.5,                    -- focus outline width (0 = none)
	}
end

-- Gui_Style({...}) merges into the channel's style (kept until changed); Gui_Style() -> the current one.
-- Gui_Style(false) resets to Saber's default look.
function Gui_Style(t)
	if t == false then G.user_style = {}
	elseif type(t) == "table" then
		for k, v in pairs(t) do G.user_style[k] = v end
	end
	local s = default_style()
	for k, v in pairs(G.user_style) do s[k] = v end
	if G.user_style.panel and not G.user_style.panel_hi then s.panel_hi = mix(s.panel, s.accent, 0.28) end
	G.S = s
	return s
end

-- ---------------------------------------------------------------------------
-- layout

function Gui_Screen() return { x = 0, y = 0, w = G.w, h = G.h } end

-- Gui_Inset(r, all) / (r, x, y) / (r, left, top, right, bottom)
function Gui_Inset(r, l, t, rt, b)
	r = R(r)
	l = l or 0
	if t == nil then t, rt, b = l, l, l
	elseif rt == nil then rt, b = l, t end
	return { x = r.x + l, y = r.y + t, w = math.max(0, r.w - l - rt), h = math.max(0, r.h - t - b) }
end

-- piece, rest = Gui_Cut(r, "left"|"right"|"top"|"bottom", size [, gap]); size < 1 = a fraction
function Gui_Cut(r, side, size, gap)
	r = R(r)
	gap = gap or 0
	local horiz = side == "left" or side == "right"
	local total = horiz and r.w or r.h
	if size < 1 and size > 0 then size = total * size end
	size = math.min(size, total)
	local rest = math.max(0, total - size - gap)
	if side == "left" then return { x = r.x, y = r.y, w = size, h = r.h }, { x = r.x + size + gap, y = r.y, w = rest, h = r.h } end
	if side == "right" then return { x = r.x + r.w - size, y = r.y, w = size, h = r.h }, { x = r.x, y = r.y, w = rest, h = r.h } end
	if side == "top" then return { x = r.x, y = r.y, w = r.w, h = size }, { x = r.x, y = r.y + size + gap, w = r.w, h = rest } end
	return { x = r.x, y = r.y + r.h - size, w = r.w, h = size }, { x = r.x, y = r.y, w = r.w, h = rest }
end

-- Gui_Split(r, "h"|"v", n | {weights}, gap) -> list of rects ("h" = side by side, "v" = stacked)
function Gui_Split(r, dir, parts, gap)
	r = R(r)
	gap = gap or 0
	local weights = type(parts) == "table" and parts or {}
	if type(parts) == "number" then for i = 1, parts do weights[i] = 1 end end
	local sum = 0
	for _, w in ipairs(weights) do sum = sum + w end
	local total = (dir == "h" and r.w or r.h) - gap * (#weights - 1)
	local out, at = {}, dir == "h" and r.x or r.y
	for i, w in ipairs(weights) do
		local size = total * w / sum
		if dir == "h" then out[i] = { x = at, y = r.y, w = size, h = r.h } else out[i] = { x = r.x, y = at, w = r.w, h = size } end
		at = at + size + gap
	end
	return out
end

-- Gui_Center(r, w, h) -> a w x h rect centred in r
function Gui_Center(r, w, h)
	r = R(r)
	w, h = math.min(w, r.w), math.min(h, r.h)
	return { x = r.x + (r.w - w) * 0.5, y = r.y + (r.h - h) * 0.5, w = w, h = h }
end

-- local col = Gui_Column(r, gap): col:next(h) -> rect, col:skip(h), col:rest() -> the space left
-- local row = Gui_Row(r, gap):    row:next(w) -> rect, row:skip(w), row:rest()
local function cursor(r, gap, vertical)
	r = R(r)
	local c = { r = r, at = vertical and r.y or r.x, gap = gap or 0 }
	function c:next(size)
		local out
		if vertical then out = { x = r.x, y = self.at, w = r.w, h = size } else out = { x = self.at, y = r.y, w = size, h = r.h } end
		self.at = self.at + size + self.gap
		return out
	end
	function c:skip(size) self.at = self.at + size end
	function c:rest()
		if vertical then return { x = r.x, y = self.at, w = r.w, h = math.max(0, r.y + r.h - self.at) } end
		return { x = self.at, y = r.y, w = math.max(0, r.x + r.w - self.at), h = r.h }
	end
	function c:used() return self.at - (vertical and r.y or r.x) - self.gap end
	return c
end
function Gui_Column(r, gap) return cursor(r, gap, true) end
function Gui_Row(r, gap) return cursor(r, gap, false) end

-- ---------------------------------------------------------------------------
-- focus core

local function active() return G.layer == #G.popups end

local function clip_ok(x, y)
	local c = G.clips[#G.clips]
	return not c or inside(c, x, y)
end

local function hover(r)
	return G.free and not G.pad and active() and inside(r, G.mx, G.my) and clip_ok(G.mx, G.my)
end

local function wstate(id)
	local s = G.state[id]
	if not s then
		s = { t = 0 }
		G.state[id] = s
	end
	s.seen = G.frame
	return s
end

local function node(id, r, o)
	local n = { id = id, x = r.x, y = r.y, w = r.w, h = r.h, layer = G.layer, group = G.group_stack[#G.group_stack], nav = o and o.nav }
	local sc = G.scrolls[#G.scrolls]
	if sc then
		n.scroll = sc
		sc.bottom = math.max(sc.bottom, r.y + r.h)
	end
	G.nodes[#G.nodes + 1] = n
	G.by_id[id] = n
	return n
end

local function is_focused(id) return G.focus == id and active() end

-- registers a focusable widget and handles hover / click / A. -> st, persistent state
local function interact(id, r, o)
	o = o or {}
	local n = node(id, r, o)
	local s = wstate(id)
	local f = is_focused(id)
	local h = hover(r) and not o.disabled
	if h and G.hover_id ~= id then
		G.hover_id = id
		Play_Sfx("over")
	end
	local pressed = false
	if not o.disabled then
		if h and G.click and not G.click_used then
			-- lists / grids (no_press) only take the focus: the click is left for the item under it
			if not o.no_press then
				G.click_used = true
				pressed = true
			end
			G.focus = id
			f = true
		elseif f and G.inp.a and not G.a_used and not G.editing and not o.no_press then
			G.a_used = true
			pressed = true
		end
	end
	s.t = approach(s.t, (f or h) and 1 or 0, 16)
	return { focused = f, hovered = h, pressed = pressed, t = s.t, disabled = o.disabled == true, node = n }, s
end

-- a direction this widget used itself (so focus doesn't move)
local function use_dir() G.dir_used = true end

function Gui_Focus(id) G.focus = id end

-- moves a list's / grid's selection to item i (e.g. after flipping a page)
function Gui_Select(id, i)
	local s = wstate(id)
	s.sel = i
	s.follow = true
end
function Gui_Focused() return G.focus end

-- Gui_Group(id [, {trap = "all"|"x"|"y", remember = true}]) ... Gui_Group_End()
-- trap: directions on that axis stay inside the group; remember: entering it again focuses its
-- last focused widget.
function Gui_Group(id, o)
	o = o or {}
	local g = G.groups[id] or {}
	g.trap = o.trap
	g.remember = o.remember ~= false
	G.groups[id] = g
	G.group_stack[#G.group_stack + 1] = id
end
function Gui_Group_End() G.group_stack[#G.group_stack] = nil end

-- true (once) when B / Esc was pressed and nothing above the caller (popup, text field) took it
function Gui_Back()
	if G.inp.b and not G.b_used and active() and not G.editing then
		G.b_used = true
		return true
	end
	return false
end

-- Gui_Hints({{"A", "Select"}, {"B", "Back"}}) -> drawn in the footer
function Gui_Hints(list) G.hints = list end

-- the raw input / mouse this frame, for custom widgets (nil-safe even before the first frame)
function Gui_Input() return G.inp end

-- ---------------------------------------------------------------------------
-- drawing helpers for custom looks

local function focus_ring(r, st, rad)
	local S = G.S
	if st.focused and S.outline > 0 then outline(r, S.accent, S.outline, rad or S.radius) end
end

local function fill_for(st, o)
	local S = G.S
	if st.disabled then return alpha(S.panel, 120) end
	return mix(o and o.color or S.panel, o and o.color_hi or S.panel_hi, st.t)
end

local function draw_image(r, path, o)
	o = o or {}
	if not path or path == "" then return false end
	if path:match("%.glsl$") or path:match("%.frag$") or path:match("%.fs$") then
		return Draw_Shader(path, r.x, r.y, r.w, r.h, { alpha = o.alpha, radius = o.radius })
	end
	return Draw_Image(path, r.x, r.y, r.w, r.h, { fit = o.fit or "cover", alpha = o.alpha, radius = o.radius })
end

local function initials_tile(r, title, rad)
	local S = G.S
	rect(r, mix(S.panel_hi, { 0, 0, 0, 255 }, 0.25), rad)
	local s = ""
	for w in tostring(title or ""):gmatch("%w+") do
		s = s .. w:sub(1, 1):upper()
		if #s >= 2 then break end
	end
	local size = math.min(r.h * 0.4, 64)
	Draw_Text(s, r.x + r.w * 0.5, r.y + (r.h - size) * 0.5, size, alpha(S.text, 180), "center")
end

local function custom_draw(o, r, st)
	if o and type(o.draw) == "function" then
		o.draw(r, st)
		return true
	end
	return o and o.draw == false
end

-- ---------------------------------------------------------------------------
-- plain widgets

-- Gui_Panel(r [, {color, radius, outline = color, shadow = true}])
function Gui_Panel(r, o)
	r, o = R(r), o or {}
	local S = G.S
	local rad = o.radius or S.radius
	if o.shadow ~= false then rect({ x = r.x, y = r.y + 6, w = r.w, h = r.h }, { 0, 0, 0, 60 }, rad) end
	rect(r, o.color or S.panel, rad)
	if o.outline then outline(r, o.outline, o.outline_width or 1.5, rad) end
end

-- Gui_Label(r, text [, {size, color, align = "left"|"center"|"right", wrap = true, valign = "top"}])
-- -> height used (wrapped text)
function Gui_Label(r, text, o)
	r, o = R(r), o or {}
	local S = G.S
	local size = o.size or S.size
	local c = o.color or S.text
	if o.wrap then
		local lh = math.floor(size * 1.4)
		local y = r.y
		for _, line in ipairs(Text_Wrap(tostring(text or ""), size, r.w)) do
			if r.h > 0 and y + lh > r.y + r.h + 1 then break end
			local lr = { x = r.x, y = y, w = r.w, h = lh }
			text_in(line, lr, size, c, o.align)
			y = y + lh
		end
		return y - r.y
	end
	if o.valign == "top" then
		text_in(text, { x = r.x, y = r.y, w = r.w, h = size }, size, c, o.align)
	else
		text_in(text, r, size, c, o.align)
	end
	return size
end

-- Gui_Image(r, path [, {fit = "cover"|"contain"|"stretch", radius, alpha}]) -> drawn
-- (.glsl / .frag / .fs = a Shadertoy-style shader)
function Gui_Image(r, path, o) return draw_image(R(r), path, o) end

-- Gui_Progress(r, fraction [, label [, {color}]]) fraction < 0 = unknown (animated)
function Gui_Progress(r, frac, label, o)
	r, o = R(r), o or {}
	local S = G.S
	local bar = r
	if label and label ~= "" then
		local top
		top, bar = Gui_Cut(r, "top", math.max(0, r.h - 10), 0)
		text_in(label, top, S.small + 1, S.text, "left")
	end
	bar = { x = bar.x, y = bar.y + bar.h - 10, w = bar.w, h = 10 }
	rect(bar, alpha(S.text, 30), 5)
	local c = o.color or S.accent
	if frac and frac >= 0 then
		local w = bar.w * clamp(frac, 0, 1)
		if w > 1 then rect({ x = bar.x, y = bar.y, w = math.max(w, 10), h = bar.h }, c, 5) end
	else
		local t = (Time() * 0.6) % 1
		local w = bar.w * 0.3
		local x = bar.x + (bar.w + w) * t - w
		local x0, x1 = math.max(bar.x, x), math.min(bar.x + bar.w, x + w)
		if x1 > x0 then rect({ x = x0, y = bar.y, w = x1 - x0, h = bar.h }, c, 5) end
	end
end

-- pressed, st = Gui_Button(id, r [, label [, {sub, image, align, size, disabled, nav, draw, color, color_hi}]])
function Gui_Button(id, r, label, o)
	r, o = R(r), o or {}
	local st = interact(id, r, o)
	if st.pressed then Play_Sfx("click") end
	if not custom_draw(o, r, st) then
		local S = G.S
		local rad = o.radius or S.radius
		rect(r, fill_for(st, o), rad)
		local inner = Gui_Inset(r, S.pad * 0.75, 0)
		if o.image then
			local ir
			ir, inner = Gui_Cut(inner, "left", math.min(r.h - 12, inner.w * 0.4), 12)
			ir = Gui_Center(ir, ir.w, r.h - 12)
			if not draw_image(ir, o.image, { fit = "cover", radius = rad * 0.6 }) then initials_tile(ir, label, rad * 0.6) end
		end
		local size = o.size or S.size
		local tc = st.disabled and S.muted or S.text
		if o.sub and o.sub ~= "" then
			local top, bot = Gui_Split(inner, "v", 2)[1], Gui_Split(inner, "v", 2)[2]
			text_in(label, { x = top.x, y = top.y + top.h - size - 2, w = top.w, h = size }, size, tc, o.align)
			text_in(o.sub, { x = bot.x, y = bot.y + 2, w = bot.w, h = S.small }, S.small, S.muted, o.align)
		else
			text_in(label, inner, size, tc, o.align or "center")
		end
		focus_ring(r, st, rad)
	end
	return st.pressed, st
end

-- value, changed, st = Gui_Toggle(id, r, label, value [, opts])
function Gui_Toggle(id, r, label, value, o)
	r, o = R(r), o or {}
	local st = interact(id, r, o)
	local changed = false
	if st.pressed then
		value = not value
		changed = true
		Play_Sfx("click")
	end
	st.value = value
	if not custom_draw(o, r, st) then
		local S = G.S
		rect(r, fill_for(st, o), S.radius)
		local inner = Gui_Inset(r, S.pad, 0)
		local sw, rest = Gui_Cut(inner, "right", 56, 12)
		text_in(label, rest, o.size or S.size, S.text, "left")
		local track = Gui_Center(sw, 56, 30)
		rect(track, value and S.accent or alpha(S.text, 50), 15)
		local s = wstate(id)
		s.k = approach(s.k or (value and 1 or 0), value and 1 or 0, 18)
		Draw_Circle(track.x + 15 + s.k * 26, track.y + 15, 11, { 255, 255, 255, 255 })
		focus_ring(r, st)
	end
	return value, changed, st
end

-- value, changed, st = Gui_Slider(id, r, label, value, min, max [, step [, {format = function(v)}]])
-- Left / Right change it while focused; drag with the mouse.
function Gui_Slider(id, r, label, value, lo, hi, step, o)
	r, o = R(r), o or {}
	step = step or (hi - lo) / 20
	local st, s = interact(id, r, o)
	local old = value
	if st.focused and not G.editing then
		if G.inp.left then value = value - step use_dir() end
		if G.inp.right then value = value + step use_dir() end
	end
	local S = G.S
	local inner = Gui_Inset(r, S.pad, 0)
	local track = { x = inner.x, y = r.y + r.h - 18, w = inner.w, h = 6 }
	if G.free and not G.pad and active() and G.down and (s.drag or (G.click and inside(r, G.mx, G.my))) then
		s.drag = true
		value = lo + (hi - lo) * clamp((G.mx - track.x) / track.w, 0, 1)
	end
	if not G.down then s.drag = false end
	value = clamp(lo + math.floor((value - lo) / step + 0.5) * step, lo, hi)
	local changed = value ~= old
	if changed then Play_Sfx("click") end
	st.value = value
	if not custom_draw(o, r, st) then
		rect(r, fill_for(st, o), S.radius)
		local top = { x = inner.x, y = r.y, w = inner.w, h = r.h - 22 }
		local shown = o.format and o.format(value) or tostring(math.floor(value * 100 + 0.5) / 100)
		local lw, rw = Gui_Cut(top, "right", math.min(top.w * 0.4, Text_Width(shown, S.size) + 8), 8)
		text_in(label, rw, o.size or S.size, S.text, "left")
		text_in(shown, lw, S.size, S.accent, "right")
		rect(track, alpha(S.text, 40), 3)
		local f = (hi > lo) and (value - lo) / (hi - lo) or 0
		rect({ x = track.x, y = track.y, w = track.w * f, h = track.h }, S.accent, 3)
		Draw_Circle(track.x + track.w * f, track.y + 3, st.focused and 10 or 8, { 255, 255, 255, 255 })
		focus_ring(r, st)
	end
	return value, changed, st
end

-- sel, changed, st = Gui_Tabs(id, r, labels, sel [, {bumpers = true, size}])
-- LB / RB switch tabs from anywhere (bumpers = false: only when focused, with Left / Right).
function Gui_Tabs(id, r, labels, sel, o)
	r, o = R(r), o or {}
	local S = G.S
	local st, s = interact(id, r, o)
	local old = sel
	local n = #labels
	if active() and not G.editing then
		if o.bumpers ~= false then
			if G.inp.lb then sel = sel - 1 end
			if G.inp.rb then sel = sel + 1 end
		end
		if st.focused then
			if G.inp.left and sel > 1 then sel = sel - 1 use_dir() end
			if G.inp.right and sel < n then sel = sel + 1 use_dir() end
		end
	end
	local size = o.size or S.size
	-- layout: labels centred in r, evenly spaced
	local widths, total, gap = {}, 0, size * 1.6
	for i, l in ipairs(labels) do
		widths[i] = Text_Width(l, size) + size
		total = total + widths[i]
	end
	total = total + gap * (n - 1)
	local x = r.x + (r.w - total) * 0.5
	local cells = {}
	for i = 1, n do
		cells[i] = { x = x, y = r.y + (r.h - size * 1.9) * 0.5, w = widths[i], h = size * 1.9 }
		x = x + widths[i] + gap
		if G.click and not G.click_used and hover(cells[i]) then
			sel = i
			G.click_used = true
		end
	end
	sel = clamp(sel, 1, math.max(n, 1))
	local changed = sel ~= old
	if changed then Play_Sfx("click") end
	st.value, st.cells = sel, cells
	if not custom_draw(o, r, st) then
		local c = cells[sel]
		if c then
			s.lx = s.lx and approach(s.lx, c.x, 16) or c.x
			s.lw = s.lw and approach(s.lw, c.w, 16) or c.w
			local lens = { x = s.lx, y = c.y, w = s.lw, h = c.h }
			rect(lens, st.focused and S.accent or S.panel_hi, c.h * 0.5)
		end
		for i, l in ipairs(labels) do
			local on = i == sel
			local tc = on and (st.focused and S.on_accent or S.text) or S.muted
			text_in(l, cells[i], size, tc, "center")
		end
		if o.bumpers ~= false and n > 1 then
			Draw_Text("LB", cells[1].x - 14, r.y + (r.h - S.small) * 0.5, S.small, S.muted, "right")
			Draw_Text("RB", cells[n].x + cells[n].w + 14, r.y + (r.h - S.small) * 0.5, S.small, S.muted)
		end
	end
	return sel, changed, st
end

-- ---------------------------------------------------------------------------
-- text input (keyboard types directly; a pad gets an on-screen keyboard)

local OSK_ROWS = { "1234567890", "QWERTYUIOP", "ASDFGHJKL-", "ZXCVBNM'.&" }
local OSK_SPACE, OSK_DEL, OSK_DONE = 40, 41, 42

local function osk_nav(sel, dx, dy)
	local row, c
	if sel < 40 then row, c = sel // 10, sel % 10
	else row, c = 4, ({ 1, 5, 8 })[sel - 39] end
	if dy ~= 0 then row = clamp(row + dy, 0, 4) end
	if dx ~= 0 then
		if row == 4 then
			local k = sel >= 40 and clamp(sel - 40 + dx, 0, 2) or 0
			return 40 + k
		end
		c = (c + dx) % 10
	end
	if row == 4 then return c < 4 and OSK_SPACE or (c < 7 and OSK_DEL or OSK_DONE) end
	return row * 10 + c
end

local function backspace(s)
	if s == "" then return s end
	local at = utf8.offset(s, -1)
	return at and s:sub(1, at - 1) or s:sub(1, -2)
end

local function draw_osk(bar)
	local S = G.S
	local KEY, GAP = 54, 8
	local kw = 10 * KEY + 9 * GAP
	local r = { x = bar.x + (bar.w - kw - 40) * 0.5, y = bar.y + bar.h + 12, w = kw + 40, h = 5 * KEY + 4 * GAP + 40 }
	if r.y + r.h > G.h - 8 then r.y = bar.y - r.h - 12 end
	r.x = clamp(r.x, 8, G.w - r.w - 8)
	rect({ x = r.x, y = r.y + 8, w = r.w, h = r.h }, { 0, 0, 0, 90 }, S.radius)
	rect(r, S.popup, S.radius)
	local function key(kr, label, hot)
		rect(kr, hot and S.accent or alpha(S.text, 22), 12)
		text_in(label, kr, 20, hot and S.on_accent or S.text, "center")
	end
	for ri, row in ipairs(OSK_ROWS) do
		for i = 1, #row do
			local kr = { x = r.x + 20 + (i - 1) * (KEY + GAP), y = r.y + 20 + (ri - 1) * (KEY + GAP), w = KEY, h = KEY }
			key(kr, row:sub(i, i), G.osk_sel == (ri - 1) * 10 + (i - 1))
		end
	end
	local y, x = r.y + 20 + 4 * (KEY + GAP), r.x + 20
	local spans, labels = { 4, 3, 3 }, { "Space", "Delete", "Done" }
	for i, span in ipairs(spans) do
		local w = span * (KEY + GAP) - GAP
		key({ x = x, y = y, w = w, h = KEY }, labels[i], G.osk_sel == 39 + i)
		x = x + w + GAP
	end
end

-- text, changed, submitted, st = Gui_TextInput(id, r, text [, placeholder [, opts]])
function Gui_TextInput(id, r, text, placeholder, o)
	r, o = R(r), o or {}
	text = text or ""
	local old = text
	local submitted = false
	local st = interact(id, r, o)
	local editing = G.editing == id
	if st.pressed and not editing then
		G.editing, G.edit_new = id, true
		G.osk = G.pad and not G.click_used
		if G.click_used then G.osk = false end
		G.osk_sel = 0
		editing = true
		Play_Sfx("click")
	elseif editing and not G.edit_new then
		if not G.osk then
			local typed, bs, enter, esc, paste = Text_Typed()
			text = text .. typed .. (paste or "")
			if bs then text = backspace(text) end
			if enter or esc or (G.click and not inside(r, G.mx, G.my)) then
				G.editing = nil
				submitted = true
				Play_Sfx("click")
			end
			if G.inp.a or G.inp.up or G.inp.down then -- a pad while typing: switch to the on-screen keyboard
				G.osk = true
			end
		else
			local typed, bs, enter, _, paste = Text_Typed()
			if typed ~= "" or bs or paste then
				G.osk = false
				text = text .. typed .. (paste or "")
				if bs then text = backspace(text) end
			end
			local inp = G.inp
			local dx = (inp.right and 1 or 0) - (inp.left and 1 or 0)
			local dy = (inp.down and 1 or 0) - (inp.up and 1 or 0)
			if dx ~= 0 or dy ~= 0 then
				G.osk_sel = osk_nav(G.osk_sel, dx, dy)
				Play_Sfx("click")
			end
			use_dir()
			if (inp.b and not bs) or enter or (inp.a and G.osk_sel == OSK_DONE) then -- (Backspace is B too)
				G.editing = nil
				submitted = true
				G.b_used = true
				G.a_used = true
				Play_Sfx("back")
			elseif inp.x or (inp.a and G.osk_sel == OSK_DEL) then
				text = backspace(text)
				G.a_used = true
				Play_Sfx("click")
			elseif inp.y or (inp.a and G.osk_sel == OSK_SPACE) then
				text = text .. " "
				G.a_used = true
				Play_Sfx("click")
			elseif inp.a then
				local ch = OSK_ROWS[G.osk_sel // 10 + 1]:sub(G.osk_sel % 10 + 1, G.osk_sel % 10 + 1)
				text = text .. ch:lower()
				G.a_used = true
				Play_Sfx("click")
			end
		end
	end
	editing = G.editing == id
	if editing and not G.osk then Text_Capture(true) end
	if editing and G.osk then G.osk_bar = r end
	st.editing = editing
	if not custom_draw(o, r, st) then
		local S = G.S
		local rad = o.radius or math.min(S.radius, r.h * 0.5)
		rect(r, editing and S.panel_hi or fill_for(st, o), rad)
		local inner = Gui_Inset(r, S.pad, 0)
		local size = o.size or S.size
		local tx = inner.x
		if text == "" then
			text_in(placeholder or "", inner, size, S.muted, "left")
		else
			local shown = text
			while #shown > 0 and Text_Width(shown, size) > inner.w - 8 do
				local at = utf8.offset(shown, 2) or 2
				shown = shown:sub(at)
			end
			text_in(shown, inner, size, S.text, "left")
			tx = inner.x + Text_Width(shown, size)
		end
		if editing and math.floor(Time() * 2) % 2 == 0 then
			rect({ x = tx + 2, y = r.y + r.h * 0.25, w = 2, h = r.h * 0.5 }, S.accent)
		end
		if editing then outline(r, S.accent, S.outline > 0 and S.outline or 2, rad) else focus_ring(r, st, rad) end
	end
	return text, text ~= old, submitted, st
end

-- ---------------------------------------------------------------------------
-- scrolling, lists and grids

-- local content = Gui_Scroll(id, r) ... Gui_Scroll_End([content_height])
-- Lay widgets out from content (it starts at r's top, moved up by the scroll); the area follows
-- the focused widget and scrolls with the wheel.
function Gui_Scroll(id, r)
	r = R(r)
	local s = wstate(id)
	s.scroll, s.target = s.scroll or 0, s.target or 0
	local sc = { id = id, r = r, s = s, bottom = r.y }
	G.scrolls[#G.scrolls + 1] = sc
	Draw_Clip(r.x, r.y, r.w, r.h)
	G.clips[#G.clips + 1] = r
	return { x = r.x, y = r.y - s.scroll, w = r.w, h = math.huge }
end

function Gui_Scroll_End(content_h)
	local sc = table.remove(G.scrolls)
	if not sc then return end
	table.remove(G.clips)
	Draw_Unclip()
	local r, s = sc.r, sc.s
	local content = content_h or (sc.bottom + s.scroll - r.y)
	local max_scroll = math.max(0, content - r.h)
	if hover(r) and G.wheel ~= 0 then s.target = s.target - G.wheel * 80 end
	local fn = G.by_id[G.focus]
	if fn and fn.scroll == sc and not (G.free and not G.pad and G.wheel ~= 0) then
		local fr = fn.nav_rect or fn
		local top = fr.y + s.scroll - r.y
		if top < s.target + 8 then s.target = top - 8 end
		if top + fr.h > s.target + r.h - 8 then s.target = top + fr.h - r.h + 8 end
	end
	s.target = clamp(s.target, 0, max_scroll)
	s.scroll = approach(s.scroll, s.target, 14)
	if max_scroll > 0 then
		local S = G.S
		local th = math.max(30, r.h * r.h / content)
		local ty = r.y + (r.h - th) * (s.scroll / max_scroll)
		rect({ x = r.x + r.w - 4, y = ty, w = 3, h = th }, alpha(S.text, 60), 2)
	end
end

-- the default look of a list row: row_fn returned a string or {text, sub, count, checked}
local function draw_row(r, res, st)
	local S = G.S
	if type(res) == "string" then res = { text = res } end
	if st.selected and (st.focused or st.hovered) then
		rect(r, S.panel_hi, S.radius * 0.7)
	elseif st.selected then
		rect(r, alpha(S.text, 18), S.radius * 0.7)
	elseif st.hovered then
		rect(r, alpha(S.text, 12), S.radius * 0.7)
	end
	local inner = Gui_Inset(r, S.pad * 0.8, 0)
	if res.checked ~= nil then
		local box
		box, inner = Gui_Cut(inner, "left", 22, 12)
		box = Gui_Center(box, 22, 22)
		if res.checked then rect(box, S.accent, 6) else outline(box, S.muted, 2, 6) end
	end
	if res.count then
		local cr
		cr, inner = Gui_Cut(inner, "right", Text_Width(tostring(res.count), S.small) + 8, 8)
		text_in(tostring(res.count), cr, S.small, S.muted, "right")
	end
	if res.sub and res.sub ~= "" then
		local a = { x = inner.x, y = r.y + r.h * 0.5 - S.size + 2, w = inner.w, h = S.size }
		local b = { x = inner.x, y = r.y + r.h * 0.5 + 4, w = inner.w, h = S.small }
		text_in(res.text, a, S.size, S.text, "left")
		text_in(res.sub, b, S.small, S.muted, "left")
	else
		text_in(res.text, inner, S.size, res.color or S.text, "left")
	end
	if st.selected and st.focused and S.outline > 0 then outline(r, S.accent, S.outline, S.radius * 0.7) end
end

-- the default look of a grid tile: tile_fn returned {title, sub, image, fit, badge, count, progress}
local function draw_tile(r, t, st)
	local S = G.S
	local lift = (st.selected and st.focused) and 6 * st.t or 0
	local box = { x = r.x, y = r.y - lift, w = r.w, h = r.h }
	local hi = st.selected and (st.focused or st.hovered)
	rect(box, hi and S.panel_hi or S.panel, S.radius)
	local text_h = (t.sub and t.sub ~= "") and 52 or 34
	local art = { x = box.x + 7, y = box.y + 7, w = box.w - 14, h = box.h - 14 - text_h }
	if not (t.image and draw_image(art, t.image, { fit = t.fit or "cover", radius = S.radius - 5 })) then
		initials_tile(art, t.title, S.radius - 5)
	end
	if t.badge and t.badge ~= "" then
		local bw = math.min(Text_Width(t.badge, 13) + 16, art.w - 16)
		local pill = { x = art.x + art.w - bw - 8, y = art.y + 8, w = bw, h = 24 }
		rect(pill, alpha(S.accent, 235), 12)
		text_in(t.badge, Gui_Inset(pill, 8, 0), 13, S.on_accent, "center")
	end
	if t.count and t.count ~= "" then -- a small number bubble, top left
		local s = tostring(t.count)
		local bw = math.max(28, Text_Width(s, 13) + 14)
		local bub = { x = art.x + 8, y = art.y + 8, w = bw, h = 28 }
		rect(bub, { 0, 0, 0, 185 }, 14)
		text_in(s, bub, 13, S.text, "center")
	end
	if t.progress then
		Gui_Progress({ x = art.x + 10, y = art.y + art.h - 22, w = art.w - 20, h = 10 }, t.progress)
	end
	local ty = art.y + art.h + 8
	text_in(t.title, { x = box.x + 12, y = ty, w = box.w - 24, h = 20 }, 17, S.text, "left")
	if t.sub and t.sub ~= "" then
		text_in(t.sub, { x = box.x + 12, y = ty + 24, w = box.w - 24, h = 16 }, 14, S.muted, "left")
	end
	if st.selected and st.focused and S.outline > 0 then outline(box, S.accent, S.outline + 0.5, S.radius) end
end

-- shared by lists and grids: picks, keyboard / pad moves, wheel, follow, drawing of visible items
local function virtual(id, r, count, cols, cell_w, cell_h, gap, item_fn, drawer, o)
	o = o or {}
	local st, s = interact(id, r, { nav = o.nav, no_press = true })
	st.pressed = false
	s.sel = clamp(s.sel or 1, 1, math.max(count, 1))
	if o.sel and o.sel ~= s.last_set then
		s.sel = clamp(o.sel, 1, math.max(count, 1))
		s.follow = true
	end
	s.last_set = o.sel
	s.scroll, s.target = s.scroll or 0, s.target or 0
	local rows = math.max(1, math.ceil(count / cols))
	local row_step = cell_h + gap
	local picked = nil
	local f = st.focused and not G.editing
	if f and count > 0 then
		local sel = s.sel
		local row, c = (sel - 1) // cols, (sel - 1) % cols
		if G.inp.up and row > 0 then sel = sel - cols use_dir() end
		if G.inp.down and row < rows - 1 then sel = math.min(count, sel + cols) use_dir() end
		if cols > 1 then
			if G.inp.left and c > 0 then sel = sel - 1 use_dir() end
			if G.inp.right and c < cols - 1 and sel < count then sel = sel + 1 use_dir() end
		end
		if sel ~= s.sel then
			s.sel = sel
			s.follow = true
			Play_Sfx("click")
		end
		if G.inp.a and not G.a_used then
			G.a_used = true
			picked = s.sel
			Play_Sfx("click")
		end
	end
	-- wheel
	local content = rows * row_step - gap
	local max_scroll = math.max(0, content - r.h)
	if hover(r) and G.wheel ~= 0 then
		s.target = s.target - G.wheel * row_step
		s.follow = false
	end
	if s.follow then
		local y = ((s.sel - 1) // cols) * row_step
		if y < s.target then s.target = y end
		if y + cell_h > s.target + r.h then s.target = y + cell_h - r.h end
	end
	s.target = clamp(s.target, 0, max_scroll)
	s.scroll = approach(s.scroll, s.target, 14)
	-- draw visible items
	Draw_Clip(r.x - 12, r.y - 10, r.w + 24, r.h + 20)
	G.clips[#G.clips + 1] = r
	local first = math.max(0, math.floor(s.scroll / row_step))
	local last = math.min(rows - 1, math.floor((s.scroll + r.h) / row_step))
	for row = first, last do
		for c = 0, cols - 1 do
			local i = row * cols + c + 1
			if i > count then break end
			local ir = { x = r.x + c * (cell_w + gap), y = r.y + row * row_step - s.scroll, w = cell_w, h = cell_h }
			local h = hover(ir)
			if h and G.click and not G.click_used then
				G.click_used = true
				G.focus = id
				s.sel = i
				picked = i
				Play_Sfx("click")
			end
			if h and G.hover_id ~= id .. "#" .. i then
				G.hover_id = id .. "#" .. i
				Play_Sfx("over")
			end
			local ist = { index = i, selected = i == s.sel, focused = st.focused or G.focus == id, hovered = h, t = st.t }
			local res = item_fn(i, ir, ist)
			if res ~= nil then drawer(ir, res, ist) end
		end
	end
	table.remove(G.clips)
	Draw_Unclip()
	if max_scroll > 0 and o.scrollbar ~= false then
		local S = G.S
		local th = math.max(30, r.h * r.h / content)
		local ty = r.y + (r.h - th) * (s.scroll / max_scroll)
		rect({ x = r.x + r.w + 4, y = ty, w = 3, h = th }, alpha(S.text, 60), 2)
	end
	-- spatial navigation leaves from the selected item
	local sr = ((s.sel - 1) // cols) * row_step - s.scroll
	st.node.nav_rect = { x = r.x + ((s.sel - 1) % cols) * (cell_w + gap), y = clamp(r.y + sr, r.y, r.y + r.h - cell_h), w = cell_w, h = cell_h }
	st.sel = s.sel
	return picked, s.sel, st
end

-- picked, sel, st = Gui_List(id, r, count, row_h, row_fn [, {gap, sel, nav}])
-- row_fn(i, rect, st) draws row i itself (return nothing) or returns a string /
-- {text, sub, count, checked, color} for the default look. st = {index, selected, focused, hovered}.
function Gui_List(id, r, count, row_h, row_fn, o)
	r, o = R(r), o or {}
	return virtual(id, r, count, 1, r.w, row_h, o.gap or 4, row_fn, draw_row, o)
end

-- picked, sel, st = Gui_Grid(id, r, count, {cols = 4, aspect = 0.75 | cell_h, gap, sel, nav}, tile_fn)
-- tile_fn(i, rect, st) draws tile i itself or returns {title, sub, image, fit, badge, count, progress}.
function Gui_Grid(id, r, count, o, tile_fn)
	r, o = R(r), o or {}
	local cols = math.max(1, o.cols or 4)
	local gap = o.gap or 18
	local cw = (r.w - gap * (cols - 1)) / cols
	local ch = o.cell_h or cw / (o.aspect or 0.75)
	return virtual(id, r, count, cols, cw, ch, gap, tile_fn, draw_tile, o)
end

-- ---------------------------------------------------------------------------
-- popups and menus

function Gui_Is_Open(id)
	for _, p in ipairs(G.popups) do if p == id then return true end end
	return false
end

-- opens a popup (it takes focus and input until closed); it must be drawn with Gui_Popup every frame
function Gui_Open(id)
	if Gui_Is_Open(id) then return end
	G.popups[#G.popups + 1] = id
	G.popup_prev[id] = G.focus
	G.popup_opened[id] = G.frame
	G.focus = nil
	G.focus_rect = nil -- the popup's first widget gets the focus
	Play_Sfx("click")
end

function Gui_Close(id)
	for i, p in ipairs(G.popups) do
		if p == id then
			table.remove(G.popups, i)
			G.focus = G.popup_prev[id]
			G.popup_prev[id] = nil
			return
		end
	end
end

-- if Gui_Popup(id, r [, {title, close_outside = true, dim = true}]) then ...widgets... Gui_Popup_End() end
-- -> open, content rect. Draw popups after everything they cover. B / a click outside closes it.
function Gui_Popup(id, r, o)
	local idx = nil
	for i, p in ipairs(G.popups) do if p == id then idx = i end end
	if not idx then return false end
	r, o = R(r), o or {}
	local S = G.S
	G.popup_seen[id] = true
	G.popup_rect[id] = r
	G.layer_stack[#G.layer_stack + 1] = G.layer
	G.layer = idx
	if o.dim ~= false then rect({ x = 0, y = 0, w = G.w, h = G.h }, S.dim) end
	rect({ x = r.x, y = r.y + 10, w = r.w, h = r.h }, { 0, 0, 0, 90 }, S.radius + 4)
	rect(r, o.color or S.popup, S.radius + 4)
	local content = Gui_Inset(r, S.pad + 4)
	if o.title then
		local tr
		tr, content = Gui_Cut(content, "top", S.size + 12, 10)
		text_in(o.title, tr, S.size + 4, S.text, "left")
	end
	if o.close_outside ~= false and G.click and not G.click_used and active() and not inside(r, G.mx, G.my)
		and G.popup_opened[id] ~= G.frame then
		G.click_used = true
		G.close_req = id
	end
	return true, content
end

function Gui_Popup_End()
	G.layer = table.remove(G.layer_stack) or 0
end

-- picked = Gui_Menu(id, items [, {title, width, row_h}]) a ready-made popup list (open it with
-- Gui_Open(id)); items are strings or {text, sub, ...}; picking one closes it and returns its index.
function Gui_Menu(id, items, o)
	o = o or {}
	if not Gui_Is_Open(id) then return nil end
	local S = G.S
	local row_h = o.row_h or (S.size + 30)
	local w = o.width or 560
	local h = math.min(#items * (row_h + 4) + (o.title and (S.size + 22) or 0) + 2 * (S.pad + 4), G.h * 0.8)
	local open, content = Gui_Popup(id, Gui_Center(Gui_Screen(), w, h), { title = o.title })
	if not open then return nil end
	local picked = Gui_List(id .. "/list", content, #items, row_h, function(i) return items[i] end)
	Gui_Popup_End()
	if picked then Gui_Close(id) end
	return picked
end

-- ---------------------------------------------------------------------------
-- spatial navigation

local function spatial(cur, dir, top)
	local f = cur.nav_rect or cur
	local fcx, fcy = f.x + f.w * 0.5, f.y + f.h * 0.5
	local g = cur.group and G.groups[cur.group]
	local trap = g and g.trap
	local trapped = trap == "all" or (trap == "x" and (dir == "left" or dir == "right")) or (trap == "y" and (dir == "up" or dir == "down"))
	local best, best_score = nil, math.huge
	for _, n in ipairs(G.nodes) do
		if n ~= cur and n.layer == top and (not trapped or n.group == cur.group) then
			local main, side, overlap
			local ncx, ncy = n.x + n.w * 0.5, n.y + n.h * 0.5
			if dir == "right" and ncx > fcx + 1 then
				main = n.x - (f.x + f.w)
				overlap = n.y < f.y + f.h and n.y + n.h > f.y
				side = math.abs(ncy - fcy)
			elseif dir == "left" and ncx < fcx - 1 then
				main = f.x - (n.x + n.w)
				overlap = n.y < f.y + f.h and n.y + n.h > f.y
				side = math.abs(ncy - fcy)
			elseif dir == "down" and ncy > fcy + 1 then
				main = n.y - (f.y + f.h)
				overlap = n.x < f.x + f.w and n.x + n.w > f.x
				side = math.abs(ncx - fcx)
			elseif dir == "up" and ncy < fcy - 1 then
				main = f.y - (n.y + n.h)
				overlap = n.x < f.x + f.w and n.x + n.w > f.x
				side = math.abs(ncx - fcx)
			end
			if main then
				local score = math.max(main, 0) + (overlap and side * 0.2 or side * 2 + 300)
				if score < best_score then best, best_score = n, score end
			end
		end
	end
	return best
end

-- ---------------------------------------------------------------------------
-- frame hooks (called by Saber around the channel's frame())

function __gui_begin(dt, w, h)
	G.frame = G.frame + 1
	G.dt, G.w, G.h = dt or 0, w or 0, h or 0
	G.nodes, G.by_id = {}, {}
	G.inp = Input()
	G.pad = G.inp.pad
	G.mx, G.my, G.click, G.down, G.free = Mouse()
	G.wheel = Mouse_Wheel()
	G.dir_used, G.a_used, G.b_used, G.click_used = false, false, false, false
	G.layer, G.layer_stack = 0, {}
	G.popup_seen = {}
	G.group_stack, G.scrolls, G.clips = {}, {}, {}
	G.osk_bar = nil
	G.hints = nil
	G.close_req = nil
	Gui_Style()
end

function __gui_end()
	local top = #G.popups
	-- popups that weren't drawn this frame (and weren't just opened) close
	for i = #G.popups, 1, -1 do
		local id = G.popups[i]
		if not G.popup_seen[id] and G.popup_opened[id] ~= G.frame then Gui_Close(id) end
	end
	if G.close_req then
		Gui_Close(G.close_req)
		Play_Sfx("back")
	end
	-- B closes the top popup
	if G.inp.b and not G.b_used and not G.editing and #G.popups > 0 then
		Gui_Close(G.popups[#G.popups])
		Play_Sfx("back")
	end
	top = #G.popups
	-- a text field that disappeared stops editing
	if G.editing and not G.by_id[G.editing] then G.editing = nil end
	if G.osk_bar and G.editing then draw_osk(G.osk_bar) end
	G.edit_new = false

	-- focus: keep it, move it, or find a new one
	local cur = G.by_id[G.focus]
	if cur and cur.layer ~= top then cur = nil end
	if not cur then
		local best, bd = nil, math.huge
		local fr = G.focus_rect
		for _, n in ipairs(G.nodes) do
			if n.layer == top then
				local d = 0
				if fr then d = math.abs(n.x + n.w * 0.5 - fr.x - fr.w * 0.5) + math.abs(n.y + n.h * 0.5 - fr.y - fr.h * 0.5) end
				if not best or d < bd then best, bd = n, d end
				if not fr then break end
			end
		end
		if best then
			G.focus = best.id
			cur = best
		end
	elseif not G.dir_used and not G.editing then
		local inp = G.inp
		local dir = (inp.left and "left") or (inp.right and "right") or (inp.up and "up") or (inp.down and "down")
		if dir then
			local target = cur.nav and cur.nav[dir] and G.by_id[cur.nav[dir]] or spatial(cur, dir, top)
			if target and target.group and target.group ~= cur.group then
				local g = G.groups[target.group]
				local last = g and g.remember and g.last and G.by_id[g.last]
				if last and last.layer == top then target = last end
			end
			if target then
				G.focus = target.id
				cur = target
				Play_Sfx("click")
			end
		end
	end
	if cur then
		G.focus_rect = { x = cur.x, y = cur.y, w = cur.w, h = cur.h }
		if cur.group and G.groups[cur.group] then G.groups[cur.group].last = cur.id end
	end

	-- hints
	if G.editing and G.osk then
		Set_Hints({ { "A", "Type" }, { "X", "Delete" }, { "Y", "Space" }, { "B", "Done" } })
	elseif G.editing then
		Set_Hints({ { "Enter", "Done" } })
	elseif G.hints then
		Set_Hints(G.hints)
	end

	-- forget widgets not seen for a while
	if G.frame % 300 == 0 then
		for id, s in pairs(G.state) do
			if G.frame - (s.seen or 0) > 600 then G.state[id] = nil end
		end
	end
end
