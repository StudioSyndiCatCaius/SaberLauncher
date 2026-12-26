-- Box art for ROMs whose name doesn't match a picture's exactly: scene names, PSN editions, "(USA,
-- Canada)", undubs... Uses the real list of libretro's pictures (one request per console, kept 30
-- days), the ID on the disc, and the cover collections that go by that ID.
--   local covers = require("covers")
--   local cover, logo = covers.find(platform, { label, file name... }, rom path)   -- urls or nil
-- Raises an error when a list couldn't be read, so the game is asked about again another day.

local retro = require("retro")
local M = {}

local RAW = "https://raw.githubusercontent.com/libretro-thumbnails/"
local DAYS = 30

local function get(url)
	local body, status = Http_Get(url)
	if body and status == 200 then return body end
	return nil, status or 0
end

-- text kept in the shared cache ("~": every source uses the same copy); old text beats none
local function cached(name, days, fetch)
	local text = Cache_Read(name)
	local stamp, rest = (text or ""):match("^(%d+)\n(.*)$")
	if stamp and os.time() - tonumber(stamp) < days * 86400 then return rest end
	local fresh, status = fetch()
	if fresh then
		Cache_Write(name, os.time() .. "\n" .. fresh)
		return fresh
	end
	if rest then return rest end
	if status == 404 then
		Cache_Write(name, os.time() .. "\n")
		return ""
	end
	error("couldn't read the list of covers (" .. tostring(status) .. ")", 0)
end

-- ======== names ========

local ROMAN = { ii = "2", iii = "3", iv = "4", v = "5", vi = "6", vii = "7", viii = "8", ix = "9", x = "10",
	xi = "11", xii = "12", xiii = "13", xiv = "14", xv = "15", xvi = "16" }
local SAME = { ["2nd"] = "second", ["1st"] = "first", ["3rd"] = "third", bros = "brothers", vs = "versus" }
-- words a file name has that the game's title doesn't
local NOISE = {}
for w in ([[usa us eur europe pal ntsc jpn jap japan japanese english eng en fr de es it multi undub undubbed
	patched translated translation psn psp ps1 ps2 psx iso cso rip repack full final version ver rev proper
	discs disc disk cd dvd playasia pspking bahamut readnfo dual shock]]):gmatch("%S+") do NOISE[w] = true end

local function words(name)
	local t = name:gsub("%b()", " "):gsub("%b[]", " "):lower()
	t = t:gsub("&", " and "):gsub("'", ""):gsub("\u{2019}", "")
	local out = {}
	for w in t:gmatch("[%w\128-\255]+") do
		if w == "sc" then -- Trails in the Sky SC
			out[#out + 1], out[#out + 2] = "second", "chapter"
		elseif w ~= "the" and w ~= "a" and w ~= "an" then
			out[#out + 1] = ROMAN[w] or SAME[w] or w
		end
	end
	return out
end

local function norm(name) return table.concat(words(name)) end

-- Regions and disc a name says it is.
local REGIONS = { usa = "usa", us = "usa", europe = "europe", eur = "europe", japan = "japan", jpn = "japan", world = "world",
	australia = "europe", canada = "usa", korea = "korea" }
local function traits(name)
	local t = { regions = {}, disc = retro.disc_number(name) }
	for tag in name:gmatch("%((.-)%)") do
		for w in tag:lower():gmatch("%a+") do if REGIONS[w] then t.regions[REGIONS[w]] = true end end
	end
	if not next(t.regions) then
		for w in name:lower():gmatch("%a+") do if REGIONS[w] and #w > 2 then t.regions[REGIONS[w]] = true end end
	end
	return t
end

-- ======== libretro's pictures ========

local lists = {} -- platform -> { exact = {name -> link?}, by_norm = {norm -> {names}}, names = {} }

local function repo_of(platform)
	local sys = retro.systems[platform]
	return sys and sys:gsub(" ", "_")
end

local function list_of(platform)
	if lists[platform] then return lists[platform] end
	local repo = repo_of(platform)
	if not repo then return nil end
	local text = cached("~covers-" .. platform .. ".txt", DAYS, function()
		local body, status = get("https://api.github.com/repos/libretro-thumbnails/" .. repo .. "/git/trees/master:Named_Boxarts")
		if not body then return nil, status end
		local j = Json_Decode(body)
		if not j or not j.tree then return nil, "bad answer" end
		local out = {}
		for _, e in ipairs(j.tree) do
			local n = e.path:match("^(.*)%.png$")
			-- a link's file holds the name of the picture it stands for
			if n then out[#out + 1] = (e.mode == "120000" and "@" or "=") .. n end
		end
		return table.concat(out, "\n")
	end)
	local l = { exact = {}, by_norm = {}, names = {} }
	for line in text:gmatch("[^\n]+") do
		local link, n = line:sub(1, 1) == "@", line:sub(2)
		l.exact[n] = { name = n, link = link }
		l.names[#l.names + 1] = n
		local k = norm(n)
		l.by_norm[k] = l.by_norm[k] or {}
		table.insert(l.by_norm[k], n)
	end
	lists[platform] = l
	return l
end

local function best(names, want)
	local top, score
	for _, n in ipairs(names) do
		local t, s = traits(n), 0
		for r in pairs(want.regions) do if t.regions[r] then s = s + 8 end end
		if t.regions.usa or t.regions.world then s = s + 3 elseif t.regions.europe then s = s + 2 elseif t.regions.japan then s = s + 1 end
		if t.disc then s = s + (t.disc == (want.disc or 1) and 1 or -2) end
		if n:match("%(Beta") or n:match("%(Demo") or n:match("%(Proto") or n:match("%(Sample") or n:match("%(Kiosk") then s = s - 20 end
		s = s - #n / 1000
		if not score or s > score then top, score = n, s end
	end
	return top
end

-- Every word of one name in the other, the same numbers in both.
local function fuzzy(l, name, want)
	local q, n = {}, 0
	for _, w in ipairs(words(name)) do
		if not NOISE[w] and not w:match("^v%d+$") and not q[w] then
			q[w] = true
			n = n + 1
		end
	end
	if n < 2 then return nil end
	local found, least = {}, 4 -- at most 3 words more than asked for
	for _, c in ipairs(l.names) do
		local seen, hits, extra, bad = {}, 0, 0, false
		for _, w in ipairs(words(c)) do
			if not seen[w] then
				seen[w] = true
				if q[w] then hits = hits + 1
				elseif w:match("^%d+$") then bad = true
				else extra = extra + 1 end
			end
		end
		if not bad and hits == n and extra <= n then
			if extra < least then found, least = {}, extra end
			if extra == least then found[#found + 1] = c end
		end
	end
	-- several different games fit: none of them is sure
	local first
	for _, c in ipairs(found) do
		if first and norm(c) ~= first then return nil end
		first = norm(c)
	end
	return best(found, want)
end

local function picture(platform, l, name)
	local repo = repo_of(platform)
	local e = l.exact[name]
	if e and e.link then
		local target = get(RAW .. repo .. "/master/Named_Boxarts/" .. Url_Encode(name .. ".png"))
		target = target and #target < 300 and target:match("([^/\\]+)%.png%s*$")
		if not target then return nil end
		name = target
	end
	return RAW .. repo .. "/master/Named_Boxarts/" .. Url_Encode(name .. ".png"),
		RAW .. repo .. "/master/Named_Logos/" .. Url_Encode(name .. ".png")
end

-- ======== the ID on the disc ========

local function le32(s, i)
	local a, b, c, d = s:byte(i, i + 3)
	return d and (a | b << 8 | c << 16 | d << 24) or 0
end

-- A file in the root folder of a disc image: 2048-byte sectors, or a raw 2352-byte track.
local function iso_file(f, want)
	local size, skip
	for _, try in ipairs({ { 2048, 0 }, { 2352, 24 }, { 2352, 16 } }) do
		f:seek("set", 16 * try[1] + try[2])
		local s = f:read(6)
		if s and s:sub(2, 6) == "CD001" then size, skip = try[1], try[2] break end
	end
	if not size then return nil end
	local function sectors(lba, bytes)
		local out = {}
		for i = 0, (bytes + 2047) // 2048 - 1 do
			f:seek("set", (lba + i) * size + skip)
			out[#out + 1] = f:read(2048) or ""
		end
		return table.concat(out):sub(1, bytes)
	end
	local pvd = sectors(16, 2048)
	local dir = sectors(le32(pvd, 159), math.min(le32(pvd, 167), 65536))
	local i = 1
	while i < #dir do
		local len = dir:byte(i)
		if len == 0 then
			i = (i - 1) // 2048 * 2048 + 2049 -- records don't cross sectors
		else
			local n = dir:byte(i + 32) or 0
			if dir:sub(i + 33, i + 32 + n):upper():gsub(";%d+$", "") == want then
				return sectors(le32(dir, i + 2), math.min(le32(dir, i + 10), 4096))
			end
			i = i + len
		end
	end
	return nil
end

-- a .cue / .m3u stands for its first file
local function image_of(path)
	for _ = 1, 3 do
		local ext = retro.ext(path)
		if ext ~= "cue" and ext ~= "m3u" then return path end
		local ref
		for line in (File_Read(path) or ""):gmatch("[^\r\n]+") do
			if ext == "cue" then ref = line:match('FILE%s+"(.-)"') or line:match("FILE%s+(%S+)")
			elseif not line:match("^%s*#") then ref = line:match("^%s*(.-)%s*$") end
			if ref and ref ~= "" then break end
		end
		if not ref or ref == "" then return path end
		path = ref:match("^%a:") and ref or Path_Join(retro.dirname(path), ref)
	end
	return path
end

-- "ULUS-10566", "SLUS-20462" (PSP, PS1, PS2) or "GALE01" (GameCube, Wii); nil when it can't be read.
function M.disc_id(platform, path)
	path = image_of(path or "")
	local ext = retro.ext(path)
	if ext == "zip" or ext == "7z" or ext == "chd" or ext == "cso" or ext == "gcz" then return nil end
	local f = io.open(path, "rb")
	if not f then return nil end
	local ok, id = pcall(function()
		if platform == "psp" then
			local s = iso_file(f, "UMD_DATA.BIN")
			return s and s:match("^(%u%u%u%u%-%d%d%d%d%d)")
		elseif platform == "ps1" or platform == "ps2" then
			local s = iso_file(f, "SYSTEM.CNF")
			local a, b, c = (s or ""):match("(%u%u%u%u)[_%-](%d%d%d)%.?(%d%d)")
			return a and (a .. "-" .. b .. c)
		elseif platform == "gc" or platform == "wii" then
			local at = { wbfs = 0x200, rvz = 0x58, wia = 0x58, ciso = 0x8000 }
			f:seek("set", at[ext] or 0)
			return (f:read(6) or ""):match("^[%u%d][%u%d][%u%d][EPJKDFSIUWX][%u%d][%u%d]$")
		end
	end)
	f:close()
	return ok and id or nil
end

local serials = {} -- PSP: serial -> name
local function psp_name(id)
	if not next(serials) then
		local text = cached("~serials-psp.dat", DAYS, function()
			return get("https://raw.githubusercontent.com/libretro/libretro-database/master/metadat/serial/Sony%20-%20PlayStation%20Portable.dat")
		end)
		for name, serial in text:gmatch('comment "(.-)"%s*rom %( serial "(.-)"') do serials[serial] = serials[serial] or name end
	end
	return serials[id]
end

-- The collections that go by ID. Each is asked whether it has the picture.
local function by_id(platform, id)
	local tries = {}
	if platform == "ps1" or platform == "ps2" then
		tries[1] = "https://raw.githubusercontent.com/xlenore/" .. (platform == "ps1" and "psx" or "ps2") .. "-covers/main/covers/default/" .. id .. ".jpg"
	elseif platform == "gc" or platform == "wii" then
		local lang = ({ E = "US", J = "JA", K = "KO", D = "DE", F = "FR", S = "ES", I = "IT" })[id:sub(4, 4)] or "EN"
		for _, code in ipairs({ id, id:sub(1, 4) .. "01" }) do -- a hack often has its own last letters
			tries[#tries + 1] = "https://art.gametdb.com/wii/cover/" .. lang .. "/" .. code .. ".png"
			if lang ~= "EN" then tries[#tries + 1] = "https://art.gametdb.com/wii/cover/EN/" .. code .. ".png" end
		end
	end
	for _, url in ipairs(tries) do if get(url) then return url end end
	return nil
end

-- ======== finding one ========

function M.find(platform, names, rom)
	-- Switch dumps carry their title ID in the file name
	if platform == "switch" then
		local id = (rom or ""):match("%[(0100%x%x%x%x%x%x%x%x%x%x%x%x)%]")
		local url = id and "https://api.nlib.cc/nx/" .. id:upper():sub(1, 13) .. "000/icon/512/512"
		return url and get(url) and url or nil
	end
	local l = list_of(platform)
	if not l then return nil end
	local want = traits(names[1] or "")
	for _, n in ipairs(names) do
		local file = retro.thumb_name(n)
		if l.exact[file] then
			local cover, logo = picture(platform, l, file)
			if cover then return cover, logo end
		end
	end
	local id = M.disc_id(platform, rom)
	local known = id and platform == "psp" and psp_name(id)
	if known then
		names = { known, table.unpack(names) }
		if not next(want.regions) then want.regions = traits(known).regions end
	end
	for _, n in ipairs(names) do
		local same = l.by_norm[norm(retro.thumb_name(n))]
		local cover, logo
		if same then cover, logo = picture(platform, l, best(same, want)) end
		if cover then return cover, logo end
	end
	local cover = id and by_id(platform, id)
	if cover then return cover end
	for _, n in ipairs(names) do
		local hit = fuzzy(l, n, want)
		if hit then return picture(platform, l, hit) end
	end
	return nil
end

-- A picture on this PC that really is one (RetroArch sometimes saves an error page or a link).
function M.is_picture(path)
	local f = path and path ~= "" and not path:match("^https?://") and io.open(path, "rb")
	if not f then return false end
	local s = f:read(12) or ""
	f:close()
	return s:sub(1, 4) == "\137PNG" or s:sub(1, 2) == "\255\216" or s:sub(1, 4) == "RIFF" or s:sub(1, 2) == "BM"
end

-- details() for a source of ROMs: art for a game that has none on this PC.
function M.details(game, names)
	if M.is_picture(game.cover) then return nil end
	local rom = game.roms and game.roms[1] or game.path
	names = names or {}
	if rom and rom ~= "" then names[#names + 1] = retro.stem(rom) end
	names[#names + 1] = game.title
	local cover, logo = M.find(game.platform, names, rom)
	return cover and { cover = cover, logo = (not M.is_picture(game.logo)) and logo or nil } or nil
end

return M
