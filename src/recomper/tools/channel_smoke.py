"""Smoke test for channels/SaberRecomper/channel.lua without Saber: Lua 5.4 (pip package `lupa`; run python
without -I, it lives in the user site) with the Saber API stubbed. Runs on_start + frames for: idle, a game picked,
a recomp picked (popup open), and prints the images the channel asked for.

    python src/recomper/tools/channel_smoke.py <APP>/channels/SaberRecomper <APP> channels/SaberRecomper/channel.lua
"""
import os, sys
import lupa.lua54 as m

ch_dir, saber_dir, src_path = sys.argv[1], sys.argv[2], sys.argv[3]
L = m.LuaRuntime()
L.execute(r'''
local CH, SD = ...
CHANNEL_DIR, SABER_DIR = CH, SD
local R = { x = 0, y = 0, w = 1280, h = 720 }
local function col() return { next = function() return R end, skip = function() end, rest = function() return R end, used = function() return 0 end } end
local stub = {
  List_Dirs = function(d)
    local p = io.popen('dir /b /ad "' .. d .. '" 2>nul'); local t = {}
    for l in p:lines() do t[#t + 1] = l end; p:close(); return #t > 0 and t or nil end,
  List_Dir = function() return nil end,
  Time = function() return 1 end,
  Gui_Screen = function() return R end, Gui_Inset = function() return R end,
  Gui_Cut = function() return R, R end, Gui_Center = function() return R end,
  Gui_Column = col, Gui_Row = col, Gui_Split = function() return { R, R, R } end,
  Gui_Grid = function() return GRID_PICK, 1 end, Gui_List = function(id, r, n, h, fn) for i = 1, n do fn(i, R, { selected = i == 1, focused = true, hovered = false, t = 1 }) end return LIST_PICK end,
  Gui_Popup = function(id) return POPUP_OPEN == id, R end,
  Gui_Scroll = function() return R end, Text_Wrap = function() return { "" } end,
  Gui_TextInput = function(_, _, q) return q, false end, Gui_Tabs = function(_, _, _, p) return p, false end,
  Text_Width = function() return 10 end,
}
saber = { log = print }
os.execute = function(c) EXEC = c end
setmetatable(_G, { __index = function(_, k) if stub[k] then return stub[k] end
  if type(k) == "string" and (k:match("^Gui_") or k:match("^Draw_") or k:match("^Play_") or k == "Rescan_Library" or k == "Channel_Close") then return function() end end end })
''', ch_dir, saber_dir)
src = open(src_path, encoding='utf-8').read()
ch = L.execute('local f, e = load(...) assert(f, e) return f()', src)
L.execute('IMGS = {}; rawset(_G, "Gui_Image", function(_, p) IMGS[#IMGS+1] = p; return true end)')
ch.on_start()
ch.frame(0.016, 1280, 720)
L.execute('GRID_PICK = 1')
ch.frame(0.016, 1280, 720)
L.execute('GRID_PICK = nil; LIST_PICK = 1; POPUP_OPEN = "recomp"')
ch.frame(0.016, 1280, 720)
L.execute('LIST_PICK = nil; POPUP_OPEN = "recomp"')
ch.frame(0.016, 1280, 720)
print("frames OK")
print(sorted(set(L.execute("return table.concat(IMGS, '|')").split("|"))))
print("last os.execute:", L.eval('EXEC'))
