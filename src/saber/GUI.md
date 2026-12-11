# Saber Gui: widgets for channels

Every channel can build its own interface with `Gui_*` calls inside `frame()`. You place widgets with
rectangles, Saber handles focus, pad / keyboard / mouse input, scrolling, typing and sounds, and you
either use the default look, restyle it, or draw each widget yourself.

The ready-made page (`UI_Open` + `UI_*`) is still there: use it when a standard Saber page is enough,
`Gui_*` when the channel wants its own layout and look. Don't mix both on one screen.

The library is `src/gui.lua`, embedded in Saber.exe and loaded into every channel before
`channel.lua`. Saber calls its hooks around each `frame()`, so there is nothing to set up.

## A complete example

```lua
local tab, sel_letter, query = 1, 1, ""
local LETTERS = { "#", "A", "B", "C" }

return {
	on_start = function()
		Gui_Style({ accent = "#ff3040", panel = { 20, 10, 40, 230 }, radius = 10 })
	end,

	frame = function(dt, w, h)
		local screen = Gui_Inset(Gui_Screen(), 48, 32)
		local head, body = Gui_Cut(screen, "top", 64, 20)
		tab = Gui_Tabs("tabs", head, { "PLAY", "BROWSE" }, tab)

		local side, main = Gui_Cut(body, "left", 260, 24)
		Gui_Panel(side)
		Gui_Group("letters", { trap = "y" })          -- Up/Down stay in the sidebar
		local picked = Gui_List("letters", Gui_Inset(side, 10), #LETTERS, 48, function(i)
			return { text = LETTERS[i], checked = i == sel_letter }
		end)
		if picked then sel_letter = picked end
		Gui_Group_End()

		local bar, grid = Gui_Cut(main, "top", 56, 16)
		query = Gui_TextInput("search", bar, query, "Search")
		local game = Gui_Grid("games", grid, #shown, { cols = 5, aspect = 0.75 }, function(i)
			return { title = shown[i].title, sub = shown[i].region, image = shown[i].box }
		end)
		if game then Gui_Open("details") end

		-- popups last, so they draw on top
		local open, content = Gui_Popup("details", Gui_Center(Gui_Screen(), 700, 420), { title = "Details" })
		if open then
			if Gui_Button("play", Gui_Cut(content, "bottom", 56), "Play") then play() end
			Gui_Popup_End()
		end

		if Gui_Back() then Channel_Close() end           -- B with nothing open
		Gui_Hints({ { "A", "Select" }, { "B", "Close" } })
	end,
}
```

## Rectangles and layout

A rect is `{x, y, w, h}` (named fields; `{x, y, w, h}` arrays are accepted too). Widgets take a rect;
the layout helpers make rects. Nothing is laid out automatically, so screens can look like anything.

| Call | Result |
|---|---|
| `Gui_Screen()` | the whole window |
| `Gui_Inset(r, all)` / `(r, x, y)` / `(r, l, t, r, b)` | r shrunk by margins |
| `piece, rest = Gui_Cut(r, "left"\|"right"\|"top"\|"bottom", size [, gap])` | cut a strip off r; `size < 1` = fraction |
| `Gui_Split(r, "h"\|"v", n \| {weights}, gap)` | list of rects side by side (`h`) or stacked (`v`) |
| `Gui_Center(r, w, h)` | a w x h rect centred in r |
| `col = Gui_Column(r, gap)` | `col:next(h)` gives the next rect down, `col:skip(h)`, `col:rest()` |
| `row = Gui_Row(r, gap)` | the same, left to right |

## Focus and navigation

* Every interactive widget has an `id` (a string, unique on screen). Focus moves **spatially**: a
  direction goes to the nearest widget that way, so any layout is navigable with a pad.
* Lists and grids move their own selection first and only hand focus on at their edges.
* `Gui_Group(id, {trap = "all"|"x"|"y", remember = true})` ... `Gui_Group_End()`:
  `trap` keeps directions on that axis inside the group; `remember` (default on) brings focus back
  to the group's last widget when you return to it.
* `opts.nav = {left = "id", right = ..., up = ..., down = ...}` on a widget overrides a move.
* `Gui_Focus(id)` sets the focus, `Gui_Focused()` returns it.
* `Gui_Back()` is true once when B / Esc was pressed and no popup or text field took it.
* `Gui_Hints({{"A", "Select"}, {"B", "Back"}})` shows button hints in the footer.
* The mouse works on everything: hover highlights, click focuses and presses, the wheel scrolls.

## Widgets

Every widget returns its result plus a state table `st`: `focused`, `hovered`, `pressed`, `t`
(focus animation 0..1), `disabled`.

| Call | Returns |
|---|---|
| `Gui_Panel(r [, {color, radius, outline, shadow}])` | |
| `Gui_Label(r, text [, {size, color, align, wrap, valign}])` | height used |
| `Gui_Image(r, path [, {fit = "cover"\|"contain"\|"stretch", radius, alpha}])` | drawn (`.glsl` = shader) |
| `Gui_Progress(r, frac [, label [, {color}]])` | (`frac < 0` = animated, unknown) |
| `Gui_Button(id, r [, label [, {sub, image, align, size, disabled, nav}]])` | `pressed, st` |
| `Gui_Toggle(id, r, label, value)` | `value, changed, st` |
| `Gui_Slider(id, r, label, value, min, max [, step [, {format}]])` | `value, changed, st` |
| `Gui_Tabs(id, r, labels, sel [, {bumpers = true}])` | `sel, changed, st` (LB / RB from anywhere) |
| `Gui_TextInput(id, r, text [, placeholder])` | `text, changed, submitted, st` |
| `Gui_List(id, r, count, row_h, row_fn [, {gap, sel}])` | `picked, sel, st` |
| `Gui_Grid(id, r, count, {cols, aspect \| cell_h, gap, sel}, tile_fn)` | `picked, sel, st` |
| `Gui_Select(id, i)` | move a list's / grid's selection to item i |
| `content = Gui_Scroll(id, r)` ... `Gui_Scroll_End([content_h])` | a scrolling area that follows focus |

**Text input:** A / click starts typing. With a keyboard you type directly (Enter or Esc ends). With
a pad an on-screen keyboard opens (A types, X deletes, Y space, B done).

**Lists and grids** are virtual: `row_fn(i, rect, st)` / `tile_fn(i, rect, st)` is only called for
the visible items. Return a string or `{text, sub, count, checked, color}` (row) /
`{title, sub, image, fit, badge, count, progress}` (tile; `count` = a small number bubble top left) for the default look, or draw the item yourself
and return nothing. `st` = `{index, selected, focused, hovered, t}`. `opts.sel` jumps to an item when
it changes.

## Popups and menus

* `Gui_Open(id)` / `Gui_Close(id)` / `Gui_Is_Open(id)`.
* `local open, content = Gui_Popup(id, r [, {title, close_outside = true, dim = true}])`: when open,
  draw its widgets into `content`, then call `Gui_Popup_End()`. While open it has the focus and
  everything below it gets no input. B or a click outside closes it (`Gui_Back()` inside it lets
  you handle B yourself). Draw popups after what they cover. A popup that isn't drawn closes.
* `picked = Gui_Menu(id, items [, {title, width, row_h}])` is a ready-made popup list (open it with
  `Gui_Open(id)`); picking an item closes it and returns its index.

## Looks

**Restyle the default look** with `Gui_Style({...})` (kept until changed; `Gui_Style(false)` resets,
`Gui_Style()` returns the current table). Keys: `accent`, `text`, `muted`, `warn`, `panel`,
`panel_hi`, `popup`, `dim`, `on_accent` (colours: `"#rrggbb[aa]"`, `{r, g, b, a}` or a theme name
like `"accent"`), `radius`, `size`, `small`, `pad`, `outline` (focus outline width, 0 = none).

**Draw it yourself:** pass `draw = false` and draw with `st`, or `draw = function(r, st) ... end`:

```lua
local pressed, st = Gui_Button("play", r, nil, { draw = false })
Draw_Rect(r.x, r.y - st.t * 4, r.w, r.h, st.focused and MAROON or NAVY, 8)
Draw_Text("PLAY", r.x + r.w / 2, r.y + 14, 24, "white", "center")
```

Helpers: `Gui_Mix(a, b, t)`, `Gui_Alpha(c, a)`, `Gui_Color(c)` (any colour form to `{r, g, b, a}`),
`Gui_Input()` (this frame's input table).

## Channel API additions used by the Gui

These are plain channel functions, also usable directly: `Draw_Clip(x, y, w, h)` / `Draw_Unclip()`,
`Draw_Text_Fit(text, x, y, max_w [, size [, color]])`, `Text_Wrap(text, size, width)`,
`Text_Typed()`, `Text_Capture(on)`, `Mouse_Wheel()`, `Set_Hints(list)`, `Theme_Color(c)`; `Input()`
has `pad`, `Mouse()` returns a 5th value `free` (nothing of Saber's is over the channel).
