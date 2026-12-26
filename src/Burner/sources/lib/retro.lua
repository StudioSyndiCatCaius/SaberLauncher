-- Shared helpers for retro sources: libretro system names, ROM extension / folder guesses,
-- libretro thumbnail URLs and No-Intro / Redump title cleanup.
--   local retro = require("retro")

local M = {}

-- Burner platform id -> libretro database / thumbnail system name
M.systems = {
	nes = "Nintendo - Nintendo Entertainment System",
	snes = "Nintendo - Super Nintendo Entertainment System",
	n64 = "Nintendo - Nintendo 64",
	gb = "Nintendo - Game Boy",
	gbc = "Nintendo - Game Boy Color",
	gba = "Nintendo - Game Boy Advance",
	nds = "Nintendo - Nintendo DS",
	["3ds"] = "Nintendo - Nintendo 3DS",
	gc = "Nintendo - GameCube",
	wii = "Nintendo - Wii",
	md = "Sega - Mega Drive - Genesis",
	sms = "Sega - Master System - Mark III",
	gg = "Sega - Game Gear",
	pce = "NEC - PC Engine - TurboGrafx 16",
	a2600 = "Atari - 2600",
	ps1 = "Sony - PlayStation",
	ps2 = "Sony - PlayStation 2",
	psp = "Sony - PlayStation Portable",
	ps3 = "Sony - PlayStation 3",
	psvita = "Sony - PlayStation Vita",
	dc = "Sega - Dreamcast",
	xbox = "Microsoft - Xbox",
}

-- libretro system name (lower case) -> platform id; a few extra names map onto the same ids
M.platform_of_system = {}
for id, name in pairs(M.systems) do M.platform_of_system[name:lower()] = id end
for name, id in pairs({
	["Nintendo - Family Computer Disk System"] = "nes",
	["Nintendo - Satellaview"] = "snes",
	["Nintendo - Sufami Turbo"] = "snes",
	["Nintendo - Nintendo 64DD"] = "n64",
	["Nintendo - Nintendo DSi"] = "nds",
	["Sega - Mega-CD - Sega CD"] = "md",
	["Sega - 32X"] = "md",
	["Sega - PICO"] = "md",
	["NEC - PC Engine CD - TurboGrafx-CD"] = "pce",
	["NEC - PC Engine SuperGrafx"] = "pce",
	["Sony - PlayStation Portable (PSN)"] = "psp",
	["Sony - PlayStation 3 (PSN)"] = "ps3",
}) do M.platform_of_system[name:lower()] = id end

-- extensions that only one platform uses
M.ext_platform = {
	nes = "nes", fds = "nes", unf = "nes",
	sfc = "snes", smc = "snes", bs = "snes",
	n64 = "n64", z64 = "n64", v64 = "n64",
	gb = "gb", gbc = "gbc", gba = "gba",
	nds = "nds", ["3ds"] = "3ds", cia = "3ds", cci = "3ds", cxi = "3ds", ["3dsx"] = "3ds",
	gcm = "gc", gcz = "gc", wbfs = "wii", wad = "wii",
	nsp = "switch", xci = "switch",
	md = "md", gen = "md", smd = "md", ["32x"] = "md",
	sms = "sms", gg = "gg",
	pce = "pce", sgx = "pce",
	a26 = "a2600",
	cso = "psp",
	gdi = "dc", cdi = "dc",
}

-- every extension a ROM folder scan picks up (the ones above + disc images that need a folder hint)
M.rom_exts = {}
for e in pairs(M.ext_platform) do M.rom_exts[e] = true end
for _, e in ipairs({ "iso", "cue", "chd", "bin", "m3u", "pbp", "rvz", "img", "ecm", "zip", "7z", "xiso" }) do
	M.rom_exts[e] = true
end

-- folder names (lower case, spaces/dashes/underscores removed) -> platform id
M.folder_platform = {}
for id in pairs(M.systems) do M.folder_platform[id] = id end
M.folder_platform.switch = "switch"
for id, names in pairs({
	nes = { "famicom", "fc", "nintendo", "nintendoentertainmentsystem" },
	snes = { "sfc", "superfamicom", "supernintendo", "supernes" },
	n64 = { "nintendo64" },
	gb = { "gameboy" },
	gbc = { "gameboycolor" },
	gba = { "gameboyadvance" },
	nds = { "ds", "nintendods" },
	["3ds"] = { "n3ds", "nintendo3ds" },
	gc = { "gamecube", "ngc", "gcn" },
	wii = { "nintendowii" },
	switch = { "nx", "nintendoswitch" },
	md = { "genesis", "megadrive", "segagenesis", "segamegadrive" },
	sms = { "mastersystem", "segamastersystem" },
	gg = { "gamegear", "segagamegear" },
	pce = { "pcengine", "tg16", "turbografx", "turbografx16" },
	a2600 = { "atari2600", "2600", "atari" },
	ps1 = { "psx", "playstation", "playstation1", "psone" },
	ps2 = { "playstation2" },
	psp = { "playstationportable" },
	ps3 = { "playstation3" },
	psvita = { "vita", "playstationvita" },
	dc = { "dreamcast", "segadreamcast" },
	xbox = { "xbox", "originalxbox" },
}) do
	for _, n in ipairs(names) do M.folder_platform[n] = id end
end

local function squash(s)
	return (s:lower():gsub("[%s%-%_%.]", ""))
end

function M.ext(path)
	return (path:match("%.([^%.\\/]+)$") or ""):lower()
end

function M.basename(path)
	return path:match("([^\\/]+)$") or path
end

function M.stem(path)
	local b = M.basename(path)
	local s = b:match("^(.*)%.[^%.]+$") or b
	if M.ext(b) == "ecm" then s = s:match("^(.*)%.[^%.]+$") or s end -- "x.bin.ecm"
	return s
end

function M.dirname(path)
	return path:match("^(.*)[\\/][^\\/]*$") or ""
end

-- platform id from a folder name ("SNES", "Sega Genesis", "Nintendo - Game Boy"), or nil
function M.platform_from_folder(name)
	if not name or name == "" then return nil end
	local id = M.platform_of_system[name:lower()]
	if id then return id end
	return M.folder_platform[squash(name)]
end

-- platform id for a ROM path: the nearest parent folder that names a platform, else the extension
function M.platform_from_path(path)
	local dir = M.dirname(path)
	for _ = 1, 4 do
		if dir == "" then break end
		local id = M.platform_from_folder(M.basename(dir))
		if id then return id end
		dir = M.dirname(dir)
	end
	return M.ext_platform[M.ext(path)]
end

-- platform id for a libretro db / playlist name ("Sony - PlayStation.lpl" works too)
function M.platform_from_system(name)
	if not name or name == "" then return nil end
	name = name:gsub("%.lpl$", ""):gsub("%.rdb$", "")
	return M.platform_of_system[name:lower()] or M.platform_from_folder(name)
end

-- "Legend of Zelda, The - A Link to the Past (USA) (Rev 1) [!]" -> "The Legend of Zelda - A Link to the Past"
function M.clean_title(name)
	local t = M.disc_group(name):gsub("%b()", ""):gsub("%b[]", "")
	-- file names use "_" for ":"
	t = t:gsub("_ ", ": "):gsub("_", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
	-- "Title, The - Subtitle" / "Title, The"
	local head, art, rest = t:match("^(.-), (%a+)( %- .*)$")
	if not head then
		head, art = t:match("^(.-), (%a+)$")
		rest = ""
	end
	if head and (art == "The" or art == "A" or art == "An") then t = art .. " " .. head .. rest end
	return t
end

-- disc number from "(Disc 2)", "(Disk 2 of 3)", "(CD2)", "_Disc1_"; nil if none. The Burner's own is
-- name_disc in discs.odin.
function M.disc_number(name)
	local n = name:match("%f[%a][Dd][Ii][Ss][CcKk][ _%-]?(%d%d?)%f[%W]") or name:match("[%(%[][Cc][Dd][ _%-]?(%d%d?)[%)%]]")
	return n and tonumber(n) or nil
end

-- the title without its disc tag (and [serial] tags), for grouping discs of one game
function M.disc_group(name)
	return (name:gsub("%s*[%(%[][Dd][Ii][Ss][CcKk][ _%-]?%d+[^%)%]]*[%)%]]", ""):gsub("%s*[%(%[][Cc][Dd][ _%-]?%d+[%)%]]", "")
		:gsub("[ _%-]+[Dd][Ii][Ss][CcKk][ _%-]?%d%d?%f[%W]", ""):gsub("%s*%b[]", ""))
end

-- libretro thumbnail file name: these characters become "_"
function M.thumb_name(label)
	return (label:gsub('[&%*/:`<>%?\\|"]', "_"))
end

-- libretro system name for a platform id or a system name; nil when unknown
function M.system_name(system)
	if not system or system == "" then return nil end
	if M.systems[system] then return M.systems[system] end
	if system:find(" %- ") then return system end
	return nil
end

-- the libretro-thumbnails GitHub repo of a system: spaces become "_"
function M.thumb_repo(system)
	local sys = M.system_name(system)
	return sys and (sys:gsub(" ", "_")) or nil
end

-- Box art / logo URL from the libretro-thumbnails repos (what thumbnails.libretro.com mirrors).
-- system: platform id or libretro system name; label: the full No-Intro / Redump name;
-- kind: "Named_Boxarts" (default), "Named_Logos", "Named_Snaps", "Named_Titles"
function M.thumb_url(system, label, kind)
	local repo = M.thumb_repo(system)
	if not repo or not label or label == "" then return nil end
	return "https://raw.githubusercontent.com/libretro-thumbnails/" .. repo .. "/master/" .. (kind or "Named_Boxarts")
		.. "/" .. Url_Encode(M.thumb_name(label) .. ".png")
end

function M.url_decode(s)
	s = s:gsub("+", " ")
	return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

function M.html_unescape(s)
	return (s:gsub("&amp;", "&"):gsub("&#39;", "'"):gsub("&quot;", '"'):gsub("&lt;", "<"):gsub("&gt;", ">"))
end

return M
